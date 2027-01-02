#!/usr/bin/env python3
"""
test_road_to_kml.py
-------------------
Offline regression tests for road_to_kml.py, road_aliases.py and
road_tracks.py. Nothing touches the network: Overpass, Nominatim and the
Census downloads are replaced by fakes built from a small synthetic street
grid in northwest DC.

Run after editing the alias tables or upgrading packages:

    python test_road_to_kml.py            (or: python -m pytest test_road_to_kml.py)

Tests that need geopandas (TIGER/Line) are skipped if it isn't installed.
"""

import contextlib
import csv
import io
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.parse
import xml.etree.ElementTree as ET
import zipfile
from datetime import date, datetime, timedelta, timezone
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
# Keep the real Overpass mirror tally out of the tests (subprocesses inherit this).
STATS_DIR = tempfile.mkdtemp(prefix="r2k_stats_")
os.environ["ROAD_TO_KML_MIRROR_STATS"] = os.path.join(STATS_DIR, "overpass_mirror_stats.txt")

import mirror_stats as ms          # noqa: E402
import road_aliases as ra          # noqa: E402
import road_flights as rf          # noqa: E402
import road_tracks as rt           # noqa: E402
import road_trains as tr           # noqa: E402
import road_to_kml as rk           # noqa: E402
from shapely.geometry import LineString, Point, Polygon   # noqa: E402
from shapely.ops import unary_union                        # noqa: E402

try:
    import geopandas as gpd       # noqa: F401
    HAVE_GPD = True
except ImportError:
    HAVE_GPD = False


# ===========================================================================
# Synthetic world: a 6 x 6 grid of 200 m blocks in northwest DC
# ===========================================================================
LAT0, LON0 = 38.930, -77.070
DLAT = 200 / 111320.0
DLON = 200 / (111320.0 * math.cos(math.radians(LAT0)))
M_LON = 1 / (111320.0 * math.cos(math.radians(LAT0)))   # degrees per meter east
M_LAT = 1 / 111320.0                                      # degrees per meter north

ROWS = ["Cathedral", "Macomb", "Newark", "Ordway", "Porter", "Quebec"]     # streets, south->north
COLS = [("36th", "Street", "residential"), ("35th", "Street", "residential"),
        ("Wisconsin", "Avenue", "secondary"), ("Connecticut", "Avenue", "primary"),
        ("Reno", "Road", "tertiary"), ("Nebraska", "Avenue", "secondary")]


def node_id(r, c):
    return 1000 + r * 10 + c


def ll(r, c):
    return LAT0 + r * DLAT, LON0 + c * DLON


NODES = {node_id(r, c): ll(r, c) for r in range(6) for c in range(6)}
WAYS = []        # dicts: id, tags, nodes
AREA_POLYS = []  # (id, [(lat, lon), ...]) area:highway outlines


def _way(wid, tags, nodes):
    WAYS.append({"id": wid, "tags": tags, "nodes": nodes})


wid = 1
for r, name in enumerate(ROWS):
    kind = "Avenue" if name == "Cathedral" else "Street"
    tags = {"highway": "residential", "name": f"{name} {kind} Northwest"}
    if name == "Porter":
        tags["old_name"] = "Lee Highway"
    _way(wid, dict(tags), [node_id(r, c) for c in range(0, 4)]); wid += 1
    _way(wid, dict(tags), [node_id(r, c) for c in range(3, 6)]); wid += 1
for c, (name, kind, hw) in enumerate(COLS):
    _way(wid, {"highway": hw, "name": f"{name} {kind} Northwest"}, [node_id(r, c) for r in range(6)]); wid += 1

# Sidewalk beside Connecticut (driving must never use it)
NODES[5001] = (LAT0, LON0 + 3 * DLON + 9 * M_LON)
NODES[5002] = (LAT0 + 5 * DLAT, LON0 + 3 * DLON + 9 * M_LON)
_way(90, {"highway": "footway", "footway": "sidewalk"}, [5001, 5002])

# A freeway east of the grid with a two-piece ramp to Nebraska Ave at row 2
for i in range(4):
    NODES[6000 + i] = (LAT0 + i * 1.5 * DLAT, LON0 + 6.5 * DLON)
NODES[6100] = (LAT0 + 2 * DLAT, LON0 + 6.0 * DLON + 40 * M_LON)
_way(91, {"highway": "motorway", "ref": "I 95", "oneway": "yes"}, [6000, 6001, 6002, 6003])
_way(92, {"highway": "motorway_link", "oneway": "yes"}, [6001, 6100])
_way(93, {"highway": "motorway_link", "oneway": "yes"}, [6100, node_id(2, 5)])

# Mapped pavement outline: Connecticut between Macomb and Newark, 20 m wide
_lat1, _lat2 = LAT0 + 1 * DLAT + 10 * M_LAT, LAT0 + 2 * DLAT - 10 * M_LAT
_lonc = LON0 + 3 * DLON
AREA_POLYS.append((700, [(_lat1, _lonc - 10 * M_LON), (_lat1, _lonc + 10 * M_LON),
                         (_lat2, _lonc + 10 * M_LON), (_lat2, _lonc - 10 * M_LON),
                         (_lat1, _lonc - 10 * M_LON)]))

MD_WAY = {"id": 300, "tags": {"highway": "primary", "name": "Rockville Pike", "ref": "MD 355"},
          "nodes": [8001, 8002]}
NODES[8001] = (39.04, -77.10)
NODES[8002] = (39.06, -77.11)
WAYS.append(MD_WAY)

# A subway north from the grid's corner, two tracks 4 m apart: in a tunnel for 1.3 km, then in
# the open, with a road 20 m east of it all the way and a street at the last station.
SUBWAY_STATIONS = {5.2: "Quebec Street", 10.0: "Middle", 16.0: "North End"}
STOPS = []                                                # (node, tags)
for i, r in enumerate((5.2, 10.0, 12.0, 16.0, 16.4)):
    for track, east in ((1, 0), (2, 4)):
        NODES[9000 + 10 * i + track] = (LAT0 + r * DLAT, LON0 + 5 * DLON + east * M_LON)
        if r in SUBWAY_STATIONS:
            STOPS.append((9000 + 10 * i + track, {"railway": "stop", "name": SUBWAY_STATIONS[r]}))
RAILS = []                                                # kept apart from WAYS: not roads
for i in range(4):
    tags = {"railway": "subway", "name": "Test Metro - Red Line", "railway:preferred_direction": "forward"}
    if i < 2:
        tags["tunnel"] = "yes"
    # the western track is drawn, and used, southbound; the eastern one northbound
    RAILS.append({"id": 910 + i, "tags": dict(tags), "nodes": [9011 + 10 * i, 9001 + 10 * i]})
    RAILS.append({"id": 920 + i, "tags": dict(tags), "nodes": [9002 + 10 * i, 9012 + 10 * i]})
for i in range(12):
    NODES[9100 + i] = (LAT0 + (5.2 + i) * DLAT, LON0 + 5 * DLON + 24 * M_LON)
NODES[9120], NODES[9121] = (LAT0 + 16 * DLAT, LON0 + 5 * DLON - 10 * M_LON), (LAT0 + 16 * DLAT, LON0 + 2 * DLON)
_way(94, {"highway": "tertiary", "name": "Shore Road"}, [9100 + i for i in range(12)])
_way(95, {"highway": "residential", "name": "Terminal Street"}, [9120, 9121])

AREA_WAYS = {"1": {w["id"] for w in WAYS if w["id"] != 300}, "2": {300}}
WAY_BY_ID = {w["id"]: w for w in WAYS}
QUERIES = []
FAULTS = {"big_track_requests": False, "all_track_requests": False, "name_once": False,
          "hide_ways": set()}
_BBOX_RE = re.compile(r'\]\((-?[\d.]+),(-?[\d.]+),(-?[\d.]+),(-?[\d.]+)\);')
_OOM = {"elements": [], "remark": "runtime error: Query run out of memory using about 2048 MB of RAM."}


def _way_geometry(w):
    return [{"lat": NODES[n][0], "lon": NODES[n][1]} for n in w["nodes"]]


def _fake_overpass(url, query, timeout=130):
    """Stand-in for Overpass that understands the queries road_to_kml builds."""
    QUERIES.append(query)
    elements = []

    if "area:highway" in query:                       # pavement outlines
        for aid, ring in AREA_POLYS:
            elements.append({"type": "way", "id": aid, "tags": {"area:highway": "primary"},
                             "geometry": [{"lat": a, "lon": b} for a, b in ring]})
        return {"elements": elements}

    if "way(bn.n)" in query:                          # junction / ramp context
        ids = {int(i) for i in re.search(r"way\(id:([\d,]+)\)", query).group(1).split(",")}
        road_nodes = {n for i in ids if i in WAY_BY_ID for n in WAY_BY_ID[i]["nodes"]}
        x = [w for w in WAYS if set(w["nodes"]) & road_nodes]
        out = {w["id"]: w for w in x}
        if "_link$" in query:
            frontier = [w for w in x if w["tags"].get("highway", "").endswith("_link")]
            for _ in range(2):
                fn = {n for w in frontier for n in w["nodes"]}
                frontier = [w for w in WAYS if w["tags"].get("highway", "").endswith("_link")
                            and set(w["nodes"]) & fn and w["id"] not in out]
                out.update({w["id"]: w for w in frontier})
        for w in out.values():
            elements.append({"type": "way", "id": w["id"], "tags": w["tags"],
                             "nodes": w["nodes"], "geometry": _way_geometry(w)})
        return {"elements": elements}

    boxes = [tuple(map(float, b)) for b in _BBOX_RE.findall(query)]
    if boxes and "(area:" not in query:               # --track road network (boxes)
        if FAULTS["all_track_requests"] or (FAULTS["big_track_requests"] and len(boxes) > 1):
            return dict(_OOM)
        kinds = {k: set(v.split("|")) for k, v in re.findall(r'(way\["\w+"|node\["\w+")~"\^\((.*?)\)\$"\]', query)}
        types = kinds.get('way["highway"', set())
        inside = lambda n: any(s <= NODES[n][0] <= nn and w <= NODES[n][1] <= e for s, w, nn, e in boxes)
        used = set()
        for w in WAYS:
            if w["id"] in FAULTS["hide_ways"]:
                continue
            if w["tags"].get("highway") in types and any(inside(n) for n in w["nodes"]):
                elements.append({"type": "way", "id": w["id"], "tags": w["tags"], "nodes": w["nodes"]})
                used |= set(w["nodes"])
        for w in RAILS:
            if w["tags"]["railway"] in kinds.get('way["railway"', ()) and any(inside(n) for n in w["nodes"]):
                elements.append({"type": "way", "id": w["id"], "tags": w["tags"], "nodes": w["nodes"]})
                used |= set(w["nodes"])
        for n, tags in STOPS:
            if tags["railway"] in kinds.get('node["railway"', ()) and inside(n):
                elements.append({"type": "node", "id": n, "lat": NODES[n][0], "lon": NODES[n][1], "tags": tags})
        elements += [{"type": "node", "id": n, "lat": NODES[n][0], "lon": NODES[n][1]} for n in used]
        return {"elements": elements}

    if FAULTS["name_once"]:                           # one failed reply, then fine
        FAULTS["name_once"] = False
        return dict(_OOM)

    # named-road search
    clauses = re.findall(r'\["(\w+)"~"(.*?)",i\]\(area:(\d+)\)', query)
    assert clauses, query
    area = clauses[0][2]
    used = set()
    for w in WAYS:
        if w["id"] not in AREA_WAYS.get(area, set()):
            continue
        if any(re.search(rx, w["tags"].get(k, ""), re.I) for k, rx, _ in clauses):
            elements.append({"type": "way", "id": w["id"], "tags": w["tags"], "nodes": w["nodes"]})
            used |= set(w["nodes"])
    elements += [{"type": "node", "id": n, "lat": NODES[n][0], "lon": NODES[n][1]} for n in used]
    return {"version": 0.6, "elements": elements}


# TIGER: the same grid with Census-style names, plus Rockville Pike in MD
def _tiger_rows():
    rows11001, featnames11001 = [], []
    lid = 1
    for r, name in enumerate(ROWS):
        kind = "Ave" if name == "Cathedral" else "St"
        rows11001.append(dict(LINEARID=str(lid), FULLNAME=f"{name} {kind} NW", MTFCC="S1400",
                              geometry=LineString([ll(r, c)[::-1] for c in range(6)])))
        lid += 1
    mt = {"residential": "S1400", "secondary": "S1200", "primary": "S1200", "tertiary": "S1400"}
    for c, (name, kind, hw) in enumerate(COLS):
        k = {"Street": "St", "Avenue": "Ave", "Road": "Rd"}[kind]
        rows11001.append(dict(LINEARID=str(lid), FULLNAME=f"{name} {k} NW", MTFCC=mt[hw],
                              geometry=LineString([ll(r, c)[::-1] for r in range(6)])))
        lid += 1
    rows24031 = [dict(LINEARID="240", FULLNAME="Rockville Pike", MTFCC="S1200",
                      geometry=LineString([NODES[8001][::-1], NODES[8002][::-1]])),
                 dict(LINEARID="241", FULLNAME="State Rte 35", MTFCC="S1200",
                      geometry=LineString([(-77.2, 39.1), (-77.21, 39.11)]))]
    feat24031 = [dict(LINEARID="240", FULLNAME="State Rte 355")]
    return {"11001": (rows11001, featnames11001), "24031": (rows24031, feat24031)}


DOWNLOADS = []


def _make_zip(kind, rows):
    d = tempfile.mkdtemp()
    try:
        if kind == "roads":
            gpd.GeoDataFrame(rows, geometry="geometry", crs="EPSG:4269").to_file(
                os.path.join(d, "tl_x_roads.shp"))
        else:
            rows = rows or [dict(LINEARID="0", FULLNAME="")]
            gpd.GeoDataFrame(rows, geometry=[None] * len(rows)).to_file(
                os.path.join(d, "tl_x_featnames.dbf"))
        b = io.BytesIO()
        with zipfile.ZipFile(b, "w") as z:
            for f in os.listdir(d):
                z.write(os.path.join(d, f), f)
        return b.getvalue()
    finally:
        shutil.rmtree(d, ignore_errors=True)


_TIGER_CACHE = {}


def _fake_tiger(layer, fips, year):
    DOWNLOADS.append((layer, fips, year))
    if year > 2024:                    # pretend newer years aren't published yet
        return None
    data = _tiger_rows().get(fips)
    if not data:
        return None
    key = (layer, fips)
    if key not in _TIGER_CACHE:
        rows = data[0] if layer == "ROADS" else data[1]
        _TIGER_CACHE[key] = _make_zip(layer.lower(), rows)
    return _TIGER_CACHE[key]


_COUNTY_ZIP = {}


def _fake_county_shapes(year):
    """County outlines: DC around the grid, Montgomery County MD up north."""
    DOWNLOADS.append(("COUNTY", "us", year))
    if year > 2024:
        return None
    if "zip" not in _COUNTY_ZIP:
        from shapely.geometry import box
        rows = [dict(GEOID="11001", STATEFP="11", NAME="District of Columbia",
                     NAMELSAD="District of Columbia",
                     geometry=box(LON0 - 0.03, LAT0 - 0.03, LON0 + 0.05, LAT0 + 0.03)),
                dict(GEOID="24031", STATEFP="24", NAME="Montgomery", NAMELSAD="Montgomery County",
                     geometry=box(-77.3, 39.0, -77.0, 39.3))]
        d = tempfile.mkdtemp()
        try:
            gpd.GeoDataFrame(rows, geometry="geometry", crs="EPSG:4269").to_file(os.path.join(d, "cb.shp"))
            b = io.BytesIO()
            with zipfile.ZipFile(b, "w") as z:
                for f in os.listdir(d):
                    z.write(os.path.join(d, f), f)
            _COUNTY_ZIP["zip"] = b.getvalue()
        finally:
            shutil.rmtree(d, ignore_errors=True)
    return _COUNTY_ZIP["zip"]


def install_fakes():
    rk._overpass_post = _fake_overpass
    rk._download_tiger = _fake_tiger
    rk._download_county_shapes = _fake_county_shapes
    rk.get_state_area_id = lambda s: {"District of Columbia": 1, "Maryland": 2,
                                      "Virginia": 3, "Pennsylvania": 4}[s]
    rk.get_county_area_id = lambda c, s: 2 if s == "Maryland" else 5
    rk.get_city_area_id = lambda c, s: 1


def read_kml(path):
    """Union of the polygons in a KML written by road_to_kml."""
    text = open(path, encoding="utf-8").read()
    polys = []
    for pm in re.findall(r"<Polygon.*?</Polygon>", text, re.S):
        def ring(block):
            pts = re.search(r"<coordinates>(.*?)</coordinates>", block, re.S).group(1).split()
            return [tuple(map(float, p.split(",")[:2])) for p in pts]
        outer = ring(re.search(r"<outerBoundaryIs>.*?</outerBoundaryIs>", pm, re.S).group(0))
        inner = [ring(b) for b in re.findall(r"<innerBoundaryIs>.*?</innerBoundaryIs>", pm, re.S)]
        polys.append(Polygon(outer, inner))
    return unary_union(polys)


def at(r, c, east_m=0.0, north_m=0.0):
    lat, lon = ll(r, c)
    return Point(lon + east_m * M_LON, lat + north_m * M_LAT)


def run_main(argv):
    """Run road_to_kml.main quietly; returns (exit code, output text, result)."""
    QUERIES.clear()
    DOWNLOADS.clear()
    rk._TIGER_YEAR_FOUND = None
    rk._COUNTY_SHAPES = None          # each command-line run starts fresh
    rk._TIGER_ROADS.clear()
    buf, err = io.StringIO(), io.StringIO()
    code, result = 0, None
    with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err):
        try:
            result = rk.main(argv)
        except SystemExit as e:
            code = e.code if isinstance(e.code, int) else 1
    return code, buf.getvalue() + err.getvalue(), result


class TempDirTest(unittest.TestCase):
    def setUp(self):
        install_fakes()
        self._old = os.getcwd()
        self.tmp = tempfile.mkdtemp()
        os.chdir(self.tmp)

    def tearDown(self):
        os.chdir(self._old)
        shutil.rmtree(self.tmp, ignore_errors=True)


# ===========================================================================
# 1. Aliases
# ===========================================================================
REGEX_CASES = [
    ("Cathedral Ave NW", "dc",
     ["Cathedral Avenue Northwest", "Cathedral Ave NW", "Cathedral Ave. N.W.", "cathedral avenue nw",
      "foo;Cathedral Avenue Northwest"],
     ["Cathedral Avenue Northeast", "Cathedral Street Northwest", "Old Cathedral Avenue Northwest"]),
    ("MD 355", "md", ["MD 355", "MD-355", "MD355", "Maryland Route 355", "Md. Rte. 355", "Route 355",
                      "US 29;MD 355"], ["MD 35", "MD 3555", "US 355", "VA 355"]),
    ("MD 355", "va", ["MD 355", "Maryland Route 355"], ["Route 355", "VA 355"]),
    ("I-95", None, ["I 95", "I-95", "I95", "I- 95", "Interstate 95", "IH 95"], ["I 9", "I 395", "US 95"]),
    ("US 1", "md", ["US 1", "U.S. Route 1", "US Hwy 1", "Route 1"], ["US 15", "US 1A", "MD 1"]),
    ("Route 7", "va", ["VA 7", "Virginia Route 7", "SR 7", "US 7"], ["MD 7", "VA 77"]),
    ("FM 1960", "tx", ["Farm to Market Road 1960", "Farm-to-Market Road 1960", "RM 1960"], ["FM 196"]),
    ("N St NW", "dc", ["N Street Northwest", "N St NW"], ["North Street Northwest", "M Street Northwest"]),
    ("St Paul St", "md", ["Saint Paul Street", "St. Paul St."], ["Saint Paul Avenue"]),
    ("Mass Ave NW", "dc", ["Massachusetts Avenue Northwest"], ["Massachusetts Avenue Southeast"]),
    ("1st St NE", "dc", ["First Street Northeast", "1st Street Northeast"], ["21st Street Northeast"]),
    ("MLK Jr Ave SE", "dc", ["Martin Luther King Junior Avenue Southeast"], ["Martin Luther Avenue SE"]),
    ("GW Pkwy", "va", ["George Washington Memorial Parkway", "G.W. Parkway"], ["George Washington Boulevard"]),
    ("M-14", "mi", ["M 14", "M-14", "Michigan State Trunkline 14"], ["M 140"]),
    ("Prince George's Blvd", "md", ["Prince Georges Boulevard", "Prince George’s Boulevard"], []),
    ("CA 1", "ca", ["CA 1", "Highway 1", "California State Route 1"], ["CA 101", "US 1"]),
]

MATCH_CASES = [
    ("Cathedral Avenue Northwest", "dc", ["Cathedral Ave NW"], ["Cathedral Ave NE"]),
    ("MD 355", "md", ["State Rte 355", "MD- 355", "Rte 355"], ["State Rte 35", "US Hwy 355"]),
    ("US 1", "md", ["US Hwy 1", "US Hwy 1 Bus"], ["US Hwy 15", "Old Domain St"]),
    ("I-95", "md", ["I- 95", "Interstate 95"], ["I- 395", "I- 9"]),
    ("TX 71", "tx", ["State Hwy 71", "Hwy 71"], ["US Hwy 71", "Fm 71"]),
    ("Main St", "tx", ["Main St", "N Main St"], ["Domain St", "Main Ave"]),
    ("MD 355", "va", [], ["State Rte 355"]),
]


class AliasTests(unittest.TestCase):
    def test_overpass_regex_python(self):
        for q, st, pos, neg in REGEX_CASES:
            rx = re.compile(ra.overpass_tag_regex(q, st), re.I)
            for s in pos:
                self.assertTrue(rx.search(s), f"{q!r} [{st}] should match {s!r}")
            for s in neg:
                self.assertFalse(rx.search(s), f"{q!r} [{st}] should not match {s!r}")

    @unittest.skipUnless(shutil.which("grep"), "POSIX grep not available")
    def test_overpass_regex_posix(self):
        """Overpass uses POSIX regexes; GNU grep -E is a close stand-in."""
        for q, st, pos, neg in REGEX_CASES:
            rx = ra.overpass_tag_regex(q, st)
            p = subprocess.run(["grep", "-E", "-i", "--", rx], input="\n".join(pos + neg) + "\n",
                               capture_output=True, text=True)
            self.assertNotEqual(p.returncode, 2, p.stderr)
            got = set(p.stdout.splitlines())
            self.assertEqual(got & set(pos), set(pos), q)
            self.assertFalse(got & set(neg), q)

    def test_matcher(self):
        for q, st, pos, neg in MATCH_CASES:
            m = ra.RoadMatcher(q, st)
            for c in pos:
                self.assertTrue(m.matches(c), f"{q} -> {c}")
            for c in neg:
                self.assertFalse(m.matches(c), f"{q} -/-> {c}")
        self.assertFalse(ra.RoadMatcher("x").matches(float("nan")))

    def test_renames_are_county_scoped(self):
        self.assertTrue(ra.RoadMatcher("Langston Blvd", "va", "51013").matches("Lee Hwy"))
        self.assertFalse(ra.RoadMatcher("Langston Blvd", "va").matches("Lee Hwy"))
        self.assertFalse(ra.RoadMatcher("Lee Highway", "va", "51059").matches("Langston Blvd"))
        self.assertIn("--county", ra.rename_hint("Lee Hwy", "va"))
        self.assertIsNone(ra.rename_hint("Lee Hwy", "va", "51013"))

    def test_every_table_entry_parses(self):
        for forms in ra.NAMED_ROADS:
            for f in forms:
                self.assertTrue(ra.parse(f), f)
        for abbr in ra.STATES:
            self.assertEqual(ra.resolve_state(ra.STATES[abbr][0]), abbr)
            self.assertEqual(ra.resolve_state(abbr.upper()), abbr)


# ===========================================================================
# 2. Planning, filenames, geometry helpers, upkeep
# ===========================================================================
class PlanningTests(unittest.TestCase):
    def test_states(self):
        self.assertEqual([s.abbr for s in rk._parse_states("Washington, DC")], ["dc"])
        self.assertEqual([s.abbr for s in rk._parse_states("WA, DC")], ["wa", "dc"])
        self.assertEqual([s.abbr for s in rk._parse_states("texas, Calif., N.Y., Penn, D.C.")],
                         ["tx", "ca", "ny", "pa", "dc"])

    def test_counties(self):
        for name, st, want in [("Prince Georges County", "md", "24033"), ("St. Mary's", "md", "24037"),
                               ("Saint Louis City", "mo", "29510"), ("Fairfax", "va", "51059"),
                               ("Fairfax City", "va", "51600"), ("Alexandria", "va", "51510"),
                               ("Baltimore City", "md", "24510"), ("Orleans", "la", "22071"),
                               ("anything", "dc", "11001")]:
            self.assertEqual(rk._lookup_county(name, st)[0], want, name)
        self.assertIsNone(rk._lookup_county("King", "va")[0])

    def test_area_plan(self):
        md_dc = rk._parse_states("MD, DC")
        areas = rk._plan_search_areas(md_dc, "Montgomery County")
        self.assertEqual([(a.state.abbr, a.fips) for a in areas], [("md", "24031"), ("dc", "11001")])
        with self.assertRaises(ValueError):
            rk._plan_search_areas(rk._parse_states("MD, PA"), "Montgomery County")
        areas = rk._plan_search_areas(rk._parse_states("MD, PA"), "Montgomery County (MD)")
        self.assertEqual([(a.state.abbr, a.county) for a in areas],
                         [("md", "Montgomery County"), ("pa", None)])
        areas = rk._plan_search_areas(rk._parse_states("Maryland"), "Montgomery County, MD")
        self.assertEqual(len(areas), 1)

    def test_filenames(self):
        st = [rk.StateInfo("dc", "District of Columbia", "DC")]
        self.assertEqual(rk.default_output_name("Cathedral Ave NW", "", st, [], ["tiger"]),
                         "Cathedral_Ave_NW_DC_tiger.kml")
        long = rk.default_output_name("A Very Long Road " * 20, "", st, [], ["osm", "tiger"])
        self.assertLessEqual(len(long), rk.MAX_FILENAME_LEN)
        self.assertTrue(long.endswith("_osm_tiger.kml"))

    def test_outputs_are_never_replaced(self):
        tmp = tempfile.mkdtemp()
        try:
            out = os.path.join(tmp, "road_osm.kml")
            self.assertEqual(rk.unique_output_path(out), out)
            open(out, "w").close()
            self.assertEqual(os.path.basename(rk.unique_output_path(out)), "road_osm_2.kml")
            open(os.path.join(tmp, "road_osm_2.kml"), "w").close()
            self.assertEqual(os.path.basename(rk.unique_output_path(out)), "road_osm_3.kml")
            # A name at the limit is shortened so the _N still fits.
            full = "x" * (rk.MAX_FILENAME_LEN - 4) + ".kml"
            open(os.path.join(tmp, full), "w").close()
            second = os.path.basename(rk.unique_output_path(os.path.join(tmp, full)))
            self.assertEqual(len(second), rk.MAX_FILENAME_LEN)
            self.assertTrue(second.endswith("_2.kml"))
            # Too long to begin with: shortened even when nothing is in the way.
            longer = os.path.basename(rk.unique_output_path(os.path.join(tmp, "y" * 300 + ".kml")))
            self.assertEqual(len(longer), rk.MAX_FILENAME_LEN)
            # On Windows the whole path stays within MAX_PATH: in a folder that leaves 60
            # characters for the name, a 104-character name is shortened to fit.
            room = 60
            deep = os.path.join(tmp, "d" * (rk.WINDOWS_MAX_PATH - len(os.path.abspath(tmp)) - 1 - room - 1))
            win = rk.unique_output_path(os.path.join(deep, "z" * 100 + ".kml"), is_windows=True)
            self.assertEqual(len(os.path.abspath(win)), rk.WINDOWS_MAX_PATH)
            self.assertEqual(len(os.path.basename(win)), room)
            self.assertTrue(win.endswith(".kml"))
            # Elsewhere the same name is left alone.
            self.assertEqual(rk.unique_output_path(os.path.join(deep, "z" * 100 + ".kml"), is_windows=False),
                             os.path.join(deep, "z" * 100 + ".kml"))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_offset_buffer(self):
        line = LineString([(0, 0), (100, 0)])                  # heading east; left = north
        band = rk._offset_buffer(line, 8, -5)                   # sidewalk 5..8 m left
        self.assertAlmostEqual(band.area, 300, delta=1)
        self.assertTrue(band.contains(Point(50, 6.5)))
        self.assertFalse(band.contains(Point(50, 2)))
        both = rk._offset_buffer(line, 5, 2)
        self.assertAlmostEqual(both.area, 700, delta=1)
        right = rk._offset_buffer(line, -2, 6)                  # 2..6 m right
        self.assertTrue(right.contains(Point(50, -4)))
        self.assertAlmostEqual(right.area, 400, delta=1)

    def test_fips_age_reminder(self):
        class M:
            _COUNTY_FIPS_UPDATED = "2026-10-31"
        self.assertIsNone(rk._check_county_fips_age(M, date(2027, 10, 30)))
        self.assertIn("days ago", rk._check_county_fips_age(M, date(2027, 11, 2)))
        import county_fips
        self.assertTrue(hasattr(county_fips, "_COUNTY_FIPS_UPDATED"))

    def test_tiger_years(self):
        rk._TIGER_YEAR_FOUND = None
        years = rk._tiger_years()
        self.assertEqual(years[0], date.today().year)
        self.assertEqual(years[-1], rk.TIGER_OLDEST_YEAR)
        rk._TIGER_YEAR_FOUND = 2024
        self.assertEqual(rk._tiger_years()[0], 2024)
        rk._TIGER_YEAR_FOUND = None


# ===========================================================================
# 3. Named roads end to end (fake Overpass / Census)
# ===========================================================================
class NamedRoadTests(TempDirTest):
    def test_alias_osm_and_outline(self):
        code, out, path = run_main(["--road", "Conn Ave NW", "--state", "DC", "--source", "osm",
                                    "--no-junctions"])
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "Conn_Ave_NW_DC_osm.kml")
        g = read_kml(path)
        self.assertTrue(g.contains(at(4, 3, east_m=5)))
        # The mapped outline is 20 m wide between Macomb and Newark; elsewhere 14 m
        self.assertTrue(g.contains(at(1.5, 3, east_m=9)), "outline should be used")
        self.assertFalse(g.contains(at(3.5, 3, east_m=9)), "buffer elsewhere")
        code, out, path = run_main(["--road", "Conn Ave NW", "--state", "DC", "--source", "osm",
                                    "--no-junctions", "--no-outlines", "--output", "x.kml"])
        self.assertFalse(read_kml("x.kml").contains(at(1.5, 3, east_m=9)))
        code, out, _ = run_main(["--road", "Conn Ave NW", "--state", "DC", "--source", "osm",
                                 "--no-junctions", "--outlines", "both", "--output", "b.kml"])
        self.assertEqual(code, 0, out)
        self.assertIn("Combining 1 pavement outline(s) with the buffered centerlines", out)
        g = read_kml("b.kml")
        self.assertTrue(g.contains(at(1.5, 3, east_m=9)), "outline kept")
        self.assertTrue(g.contains(at(4, 3, east_m=5)), "centerline kept")
        # The same run again doesn't replace b.kml: it saves b_2.kml beside it.
        before = open("b.kml", encoding="utf-8").read()
        code, out, again = run_main(["--road", "Conn Ave NW", "--state", "DC", "--source", "osm",
                                     "--no-junctions", "--no-outlines", "--output", "b.kml"])
        self.assertEqual((code, again), (0, "b_2.kml"), out)
        self.assertIn("Note: b.kml is already in the folder; saving as b_2.kml instead.", out)
        self.assertIn("Saved: b_2.kml", out)
        self.assertEqual(open("b.kml", encoding="utf-8").read(), before)

    def test_outline_modes(self):
        """on: the outline replaces the centerline it covers; both: union of the two."""
        def layer():
            return rk.Layer([(LineString([(0, 0), (100, 0)]), {"highway": "primary"})], "EPSG:32618", "osm")
        to_wgs = lambda poly: rk._reproject(poly, "EPSG:32618", "EPSG:4326")
        narrow = to_wgs(Polygon([(10, -3), (90, -3), (90, 3), (10, 3)]))    # 6 m, narrower than 14 m
        on, both = layer(), layer()
        self.assertEqual(rk.apply_outlines([on], [narrow]), 1)
        self.assertEqual(rk.apply_outlines([both], [narrow], keep_lines=True), 1)
        self.assertAlmostEqual(sum(l.length for l, _ in on.lines), 20, delta=1)
        self.assertAlmostEqual(sum(l.length for l, _ in both.lines), 100, delta=0.01)
        self.assertEqual(len(on.polys), 1)
        self.assertEqual(len(both.polys), 1)
        p = rk.build_parser()
        self.assertEqual(p.parse_args([]).outlines, "on")
        self.assertEqual(p.parse_args(["--outlines"]).outlines, "on")
        self.assertEqual(p.parse_args(["--outlines", "Both"]).outlines, "both")
        self.assertEqual(p.parse_args(["--no-outlines"]).outlines, "off")
        self.assertEqual(p.parse_args(["--outlines", "off"]).outlines, "off")
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            p.parse_args(["--outlines", "maybe"])
        self.assertEqual(rk._batch_row_args({"outlines": "both"}), ["--outlines", "both"])
        self.assertEqual(rk._batch_row_args({"outlines": "no"}), ["--no-outlines"])
        self.assertEqual(rk._batch_row_args({"outlines": "yes"}), ["--outlines"])

    def test_junction_trim(self):
        """Like a turn between a wide road and a narrower one: the circle's
        bulge is cut off with a straight edge, the notch between the two
        flat road ends stays filled, and a failed trim leaves the circle."""
        a = LineString([(-60, 20), (0, 0)]).buffer(10, cap_style=2, join_style=2)
        b = LineString([(0, 0), (0, -60)]).buffer(6, cap_style=2, join_style=2)
        disc = rk._junction_disc((0, 0), [20, 12])
        (fill,), trimmed, kept = rk.trim_junction_fill([disc], [a, b])
        self.assertEqual((trimmed, kept), (1, 0))
        self.assertTrue(fill.within(disc.buffer(1e-6)))
        self.assertTrue(fill.contains(Point(2, 2)), "notch between the road ends")
        self.assertFalse(a.union(b).contains(Point(2, 2)))
        self.assertTrue(disc.contains(Point(8, 8)))
        self.assertFalse(fill.contains(Point(8, 8)), "bulge beyond the roads")
        left = []
        self.assertEqual(rk.trim_junction_fill([disc], [], left), ([disc], 0, 1), "nothing to trim to")
        self.assertEqual(len(left), 1)
        self.assertAlmostEqual(left[0][0], 0, delta=1e-6)
        self.assertAlmostEqual(left[0][1], 0, delta=1e-6)
        self.assertIn("No drawn road", left[0][2])
        real = rk.road_tracks._query_tree
        rk.road_tracks._query_tree = lambda *a: (_ for _ in ()).throw(RuntimeError("GEOS error"))
        try:
            self.assertEqual(rk.trim_junction_fill([disc], [a, b]), ([disc], 0, 1), "failure keeps the circle")
        finally:
            rk.road_tracks._query_tree = real

    def test_pins_for_junctions_left_round(self):
        def pins(path):
            text = open(path, encoding="utf-8").read()
            out = []
            for pm in re.findall(r"<Placemark.*?</Placemark>", text, re.S):
                c = re.search(r"<Point[ >].*?<coordinates>(.*?)</coordinates>", pm, re.S)
                if c:
                    lon, lat = map(float, c.group(1).split(",")[:2])
                    out.append((lon, lat, re.search(r"<description>(.*?)</description>", pm, re.S).group(1)))
            return out
        args = ["--road", "Connecticut Ave NW", "--state", "DC", "--source", "osm", "--no-outlines"]
        code, out, path = run_main(args + ["--output", "ok.kml"])
        self.assertEqual(code, 0, out)
        self.assertEqual(pins("ok.kml"), [], "every junction trimmed: no pins")
        real = rk.road_tracks._query_tree
        rk.road_tracks._query_tree = lambda *a: (_ for _ in ()).throw(RuntimeError("TopologyException"))
        try:
            code, out, _ = run_main(args + ["--output", "round.kml"])
        finally:
            rk.road_tracks._query_tree = real
        self.assertEqual(code, 0, out)
        self.assertIn("each marked with a pin in the KML", out)
        got = pins("round.kml")
        self.assertTrue(got)
        self.assertIn("Junctions left round (", open("round.kml", encoding="utf-8").read())
        newark = at(2, 3)                                # Connecticut x Newark
        self.assertTrue(any(abs(lon - newark.x) < 1e-5 and abs(lat - newark.y) < 1e-5 for lon, lat, _ in got))
        self.assertTrue(all("Trimming failed: TopologyException" in d for _, _, d in got))
        # the polygons are unaffected by the pins, and the circles really are round
        self.assertTrue(read_kml("round.kml").contains(at(2, 3, east_m=7.3, north_m=1.5)))

    def test_junctions_and_ramps(self):
        corner = at(2, 3, east_m=7.3, north_m=1.5)        # just past a 14 m road, into Newark St
        code, out, _ = run_main(["--road", "Connecticut Ave NW", "--state", "DC", "--source", "osm",
                                 "--no-outlines", "--output", "j.kml"])
        self.assertIn("Intersection fill trimmed to the roads", out)
        run_main(["--road", "Connecticut Ave NW", "--state", "DC", "--source", "osm",
                  "--no-outlines", "--no-junctions", "--output", "nj.kml"])
        # the circle's bulge into the cross street (not drawn) is trimmed off
        self.assertFalse(read_kml("j.kml").contains(corner))
        self.assertFalse(read_kml("nj.kml").contains(corner))
        self.assertTrue(read_kml("j.kml").contains(at(2, 3, east_m=6.5)))
        ramp_mid = Point((NODES[6100][1] + NODES[1025][1]) / 2, (NODES[6100][0] + NODES[1025][0]) / 2)
        code, out, _ = run_main(["--road", "I-95", "--state", "DC", "--source", "osm", "--ramps",
                                 "--no-outlines", "--output", "r.kml"])
        self.assertEqual(code, 0, out)
        self.assertTrue(read_kml("r.kml").contains(ramp_mid))
        run_main(["--road", "I-95", "--state", "DC", "--source", "osm", "--no-outlines",
                  "--output", "nr.kml"])
        self.assertFalse(read_kml("nr.kml").contains(ramp_mid))

    def test_old_name(self):
        code, out, path = run_main(["--road", "Lee Hwy", "--state", "DC", "--source", "osm",
                                    "--no-outlines"])
        self.assertEqual(code, 0, out)
        self.assertTrue(read_kml(path).contains(at(4, 2.5)))

    def test_clip_osm(self):
        code, out, path = run_main(["--road", "Connecticut Ave NW", "--state", "DC", "--source", "osm",
                                    "--from", "Macomb St NW", "--to", "Ordway St NW", "--no-outlines"])
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "Connecticut_Ave_NW_Macomb_St_NW_to_Ordway_St_NW_DC_osm.kml")
        g = read_kml(path)
        self.assertTrue(g.contains(at(2, 3)))
        self.assertTrue(g.contains(at(1, 3, north_m=-10)), "pad past the cross street")
        self.assertFalse(g.contains(at(0.5, 3)))
        self.assertFalse(g.contains(at(4, 3)))

    def test_clip_points(self):
        a, b = ll(1, 3), ll(2, 3)
        code, out, path = run_main(["--road", "Connecticut Ave NW", "--state", "DC", "--source", "osm",
                                    "--from", f"{a[0]},{a[1]}", "--to", f"{b[0]},{b[1]}",
                                    "--no-outlines", "--output", "p.kml"])
        self.assertEqual(code, 0, out)
        g = read_kml("p.kml")
        self.assertTrue(g.contains(at(1.5, 3)))
        self.assertFalse(g.contains(at(3, 3)))

    def test_bad_cross_street(self):
        code, out, _ = run_main(["--road", "Connecticut Ave NW", "--state", "DC", "--source", "osm",
                                 "--from", "Nowhere St NW", "--to", "Ordway St NW"])
        self.assertEqual(code, 1)
        self.assertIn("Couldn't find 'Nowhere St NW' near the road", out)

    def test_source_errors(self):
        self.assertEqual(run_main(["--road", "x", "--state", "DC", "--source", "auto,osm"])[0], 2)
        self.assertEqual(run_main(["--road", "x", "--state", "DC", "--source", "bing"])[0], 2)
        code, out, _ = run_main(["--road", "Main St", "--state", "MD, VA", "--city", "Rockville"])
        self.assertIn("single --state", out)

    def test_error_reply_rotates_to_next_server(self):
        FAULTS["name_once"] = True
        code, out, path = run_main(["--road", "Cathedral Ave NW", "--state", "DC", "--source", "osm",
                                    "--no-outlines", "--no-junctions"])
        self.assertEqual(code, 0, out)
        self.assertIn("couldn't finish the query", out)
        self.assertIn("Attempt 2", out)
        self.assertIn("Found 2 OSM way(s)", out)

    def test_list_aliases_offline(self):
        code, out, _ = run_main(["--road", "Cathedral Ave NW", "--state", "DC", "--list-aliases"])
        self.assertIn("Cathedral Avenue Northwest", out)
        self.assertFalse(QUERIES)


@unittest.skipUnless(HAVE_GPD, "geopandas not installed")
class TigerTests(TempDirTest):
    def test_dc_without_county(self):
        code, out, path = run_main(["--road", "Cathedral Ave NW", "--state", "DC", "--source", "tiger"])
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "Cathedral_Ave_NW_DC_tiger.kml")
        self.assertIn(("ROADS", "11001", 2024), DOWNLOADS)
        self.assertIn(("ROADS", "11001", date.today().year), DOWNLOADS)

    def test_featnames_alias_and_multistate(self):
        code, out, path = run_main(["--road", "MD 355", "--state", "MD, DC", "--county",
                                    "Montgomery County", "--source", "osm,tiger", "--no-outlines"])
        self.assertEqual(code, 0, out)
        self.assertIn("Rockville Pike; 1 found via TIGER alternate names", out)
        self.assertEqual(path, "MD_355_Montgomery_County_MD_DC_osm_tiger.kml")

    def test_tiger_needs_county_outside_dc(self):
        code, out, _ = run_main(["--road", "Main St", "--state", "MD, DC", "--source", "tiger"])
        self.assertEqual(code, 1)
        self.assertIn("requires --county for: Maryland", out)

    def test_tiger_clip_and_junctions(self):
        code, out, path = run_main(["--road", "Connecticut Ave NW", "--state", "DC", "--source", "tiger",
                                    "--from", "Macomb St NW", "--to", "Ordway St NW"])
        self.assertEqual(code, 0, out)
        g = read_kml(path)
        self.assertTrue(g.contains(at(2, 3)))
        self.assertFalse(g.contains(at(4, 3)))
        self.assertFalse(g.contains(at(2, 3, east_m=7.3, north_m=1.5)), "junction bulge trimmed")
        self.assertTrue(g.contains(at(2, 3, east_m=6.5)))

    def test_combined_sources_warning(self):
        code, out, path = run_main(["--road", "Cathedral Ave NW", "--state", "DC", "--source",
                                    "tiger,osm", "--no-outlines"])
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "Cathedral_Ave_NW_DC_osm_tiger.kml")


# ===========================================================================
# 4. GPS tracks
# ===========================================================================
def grid_network(category):
    ways = [w for w in WAYS if w["id"] != 300]
    return rt.RoadNetwork(ways, NODES, category, rt.utm_epsg([LON0]))


def walk_points(cells, step_m):
    pts = []
    for (r1, c1), (r2, c2) in zip(cells, cells[1:]):
        a, b = ll(r1, c1), ll(r2, c2)
        n = max(1, int(rt.haversine(*a, *b) / step_m))
        pts += [(a[0] + (b[0] - a[0]) * i / n, a[1] + (b[1] - a[1]) * i / n) for i in range(n)]
    return pts + [ll(*cells[-1])]


def make_trip(pts, category, noise=0.0, secs=2):
    import random
    random.seed(3)
    t0 = datetime(2026, 10, 30, 9, 0, tzinfo=timezone(timedelta(hours=-4)))
    out = [rt.TrackPoint(t0 + timedelta(seconds=secs * i),
                         la + random.gauss(0, noise) * M_LAT, lo + random.gauss(0, noise) * M_LON,
                         None, None, "x") for i, (la, lo) in enumerate(pts)]
    return rt.Trip(category, rt._downsample(out, category))


def names_of(res, min_len=5):
    return {t.get("name") for l, t in res.lines if l.length > min_len}


class MatchingTests(unittest.TestCase):
    def test_dense_noisy_drive(self):
        net = grid_network("drive")
        res = rt.match_trip(net, make_trip(walk_points([(0, 0), (0, 3), (4, 3), (4, 5)], 10), "drive", 6))
        self.assertEqual(names_of(res), {"Cathedral Avenue Northwest", "Connecticut Avenue Northwest",
                                         "Porter Street Northwest"})
        self.assertAlmostEqual(sum(l.length for l, _ in res.lines), 1800, delta=40)
        self.assertEqual(res.breaks, 0)
        self.assertNotIn(90, res.way_ids, "sidewalk used while driving")
        self.assertGreaterEqual(len(net.junction_nodes(res.nodes, res.way_ids)), 3)

    def test_sparse_points_route_around_corners(self):
        net = grid_network("drive")
        sparse = [ll(0, 0), (LAT0 + 1.2 * DLAT, LON0 + 1.6 * DLON),
                  (LAT0 + 3.5 * DLAT, LON0 + 2.6 * DLON), ll(5, 3)]
        res = rt.match_trip(net, rt.Trip("drive", [rt.TrackPoint(None, a, b, None, None, "x")
                                                   for a, b in sparse]))
        self.assertAlmostEqual(sum(l.length for l, _ in res.lines), 1600, delta=120)
        self.assertEqual(res.breaks, 0)

    def test_walk_uses_sidewalk_when_on_it(self):
        net = grid_network("walk")
        pts = [(NODES[5001][0] + i * DLAT / 4, NODES[5001][1]) for i in range(17)]
        res = rt.match_trip(net, make_trip(pts, "walk", 1.5, 20))
        self.assertIn(90, res.way_ids)


class AgainstOneWayTests(unittest.TestCase):
    """Going against a one-way tag (a wrong tag, or a bike in a contraflow lane
    nobody tagged) used to lose the whole stretch once the points were far apart."""

    def ll(self, x, y=0.0):
        return LAT0 + y / 111_000.0, LON0 + x / (111_000.0 * math.cos(math.radians(LAT0)))

    def net(self, category, tags, extra=()):
        nodes = {i: self.ll(i * 200) for i in range(21)}
        ways = [{"id": 1, "nodes": list(nodes), "tags": {"highway": "secondary", "name": "Main St", **tags}}]
        for wid, pts, t in extra:
            ids = []
            for x, y in pts:
                same = [n for n, p in nodes.items() if p == self.ll(x, y)]
                ids.append(same[0] if same else len(nodes) + 1000)
                nodes[ids[-1]] = self.ll(x, y)
            ways.append({"id": wid, "nodes": ids, "tags": t})
        return rt.RoadNetwork(ways, nodes, category, rt.utm_epsg([LON0]))

    def trip(self, category, xy, secs):
        t0 = datetime(2026, 10, 30, 9, 0, tzinfo=timezone(timedelta(hours=-4)))
        return rt.Trip(category, [rt.TrackPoint(t0 + timedelta(seconds=secs * i), *self.ll(x, y), 5.0, None, "x")
                                  for i, (x, y) in enumerate(xy)])

    def length(self, res):
        return sum(l.length for l, _ in res.lines)

    def test_the_stretch_is_kept(self):
        for category, speed, secs in (("drive", 8, 10), ("drive", 20, 10), ("drive", 30, 10), ("drive", 25, 60),
                                      ("bike", 4, 10), ("bike", 6, 10), ("bike", 9, 10), ("other", 32, 10)):
            n = int(4000 / (speed * secs))
            xy = [(i * speed * secs, 3) for i in range(n + 1)]
            for tags in ({"oneway": "-1"}, {}):
                res = rt.match_trip(self.net(category, tags), self.trip(category, xy, secs))
                self.assertAlmostEqual(self.length(res), n * speed * secs, delta=25, msg=(category, speed, secs, tags))
                self.assertEqual((res.breaks, res.skipped, res.used), (0, 0, n + 1), (category, speed, secs, tags))

    def test_only_a_middle_stretch_is_against(self):
        # Two-way, then 1.2 km tagged the wrong way, then two-way again.
        net = self.net("drive", {})
        ways = [{"id": k, "nodes": list(range(a, b + 1)), "tags": {"highway": "secondary", "name": str(k), **t}}
                for k, a, b, t in ((1, 0, 7, {}), (2, 7, 13, {"oneway": "-1"}), (3, 13, 20, {}))]
        net = rt.RoadNetwork(ways, {i: self.ll(i * 200) for i in range(21)}, "drive", rt.utm_epsg([LON0]))
        res = rt.match_trip(net, self.trip("drive", [(i * 250, 3) for i in range(17)], 10))
        self.assertAlmostEqual(self.length(res), 4000, delta=25)
        self.assertEqual((res.breaks, res.skipped), (0, 0))

    def test_a_stray_point_is_still_skipped(self):
        # One point lands on a side street only reachable up its one-way: ignored, not visited.
        side = (2, [(2000, 0), (2000, 420)], {"highway": "secondary", "name": "Side St", "oneway": "-1"})
        xy = [(i * 250, 3) for i in range(17)]
        xy[8] = (2000, 400)
        res = rt.match_trip(self.net("drive", {}, [side]), self.trip("drive", xy, 10))
        self.assertEqual(names_of(res), {"Main St"})
        self.assertEqual(res.skipped, 1)
        self.assertAlmostEqual(self.length(res), 4000, delta=25)

    def test_impossible_jumps_still_break(self):
        # 3 km further on 10 s later: not one trip, whichever way the road runs.
        xy = [(0, 3), (150, 3), (300, 3), (3400, 3), (3550, 3), (3700, 3), (3850, 3)]
        for tags in ({"oneway": "-1"}, {}):
            res = rt.match_trip(self.net("drive", tags), self.trip("drive", xy, 10))
            self.assertEqual((res.breaks, res.skipped), (1, 2), tags)
            self.assertLess(self.length(res), 1000, tags)


class CornerCutTests(unittest.TestCase):
    """US 1 -> MD 410 on Nov 5: with a point a minute, a smoothed Timeline
    point drifting toward a side street used to pull the match through
    Sheridan St and 44th Ave. Real side-street driving must still be kept."""
    LAT0, LON0 = 38.9660, -76.9375

    def ll(self, east, north):
        return (self.LAT0 + north / 111_000.0,
                self.LON0 + east / (111_000.0 * math.cos(math.radians(self.LAT0))))

    def net(self):
        nodes = {}

        def node(e, n):
            nodes[len(nodes) + 1] = self.ll(e, n)
            return len(nodes)
        x0, xs, x44n, x44s = node(0, 0), node(4, 70), node(-480, 70), node(-480, -110)
        us1_n, us1_s, mid, w410 = node(25, 600), node(-12, -400), node(-250, -55), node(-900, -200)
        b1, b2 = node(-240, 160), node(4, 160)           # a residential block north of Sheridan
        ways = [
            {"id": 1, "nodes": [us1_s, x0, xs, b2, us1_n], "tags": {"highway": "primary", "ref": "US 1"}},
            {"id": 2, "nodes": [x0, mid, x44s, w410], "tags": {"highway": "primary", "ref": "MD 410"}},
            {"id": 3, "nodes": [xs, x44n], "tags": {"highway": "residential", "name": "Sheridan St"}},
            {"id": 4, "nodes": [x44n, x44s], "tags": {"highway": "residential", "name": "44th Ave"}},
            {"id": 5, "nodes": [b2, b1], "tags": {"highway": "residential", "name": "Tuckerman St"}},
            {"id": 6, "nodes": [b1, node(-240, 70)], "tags": {"highway": "residential", "name": "42nd Ave"}},
        ]
        # 42nd Ave meets Sheridan St mid-block
        ways[2]["nodes"] = [xs, len(nodes), x44n]
        return rt.RoadNetwork(ways, nodes, "drive", "EPSG:32618")

    def match(self, gps, minutes=1.0):
        t0 = datetime(2026, 11, 5, 22, 6, tzinfo=timezone(timedelta(hours=-5)))
        pts = [rt.TrackPoint(t0 + timedelta(minutes=minutes * i), *self.ll(e, n), None, "in passenger vehicle", "timeline", 1)
               for i, (e, n) in enumerate(gps)]
        return rt.match_trip(self.net(), rt.Trip("drive", pts), log=lambda *a: None).way_ids

    def test_smoothed_point_doesnt_cut_the_corner(self):
        for north in (-122, -92, -62, -30, -10):         # 410 is at -122, Sheridan St at +70
            self.assertEqual(self.match([(22, 500), (-60, 5), (-560, north), (-900, -200)]), {1, 2}, north)

    def test_real_side_street_trip_is_kept(self):
        self.assertTrue({3, 4} <= self.match([(22, 500), (-250, 72), (-900, -200)]))
        self.assertTrue({3, 4} <= self.match([(22, 500), (-250, 72), (-478, -20), (-900, -200)]))

    def test_roundabout_route_is_kept(self):
        """Down US 1, a loop round a residential block, then on to 410."""
        got = self.match([(22, 500), (-120, 162), (-242, 120), (-120, 68), (-560, -122)], minutes=0.5)
        self.assertTrue({5, 6, 3} <= got, got)


class TimelineQuirkTests(unittest.TestCase):
    """Google Timeline sometimes labels a drive as a stop, and puts an
    activity's start or end point kilometres away."""
    T0 = datetime(2026, 11, 5, 16, 40, tzinfo=timezone(timedelta(hours=-5)))

    def pt(self, minute, lat, lon, mode=None, act=None):
        return rt.TrackPoint(self.T0 + timedelta(minutes=minute), lat, lon, None, mode, "timeline", act)

    def drive_up_16th(self, start, end, step=1):
        return [self.pt(m, 38.917 + 0.0042 * (m - start), -77.0364) for m in range(start, end + 1, step)]

    def test_drive_labelled_as_a_stop_is_kept(self):
        walk = [self.pt(m, 38.9185 - 0.0002 * m, -77.0343, "walking", 0) for m in range(0, 7)]
        moving = self.drive_up_16th(8, 36)                      # 16:48-17:16, ~13 km north
        after = [self.pt(37 + m, 39.0352 + 0.004 * m, -77.0364, "in passenger vehicle", 1) for m in range(10)]
        acts = [(self.T0, self.T0 + timedelta(minutes=7), "walking"),
                (self.T0 + timedelta(minutes=36, seconds=16), self.T0 + timedelta(minutes=47), "in passenger vehicle")]
        visits = [(self.T0 + timedelta(minutes=7, seconds=10), self.T0 + timedelta(minutes=29)),
                  (self.T0 + timedelta(minutes=29), self.T0 + timedelta(minutes=36, seconds=16))]
        log = []
        kept = rt._drop_visits(walk + moving + after, visits, activities=acts, log=log.append)
        self.assertEqual(len(kept), len(walk) + len(moving) + len(after))
        drove = [p for p in kept if self.T0 + timedelta(minutes=8) <= p.t <= self.T0 + timedelta(minutes=36)]
        self.assertTrue(drove and all(rt.mode_category(p.mode) == "drive" for p in drove), [p.mode for p in drove])
        self.assertEqual(len(log), 1)
        self.assertIn("as a stop, but the GPS moved", log[0])
        self.assertIn("treating it as driving", log[0])

    def test_real_stop_is_still_dropped(self):
        # arrive, stay an hour (GPS barely moves), leave: the edge points are
        # already 1.4 km apart, but nothing moved in between
        pts = [self.pt(0, 39.7944, -75.5470), self.pt(1, 39.7981, -75.5475),
               self.pt(5, 39.7966, -75.5475), self.pt(30, 39.7967, -75.5474),
               self.pt(65, 39.7856, -75.5462), self.pt(66, 39.7746, -75.5444)]
        visits = [(self.T0 + timedelta(seconds=50), self.T0 + timedelta(minutes=65, seconds=1))]
        log = []
        kept = rt._drop_visits(pts, visits, log=log.append)
        self.assertEqual(log, [])
        self.assertNotIn(pts[2], kept)
        self.assertNotIn(pts[3], kept)

    def test_stray_activity_point_is_ignored(self):
        pts = self.drive_up_16th(0, 10)
        stray = self.pt(5.25, 39.168, -76.884, "in passenger vehicle")   # 25 km away for 15 s
        pts = sorted(pts + [stray], key=lambda p: p.t)
        self.assertNotIn(stray, rt._drop_spikes(pts))
        self.assertEqual(len(rt._drop_spikes(pts)), 11)
        # a real long jump after a long gap stays
        far = self.pt(120, 39.5, -77.0)
        self.assertIn(far, rt._drop_spikes(self.drive_up_16th(0, 3) + [far]))

    def test_timeline_file_end_to_end(self):
        """iPhone export: walk, then a drive Google labelled as two stops,
        then the drive Google did label, with a stray start point."""
        day = "2026-11-05T"
        segs = [
            {"startTime": day + "16:40:00.000-05:00", "endTime": day + "16:47:10.000-05:00",
             "activity": {"start": "geo:38.918500,-77.034300", "end": "geo:38.917100,-77.033100",
                          "topCandidate": {"type": "walking"}, "distanceMeters": "297"}},
            {"startTime": day + "16:47:10.000-05:00", "endTime": day + "17:09:02.000-05:00",
             "visit": {"topCandidate": {"semanticType": "Unknown", "placeLocation": "geo:38.995119,-77.036975"}}},
            {"startTime": day + "17:09:02.000-05:00", "endTime": day + "17:16:16.000-05:00",
             "visit": {"topCandidate": {"semanticType": "Unknown", "placeLocation": "geo:39.009518,-77.040222"}}},
            {"startTime": day + "17:16:16.000-05:00", "endTime": day + "17:30:00.000-05:00",
             "activity": {"start": "geo:39.167955,-76.884383", "end": "geo:39.0700,-77.0364",
                          "topCandidate": {"type": "in passenger vehicle"}, "distanceMeters": "7768"}},
        ]
        path = [{"point": f"geo:{38.917 + 0.0034 * m:.6f},-77.036400", "durationMinutesOffsetFromStartTime": str(47 + m)}
                for m in range(0, 44)]
        segs.append({"startTime": "2026-11-05T21:00:00.000Z", "endTime": "2026-11-05T23:00:00.000Z",
                     "timelinePath": path})
        tmp = tempfile.mkdtemp()
        f = os.path.join(tmp, "location-history.json")
        with open(f, "w", encoding="utf-8") as fh:
            json.dump(segs, fh)
        trips = rt.load_trips([f], "2026-11-05", list(rt.CATEGORIES), log=lambda *a: None)
        drives = [t for t in trips if t.category == "drive"]
        self.assertEqual(len(drives), 1, [(t.category, len(t.points)) for t in trips])
        d = drives[0].points
        self.assertLess(d[0].lat, 38.925)                 # starts down by 15th St / Columbia Rd
        self.assertGreater(d[-1].lat, 39.05)              # runs on past where Google's drive "began"
        self.assertTrue(all(p.lon < -77.0 for p in d), "stray Columbia, MD point dropped")


class ParserTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.d, ignore_errors=True)

    def write(self, name, body):
        p = os.path.join(self.d, name)
        with open(p, "w", encoding="utf-8") as fh:
            fh.write(body if isinstance(body, str) else json.dumps(body))
        return p

    def test_phone_export(self):
        p = self.write("Timeline.json", {"semanticSegments": [
            {"startTime": "2026-10-30T09:00:00.000-04:00", "endTime": "2026-10-30T09:20:00.000-04:00",
             "activity": {"start": {"latLng": "38.9300000°, -77.0700000°"},
                          "end": {"latLng": "38.9350000°, -77.0650000°"},
                          "topCandidate": {"type": "IN_PASSENGER_VEHICLE"}}},
            {"startTime": "2026-10-30T09:00:00.000-04:00", "endTime": "2026-10-30T11:00:00.000-04:00",
             "timelinePath": [{"point": "38.9310000°, -77.0690000°", "time": "2026-10-30T09:05:00.000-04:00"},
                              {"point": "38.9330000°, -77.0670000°", "time": "2026-10-30T09:10:00.000-04:00"},
                              {"point": "38.9350000°, -77.0650000°", "time": "2026-10-30T10:30:00.000-04:00"}]},
            {"startTime": "2026-10-30T09:20:00.000-04:00", "endTime": "2026-10-30T11:00:00.000-04:00",
             "visit": {"topCandidate": {"placeLocation": {"latLng": "38.935°, -77.065°"}}}},
            {"startTime": "2026-10-31T12:00:00.000-04:00", "endTime": "2026-10-31T13:00:00.000-04:00",
             "activity": {"start": {"latLng": "38.8°, -77.0°"}, "end": {"latLng": "39.8°, -78.0°"},
                          "topCandidate": {"type": "FLYING"}}}],
            "rawSignals": [{"position": {"LatLng": "38.9320000°, -77.0680000°", "accuracyMeters": 10,
                                         "timestamp": "2026-10-30T09:07:00.000-04:00"}},
                           {"position": {"LatLng": "38.9330000°, -77.0670000°", "accuracyMeters": 900,
                                         "timestamp": "2026-10-30T09:08:00.000-04:00"}}]})
        pts, acts, visits, kind = rt.read_track_file(p)
        self.assertIn("phone", kind)
        self.assertEqual(len(pts), 8)
        trips = rt.load_trips([p], "2026-10-30", log=lambda *a: None)
        self.assertEqual([t.category for t in trips], ["drive"])
        self.assertFalse(any(pt.t and pt.t.hour == 10 for pt in trips[0].points), "visit points dropped")

    def test_iphone_records_semantic(self):
        p = self.write("location-history.json", [
            {"startTime": "2026-10-30T09:00:00.000-04:00", "endTime": "2026-10-30T09:30:00.000-04:00",
             "activity": {"start": "geo:38.930000,-77.070000", "end": "geo:38.935000,-77.065000",
                          "topCandidate": {"type": "walking"}}},
            {"startTime": "2026-10-30T09:00:00.000-04:00", "endTime": "2026-10-30T11:00:00.000-04:00",
             "timelinePath": [{"point": "geo:38.931000,-77.069000", "durationMinutesOffsetFromStartTime": "5"},
                              {"point": "geo:38.933000,-77.067000", "durationMinutesOffsetFromStartTime": "15"}]}])
        trips = rt.load_trips([p], "2026-10-30", log=lambda *a: None)
        self.assertEqual([t.category for t in trips], ["walk"])
        p = self.write("Records.json", {"locations": [
            {"latitudeE7": 389300000, "longitudeE7": -770700000, "timestamp": "2026-10-30T13:00:00Z",
             "accuracy": 10, "activity": [{"activity": [{"type": "IN_VEHICLE", "confidence": 80}]}]},
            {"latitudeE7": 389350000, "longitudeE7": -770650000, "timestampMs": "1761829500000", "accuracy": 10}]})
        pts, _, _, kind = rt.read_track_file(p)
        self.assertEqual((kind, len(pts), pts[0].mode), ("Google Takeout Records.json", 2, "IN_VEHICLE"))
        p = self.write("2026_OCTOBER.json", {"timelineObjects": [{"activitySegment": {
            "startLocation": {"latitudeE7": 389300000, "longitudeE7": -770700000},
            "endLocation": {"latitudeE7": 389350000, "longitudeE7": -770650000},
            "duration": {"startTimestamp": "2026-10-30T13:00:00Z", "endTimestamp": "2026-10-30T13:20:00Z"},
            "activityType": "CYCLING", "waypointPath": {"waypoints": [{"latE7": 389320000, "lngE7": -770680000}]}}}]})
        pts, acts, _, kind = rt.read_track_file(p)
        self.assertEqual((len(pts), acts[0][2]), (3, "CYCLING"))

    def test_gpx_kml_geojson(self):
        gpx = ('<?xml version="1.0"?><gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1">'
               '<trk><trkseg><trkpt lat="38.93" lon="-77.07"><time>2026-10-30T13:00:00Z</time></trkpt>'
               '<trkpt lat="38.935" lon="-77.065"><time>2026-10-30T13:05:00Z</time></trkpt>'
               '</trkseg></trk></gpx>')
        kml = ('<kml xmlns="http://www.opengis.net/kml/2.2" xmlns:gx="http://www.google.com/kml/ext/2.2">'
               '<Placemark><gx:Track><when>2026-10-30T13:00:00Z</when><when>2026-10-30T13:05:00Z</when>'
               '<gx:coord>-77.07 38.93 0</gx:coord><gx:coord>-77.065 38.935 0</gx:coord></gx:Track>'
               '</Placemark></kml>')
        geo = {"type": "FeatureCollection", "features": [{"type": "Feature", "properties": {},
               "geometry": {"type": "LineString", "coordinates": [[-77.07, 38.93], [-77.065, 38.935]]}}]}
        for name, body, kind in (("t.gpx", gpx, "GPX"), ("t.kml", kml, "KML"), ("t.geojson", geo, "GeoJSON")):
            pts, _, _, k = rt.read_track_file(self.write(name, body))
            self.assertEqual((k, len(pts)), (kind, 2))

    def test_long_gap_inside_one_drive_stays_one_trip(self):
        path = [{"point": f"{38.93 + i * 0.01:.4f}°, -77.07°",
                 "time": f"2026-10-30T09:{m:02d}:00.000-04:00"} for i, m in enumerate((0, 5, 25, 30))]
        act = {"startTime": "2026-10-30T09:00:00.000-04:00", "endTime": "2026-10-30T09:40:00.000-04:00",
               "activity": {"topCandidate": {"type": "IN_PASSENGER_VEHICLE"}}}
        seg = {"startTime": "2026-10-30T09:00:00.000-04:00", "endTime": "2026-10-30T11:00:00.000-04:00",
               "timelinePath": path}
        one = rt.load_trips([self.write("a.json", {"semanticSegments": [act, seg]})], "2026-10-30",
                            log=lambda *a: None)
        two = rt.load_trips([self.write("b.json", {"semanticSegments": [seg]})], "2026-10-30",
                            log=lambda *a: None)
        self.assertEqual((len(one), len(two)), (1, 2))

    def test_download_boxes_cover_the_track(self):
        t0 = datetime(2026, 10, 30, 9, tzinfo=timezone.utc)
        pts = [rt.TrackPoint(t0 + timedelta(seconds=10 * i), 38.9 + i * 0.0005, -77.0, None, None, "x")
               for i in range(20)]
        pts += [rt.TrackPoint(t0 + timedelta(seconds=400 + 10 * i), 38.94 + i * 0.0005, -77.0,
                              None, None, "x") for i in range(20)]
        trip = rt.Trip("drive", pts)
        boxes = rt.cells_to_boxes(rt.trip_cells(trip))
        for p in pts:                                        # every point is inside a box
            self.assertTrue(any(s <= p.lat <= n and w <= p.lon <= e for s, w, n, e in boxes))
        # corridor is wider across the 3 km gap than along the dense stretches
        width = lambda lat: sum(e - w for s, w, n, e in boxes if s <= lat < n)
        self.assertGreater(width(38.925), width(38.897))
        for batch in rt.batch_boxes(boxes, max_km2=5):
            self.assertLessEqual(sum(rt.box_area_km2(b) for b in batch), 5 + max(rt.box_area_km2(b) for b in batch))

    def test_iphone_utc_path_points_get_local_time(self):
        """The iPhone export stamps path points in UTC but activities locally."""
        p = self.write("location-history.json", [
            {"startTime": "2026-10-30T23:10:00.000-04:00", "endTime": "2026-10-30T23:50:00.000-04:00",
             "activity": {"start": "geo:38.930000,-77.070000", "end": "geo:38.935000,-77.065000",
                          "topCandidate": {"type": "in passenger vehicle"}}},
            {"startTime": "2026-10-31T02:00:00.000Z", "endTime": "2026-10-31T04:00:00.000Z",
             "timelinePath": [{"point": "geo:38.931000,-77.069000", "durationMinutesOffsetFromStartTime": "75"},
                              {"point": "geo:38.933000,-77.067000", "durationMinutesOffsetFromStartTime": "80"}]}])
        trips = rt.load_trips([p], "2026-10-30", log=lambda *a: None)   # 03:15Z = 23:15 on the 30th
        self.assertEqual(len(trips), 1)
        times = [rt.local_time(q.t).strftime("%d %H:%M") for q in trips[0].points]
        self.assertEqual(times, sorted(times))
        self.assertTrue(all(t.startswith("30 23:") for t in times), times)

    def test_dates(self):
        self.assertEqual(rt.parse_date_spec("2026-02"), (date(2026, 2, 1), date(2026, 2, 28)))
        self.assertEqual(rt.parse_date_spec("2026-10-01..2026-10-31")[1], date(2026, 10, 31))
        self.assertIsNone(rt.parse_date_spec("all"))
        with self.assertRaises(ValueError):
            rt.parse_date_spec("Oct 5")
        segs = [{"startTime": f"2026-{m:02d}-{d:02d}T09:00:00.000-04:00",
                 "endTime": f"2026-{m:02d}-{d:02d}T10:00:00.000-04:00",
                 "timelinePath": [{"point": "38.93°, -77.07°", "time": f"2026-{m:02d}-{d:02d}T09:00:00.000-04:00"}]}
                for m in (1, 2, 3) for d in range(1, 20)]
        p = self.write("big.json", {"semanticSegments": segs})
        with self.assertRaises(ValueError):
            rt.load_trips([p], None, log=lambda *a: None)


class TrackEndToEndTests(TempDirTest):
    def timeline(self):
        """A drive along Cathedral then up Connecticut, Timeline-style (sparse)."""
        route = walk_points([(0, 0), (0, 3), (4, 3)], 250)
        t0 = datetime(2026, 10, 30, 9, 0)
        path = [{"point": f"{a:.7f}°, {b:.7f}°", "time": (t0 + timedelta(seconds=30 * i)).isoformat() + ".000-04:00"}
                for i, (a, b) in enumerate(route)]
        data = {"semanticSegments": [
            {"startTime": "2026-10-30T09:00:00.000-04:00", "endTime": "2026-10-30T09:30:00.000-04:00",
             "activity": {"start": {"latLng": path[0]["point"]}, "end": {"latLng": path[-1]["point"]},
                          "topCandidate": {"type": "IN_PASSENGER_VEHICLE"}}},
            {"startTime": "2026-10-30T09:00:00.000-04:00", "endTime": "2026-10-30T11:00:00.000-04:00",
             "timelinePath": path}]}
        with open("Timeline.json", "w", encoding="utf-8") as fh:
            json.dump(data, fh)
        return "Timeline.json"

    def test_track_run(self):
        code, out, path = run_main(["--track", self.timeline(), "--date", "2026-10-30"])
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "track_2026-10-30_osm.kml")
        g = read_kml(path)
        for p in (at(0, 1.5), at(0, 2.5), at(2, 3), at(3.5, 3)):
            self.assertTrue(g.contains(p), p)
        self.assertFalse(g.contains(at(5, 2)), "Quebec St wasn't driven")
        self.assertFalse(g.contains(at(2, 3.8)), "Newark St east of Connecticut wasn't driven")
        self.assertTrue(g.contains(at(1.5, 3, east_m=9)), "pavement outline used")
        self.assertTrue(g.contains(at(0, 3, east_m=-7.3, north_m=1.5)), "turn corner filled")
        self.assertTrue(g.contains(at(0, 3, east_m=2, north_m=-1)), "notch at the turn filled")
        self.assertFalse(g.contains(at(0, 3, east_m=5, north_m=-5)), "bulge outside the turn trimmed")

    def test_track_survives_overpass_errors(self):
        """An error inside a 200 reply is reported and the request is split."""
        FAULTS["big_track_requests"] = True
        try:
            code, out, path = run_main(["--track", self.timeline(), "--date", "2026-10-30", "--no-outlines"])
        finally:
            FAULTS["big_track_requests"] = False
        self.assertEqual(code, 0, out)
        self.assertIn("couldn't finish the query: runtime error", out)
        self.assertIn("Splitting this request", out)
        self.assertTrue(read_kml(path).contains(at(2, 3)))

    def test_track_all_downloads_fail(self):
        FAULTS["all_track_requests"] = True
        try:
            code, out, _ = run_main(["--track", self.timeline(), "--date", "2026-10-30", "--source", "osm"])
        finally:
            FAULTS["all_track_requests"] = False
        self.assertEqual(code, 1)
        self.assertIn("no OSM road data for these trips", out)
        self.assertIn("re-run with --wait", out)
        self.assertNotIn("0.0 km", out)

    def network_queries(self):
        return [q for q in QUERIES if "out skel qt" in q]

    def test_track_default_uses_osm_only_when_it_matches(self):
        code, out, path = run_main(["--track", self.timeline(), "--date", "2026-10-30"])
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "track_2026-10-30_osm.kml")
        self.assertFalse(DOWNLOADS, "no TIGER/Line downloads needed")

    @unittest.skipUnless(HAVE_GPD, "geopandas not installed")
    def test_track_tiger_only(self):
        code, out, path = run_main(["--track", self.timeline(), "--date", "2026-10-30", "--source", "tiger"])
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "track_2026-10-30_tiger.kml")
        self.assertIn("Counties: District of Columbia", out)
        self.assertIn(("ROADS", "11001", 2024), DOWNLOADS)
        self.assertFalse(self.network_queries(), "OSM shouldn't be asked")
        g = read_kml(path)
        for p in (at(0, 1.5), at(2, 3), at(3.5, 3)):
            self.assertTrue(g.contains(p), p)
        self.assertFalse(g.contains(at(5, 2)))

    @unittest.skipUnless(HAVE_GPD, "geopandas not installed")
    def test_track_osm_and_tiger_combined(self):
        code, out, path = run_main(["--track", self.timeline(), "--date", "2026-10-30", "--source", "osm,tiger"])
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "track_2026-10-30_osm_tiger.kml")
        self.assertIn("km OSM + ", out)

    @unittest.skipUnless(HAVE_GPD, "geopandas not installed")
    def test_track_default_falls_back_when_osm_is_down(self):
        FAULTS["all_track_requests"] = True
        try:
            code, out, path = run_main(["--track", self.timeline(), "--date", "2026-10-30"])
        finally:
            FAULTS["all_track_requests"] = False
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "track_2026-10-30_tiger.kml")
        self.assertIn("Using TIGER/Line to fill what OSM couldn't match", out)
        self.assertTrue(read_kml(path).contains(at(2, 3)))

    @unittest.skipUnless(HAVE_GPD, "geopandas not installed")
    def test_track_default_fills_a_road_missing_from_osm(self):
        conn = [w["id"] for w in WAYS if w["tags"].get("name") == "Connecticut Avenue Northwest"]
        FAULTS["hide_ways"] = set(conn)
        try:
            code, out, path = run_main(["--track", self.timeline(), "--date", "2026-10-30", "--no-outlines"])
        finally:
            FAULTS["hide_ways"] = set()
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "track_2026-10-30_tiger.kml")
        self.assertIn("OSM went the long way round", out)
        g = read_kml(path)
        self.assertTrue(g.contains(at(2.5, 3)), "Connecticut from TIGER/Line")
        self.assertTrue(g.contains(at(0, 1.5)), "Cathedral")
        for c in (2, 4):
            self.assertFalse(g.contains(at(2.5, c)), f"OSM's detour on column {c} left out")

    def test_track_downloads_each_area_once(self):
        """Two trips over the same streets, in separate groups: one OSM download."""
        self.timeline()
        data = json.load(open("Timeline.json", encoding="utf-8"))
        later = json.loads(json.dumps(data).replace("2026-10-30T09", "2026-10-30T15")
                           .replace("2026-10-30T10", "2026-10-30T16").replace("2026-10-30T11", "2026-10-30T17"))
        data["semanticSegments"] += later["semanticSegments"]
        with open("Twice.json", "w", encoding="utf-8") as fh:
            json.dump(data, fh)
        real = rt.group_trips
        rt.group_trips = lambda trips, **kw: [[t] for t in trips]     # force one group per trip
        try:
            code, out, path = run_main(["--track", "Twice.json", "--date", "2026-10-30", "--no-outlines"])
        finally:
            rt.group_trips = real
        self.assertEqual(code, 0, out)
        self.assertIn("Trip group 2 of 2", out)
        self.assertIn("Downloading OSM roads for all trips at once: 1 request(s)", out)
        self.assertEqual(len(self.network_queries()), 1, out)
        self.assertEqual(out.count("km OSM"), 2, out)
        self.assertTrue(read_kml(path).contains(at(2, 3)))

    def test_request_cap(self):
        self.assertEqual(rt.MAX_REQUEST_KM2, 80.0)
        boxes = [(38.9, -77.1 + i * 0.05, 38.95, -77.05 + i * 0.05) for i in range(6)]   # ~24 km² each
        self.assertEqual([len(b) for b in rt.batch_boxes(boxes)], [3, 3])

    def test_track_option_errors(self):
        self.timeline()
        self.assertEqual(run_main(["--track", "Timeline.json", "--road", "x"])[0], 2)
        self.assertEqual(run_main(["--track", "Timeline.json", "--source", "xml", "a.osm"])[0], 2)
        self.assertEqual(run_main(["--track", "Timeline.json", "--travel-modes", "boat"])[0], 2)
        code, out, _ = run_main(["--track", "Timeline.json", "--date", "2026-10-29"])
        self.assertEqual(code, 1)
        self.assertIn("No trips", out)


# ===========================================================================
# Photos and the line (--photos, --line, --line-only)
# ===========================================================================
import struct                       # noqa: E402

def _ifd(entries, start):
    """entries: [(tag, type, count, raw bytes)] sorted; returns bytes laid out at offset `start`."""
    n = len(entries)
    data_off = start + 2 + 12 * n + 4
    head, tail = struct.pack("<H", n), b""
    for tag, typ, count, raw in sorted(entries):
        if len(raw) <= 4:
            head += struct.pack("<HHI", tag, typ, count) + raw.ljust(4, b"\0")
        else:
            head += struct.pack("<HHII", tag, typ, count, data_off + len(tail))
            tail += raw + (b"\0" if len(raw) % 2 else b"")
    return head + struct.pack("<I", 0) + tail

def _ascii(s): b = s.encode() + b"\0"; return (2, len(b), b)
def _rats(*vals):
    raw = b"".join(struct.pack("<II", int(round(v * 10000)), 10000) for v in vals)
    return (5, len(vals), raw)
def _dms(x):
    x = abs(x); d = int(x); m = int((x - d) * 60); s = (x - d - m / 60) * 3600
    return _rats(d, m, s)

def jpeg_with_exif(when=None, offset=None, lat=None, lon=None, acc=None, alt=None, gps_time=None):
    exif = []
    if when: exif.append((0x9003,) + _ascii(when))
    if offset: exif.append((0x9011,) + _ascii(offset))
    gps = []
    if lat is not None:
        gps += [(1,) + _ascii("N" if lat >= 0 else "S"), (2,) + _dms(lat),
                (3,) + _ascii("E" if lon >= 0 else "W"), (4,) + _dms(lon)]
    if acc is not None: gps.append((0x1F,) + _rats(acc))
    if alt is not None: gps += [(5, 1, 1, bytes([0 if alt >= 0 else 1])), (6,) + _rats(abs(alt))]
    if gps_time:
        d, (h, m, s) = gps_time
        gps += [(0x1D,) + _ascii(d), (7,) + _rats(h, m, s)]
    # IFD0 with pointers; sizes are fixed so lay out IFD0, then Exif IFD, then GPS IFD
    ifd0_entries = lambda e_off, g_off: [(0x8769, 4, 1, struct.pack("<I", e_off))] + (
        [(0x8825, 4, 1, struct.pack("<I", g_off))] if gps else [])
    ifd0_len = len(_ifd(ifd0_entries(0, 0), 8))
    e_off = 8 + ifd0_len
    exif_b = _ifd(exif, e_off)
    g_off = e_off + len(exif_b)
    gps_b = _ifd(gps, g_off) if gps else b""
    tiff = b"II*\0" + struct.pack("<I", 8) + _ifd(ifd0_entries(e_off, g_off), 8) + exif_b + gps_b
    app1 = b"Exif\0\0" + tiff
    return b"\xff\xd8\xff\xe1" + struct.pack(">H", len(app1) + 2) + app1 + b"\xff\xd9"


try:
    import exifread                 # noqa: F401
    HAVE_EXIFREAD = True
except ImportError:
    HAVE_EXIFREAD = False

T_DAY = datetime(2026, 10, 30, 9, 0, tzinfo=timezone(timedelta(hours=-4)))


def photo_list(path, rows):
    """Write a photo list CSV like Waytrace's: (name, minutes after 9:00, lat, lon[, acc])."""
    with open(path, "w", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh)
        w.writerow(rt.PHOTO_LIST_COLUMNS)
        for r in rows:
            name, minutes, lat, lon = r[:4]
            acc = r[4] if len(r) > 4 else ""
            t = (T_DAY + timedelta(minutes=minutes)).isoformat()
            w.writerow([name, t, "" if lat is None else lat, "" if lon is None else lon, acc, "", "0"])
    return path


class PhotoTests(TempDirTest):
    def sparse_trip(self):
        """Two Timeline-style points 4 minutes apart, on Cathedral and Porter midway
        between Wisconsin and Connecticut: either avenue fits."""
        pts = [rt.TrackPoint(T_DAY, *ll(0, 2.5), None, "IN_PASSENGER_VEHICLE", "timeline"),
               rt.TrackPoint(T_DAY + timedelta(minutes=4), *ll(4, 2.5), None, "IN_PASSENGER_VEHICLE", "timeline")]
        return rt.Trip("drive", pts)

    def test_photo_list(self):
        photo_list("p.csv", [("IMG_1", 2, *ll(2, 2), 6), ("IMG_2", 3, None, None), ("IMG_3", 5, 0, 0)])
        got = rt.read_photos(["p.csv"], log=lambda *a: None)
        self.assertEqual([p.name for p in got], ["IMG_1", "IMG_2", "IMG_3"])
        self.assertEqual((got[0].acc, got[0].t), (6.0, T_DAY + timedelta(minutes=2)))
        self.assertIsNone(got[1].lat)
        self.assertIsNone(got[2].lat, "0,0 is no location")

    @unittest.skipUnless(HAVE_EXIFREAD, "exifread not installed")
    def test_photo_folder(self):
        os.makedirs("pics/sub")
        with open("pics/IMG_0001.JPG", "wb") as fh:
            fh.write(jpeg_with_exif("2026:10:30 09:02:00", "-04:00", 38.9312345, -77.0612345, 4.5, 31.2))
        with open("pics/sub/IMG_0002.HEIC", "wb") as fh:     # GPS clock only (UTC)
            fh.write(jpeg_with_exif("2026:10:30 09:03:00", None, gps_time=("2026:10:30", (13, 3, 30))))
        with open("pics/IMG_0003.JPG", "wb") as fh:          # no time zone at all
            fh.write(jpeg_with_exif("2026:10:30 09:04:00", None))
        with open("pics/notes.txt", "w") as fh:
            fh.write("not a photo")
        log = []
        got = rt.read_photos(["pics"], log=log.append)
        self.assertEqual([p.name for p in got], ["IMG_0001", "IMG_0002"])
        a, b = got
        self.assertEqual(a.t, T_DAY + timedelta(minutes=2))
        self.assertAlmostEqual(a.lat, 38.9312345, places=6)
        self.assertAlmostEqual(a.lon, -77.0612345, places=6)
        self.assertEqual((a.acc, a.alt), (4.5, 31.2))
        self.assertEqual(b.t, datetime(2026, 10, 30, 13, 3, 30, tzinfo=timezone.utc))
        self.assertIsNone(b.lat)
        self.assertIn("1 without a time and time zone (left out)", log[0])

    def test_photos_steer_the_match(self):
        net = grid_network("drive")
        conn = {w["id"] for w in WAYS if w["tags"].get("name", "").startswith("Connecticut")}
        wisc = {w["id"] for w in WAYS if w["tags"].get("name", "").startswith("Wisconsin")}
        quiet = dict(log=lambda *a: None)
        for side, ways, col in (("Wisconsin", wisc, 2), ("Connecticut", conn, 3)):
            photo = rt.Photo("IMG_1", T_DAY + timedelta(minutes=2), *ll(2, col), 5.0, None, False)
            (trip,) = rt.add_photos([self.sparse_trip()], [photo], **quiet)
            self.assertEqual(len(trip.points), 3)
            self.assertEqual(trip.points[1].seg, "photo")
            got = rt.match_trip(net, trip, **quiet).way_ids
            self.assertTrue(got & ways, f"photo on {side} should pull the route there: {got}")

    def test_photos_that_dont_fit_are_left_out(self):
        log = []
        photos = [rt.Photo("far", T_DAY + timedelta(minutes=2), 38.99, -77.07, None, None, False),     # 6 km off
                  rt.Photo("stopped", T_DAY + timedelta(minutes=30), *ll(2, 2), None, None, False),
                  rt.Photo("nowhere", T_DAY + timedelta(minutes=2), None, None, None, None, False)]
        (trip,) = rt.add_photos([self.sparse_trip()], photos, log=log.append)
        self.assertEqual(len(trip.points), 2)
        self.assertIn("0 added to the trips they were taken on", log[0])
        self.assertIn("1 taken while stopped or outside these trips", log[0])
        self.assertIn("1 off the trip's path at the time (left out)", log[0])

    def timeline(self, gap_hours=0):
        """A Timeline drive 09:00-09:20 along Cathedral then up Connecticut."""
        route = walk_points([(0, 0), (0, 3), (4, 3)], 250)
        path = []
        for i, (a, b) in enumerate(route):
            t = T_DAY + timedelta(seconds=60 * i) + (timedelta(hours=gap_hours) if gap_hours and i >= 3 else timedelta(0))
            if gap_hours and i >= 3:
                a += 0.5                                   # 55 km north after the gap
            path.append({"point": f"{a:.7f}°, {b:.7f}°", "time": t.isoformat()})
        last = path[2] if gap_hours else path[-1]
        data = {"semanticSegments": [
            {"startTime": T_DAY.isoformat(), "endTime": last["time"],
             "activity": {"start": {"latLng": path[0]["point"]}, "end": {"latLng": last["point"]},
                          "topCandidate": {"type": "IN_PASSENGER_VEHICLE"}}},
            {"startTime": T_DAY.isoformat(), "endTime": (T_DAY + timedelta(hours=8)).isoformat(),
             "timelinePath": path}]}
        with open("Timeline.json", "w", encoding="utf-8") as fh:
            json.dump(data, fh)
        return "Timeline.json", len(route) + 2      # the path, and the activity's start and end

    def test_line_only(self):
        tl, n = self.timeline()
        photo_list("p.csv", [("IMG_10", 2.5, *ll(0, 1.2), 5),         # own location
                             ("IMG_11", 6.5, None, None),               # placed by time
                             ("IMG_12", 60 * 5, None, None),             # hours from any point: unplaced
                             ("IMG_13", -60 * 24, *ll(1, 1))])           # the day before: not this line
        code, out, path = run_main(["--track", tl, "--date", "2026-10-30", "--photos", "p.csv", "--line-only"])
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "track_2026-10-30_line.kml")
        self.assertFalse(QUERIES, "a line needs no downloads")
        self.assertIn(f"Line: {n} point(s), 2 photo(s); 1 photo(s) without a location were too far", out)
        text = open(path, encoding="utf-8").read()
        coords = re.search(r"<LineString>.*?<coordinates>\s*(.*?)\s*</coordinates>", text, re.S).group(1).split()
        self.assertEqual(len(coords), n + 2, "every point plus a vertex per photo")
        lon, lat = ll(0, 1.2)[1], ll(0, 1.2)[0]
        names = re.findall(r"<Placemark><name>(.*?)</name>", text)        # points and photos
        self.assertEqual(coords[names.index("IMG_10")], f"{lon:.7f},{lat:.7f}", "vertices in time order")
        self.assertIn("<name>Points and photos (2 photos)</name>", text)
        # Timeline's times are whole minutes, so the photo goes where it fits on the way,
        # not after the 09:02 point it was already behind
        self.assertIn("<name>IMG_10</name><description>Taken 09:02:30, location from the photo. "
                      "Between the points at 09:01:00 and 09:02:00.</description>", text)
        self.assertIn("Taken 09:06:30, no location in the photo, so placed on the line by time.", text)
        self.assertIn("#wtPhotoByTime", text)
        self.assertNotIn("IMG_12", text)
        self.assertNotIn("IMG_13", text)
        self.assertEqual(names[names.index("IMG_10") - 1], "09:01:00", "the folder follows the line")

    def test_line_breaks_at_long_far_gaps(self):
        tl, n = self.timeline(gap_hours=2)
        code, out, path = run_main(["--track", tl, "--date", "2026-10-30", "--line-only", "--output", "mine.kml"])
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "mine.kml", "--output names the line itself with --line-only")
        self.assertEqual(open(path, encoding="utf-8").read().count("<LineString>"), 2)

    def test_line_and_roads(self):
        tl, _ = self.timeline()
        photo_list("p.csv", [("IMG_10", 2.5, *ll(0, 1.2), 5)])
        args = ["--track", tl, "--date", "2026-10-30", "--photos", "p.csv", "--line", "--no-outlines"]
        code, out, path = run_main(args)
        self.assertEqual(code, 0, out)
        self.assertEqual(path, "track_2026-10-30_osm.kml")
        self.assertIn("Saved: track_2026-10-30_line.kml", out)
        self.assertIn("Photos with a location: 1 added to the trips they were taken on.", out)
        code, out, path = run_main(args + ["--output", "x.kml"])
        self.assertEqual((code, path), (0, "x.kml"), out)
        self.assertIn("Saved: x_line.kml", out)
        code, out, path = run_main(args)
        self.assertIn("Saved: track_2026-10-30_line_2.kml", out, "never replaced")

    def test_minute_times_place_photos_where_they_fit(self):
        """Points stamped to the minute (Timeline) let a photo move a gap either way to
        where it fits; exact times (a recording) keep it in its place in time."""
        def pts(seconds):
            return [rt.TrackPoint(T_DAY + timedelta(minutes=m, seconds=seconds), *ll(0, c), None, None, "x")
                    for m, c in enumerate((0, 1, 2, 3))]
        photo = rt.Photo("IMG_1", T_DAY + timedelta(minutes=2, seconds=20), *ll(0, 1.5), None, None, False)
        self.assertEqual(rt.photo_slot(pts(0), photo), 2, "between the 09:01 and 09:02 points, where it is")
        self.assertEqual(rt.photo_slot(pts(7), photo), 3, "exact times: after 09:02:07, as taken")
        self.assertEqual(rt.time_slack(pts(0)[0]), 60.0)
        self.assertEqual(rt.time_slack(pts(7)[0]), 0.0)
        # for the roads: with minute times the photo is used, in its place; with exact
        # times it would double back behind the 09:02:07 point by 100 m, so it isn't
        quiet = dict(log=lambda *a: None)
        (t,) = rt.add_photos([rt.Trip("drive", pts(0))], [photo], **quiet)
        self.assertEqual([p.seg for p in t.points], ["x", "x", "photo", "x", "x"])
        far = photo._replace(lat=ll(0, 0.5)[0], lon=ll(0, 0.5)[1])           # 300 m behind
        log = []
        (t,) = rt.add_photos([rt.Trip("drive", pts(7))], [far], log=log.append)
        self.assertEqual(len(t.points), 4)
        self.assertIn("1 off the trip's path", log[0])

    def test_options_go_with_track(self):
        self.assertEqual(run_main(["--road", "x", "--state", "DC", "--line"])[0], 2)
        self.assertEqual(run_main(["--road", "x", "--state", "DC", "--photos", "p.csv"])[0], 2)
        code, out, _ = run_main(["--track", self.timeline()[0], "--photos", "missing_folder", "--line-only"])
        self.assertEqual(code, 1)
        self.assertIn("Photos: can't find missing_folder", out)
        self.assertEqual(rk._batch_row_args({"photos": "a; b", "line": "yes", "line_only": "no"}),
                         ["--photos", "a", "b", "--line"])


WAYTRACE_HEADER = ("segment,time_utc,unix_time,latitude,longitude,horizontal_accuracy_m,altitude_m,"
                   "vertical_accuracy_m,speed_mps,speed_accuracy_mps,course_deg,course_accuracy_deg,activity")


def write_recording(path, points, start=T_DAY):
    """A Waytrace recording CSV: points are (seconds after start, lat, lon[, accuracy[, activity]])."""
    with open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write(WAYTRACE_HEADER + "\n")
        for p in points:
            secs, lat, lon = p[:3]
            acc = p[3] if len(p) > 3 else 5.0
            act = p[4] if len(p) > 4 else "automotive"
            t = start + timedelta(seconds=secs)
            fh.write(f"0,{t.astimezone(timezone.utc):%Y-%m-%dT%H:%M:%S.000Z},{t.timestamp():.3f},{lat:.7f},{lon:.7f},"
                     f"{acc},,,,,,,{act}\n")
    return path


def write_recording_kml(path, points, start=T_DAY, photo=True):
    """A Waytrace recording's KML, laid out like the app's (Exporter.kml): the line, the
    points in time order, a photo and a gap, and the stationary points in a hidden folder,
    as the app did it until Dec 23, 2026 (now it leaves them out).
    points are (seconds after start, lat, lon[, accuracy[, activity]])."""
    def fix(p, visible):
        secs, lat, lon = p[:3]
        acc = p[3] if len(p) > 3 else 5.0
        act = p[4] if len(p) > 4 else "automotive"
        t = (start + timedelta(seconds=secs)).astimezone(timezone.utc)
        data = [("time_local", (start + timedelta(seconds=secs)).isoformat()),
                ("time_utc", f"{t:%Y-%m-%dT%H:%M:%S}.000Z"), ("latitude", f"{lat:.7f}"), ("longitude", f"{lon:.7f}"),
                ("horizontal_accuracy_m", f"{acc:.1f}"), ("altitude_m", "120.0")]
        if act:
            data.append(("activity", act))
        data.append(("segment", "0"))
        return (f"<Placemark><name>{t:%H:%M:%S}</name>" + ("" if visible else "<visibility>0</visibility>")
                + f"<TimeStamp><when>{t:%Y-%m-%dT%H:%M:%S}.000Z</when></TimeStamp><styleUrl>#fix</styleUrl><ExtendedData>"
                + "".join(f'<Data name="{k}"><value>{v}</value></Data>' for k, v in data)
                + f"</ExtendedData><Point><coordinates>{lon:.7f},{lat:.7f}</coordinates></Point></Placemark>")
    moving = [p for p in points if (p[4] if len(p) > 4 else "automotive") != "stationary"]
    still = [p for p in points if (p[4] if len(p) > 4 else "automotive") == "stationary"]
    t0 = start.astimezone(timezone.utc)
    x = ['<?xml version="1.0" encoding="UTF-8"?>', '<kml xmlns="http://www.opengis.net/kml/2.2">', "<Document>",
         f"<name>{os.path.splitext(os.path.basename(path))[0]}</name>",
         '<Style id="track"><LineStyle><color>ff0000ff</color><width>4</width></LineStyle></Style>',
         '<Style id="fix"><IconStyle><scale>0.6</scale></IconStyle></Style>', "<Folder>", "<name>track</name>",
         "<Placemark><name>Track</name><styleUrl>#track</styleUrl><LineString><coordinates>"
         + " ".join(f"{p[2]:.7f},{p[1]:.7f}" for p in moving) + "</coordinates></LineString></Placemark>",
         "<Folder>", "<name>Points and photos (1 photo)</name>"]
    x += [fix(p, True) for p in moving]
    if photo:
        lat, lon = moving[0][1], moving[0][2]
        x.append(f"<Placemark><name>IMG_0001</name><TimeStamp><when>{t0:%Y-%m-%dT%H:%M:%S}.500Z</when></TimeStamp>"
                 f'<styleUrl>#wtPhoto</styleUrl><ExtendedData><Data name="time_utc"><value>{t0:%Y-%m-%dT%H:%M:%S}.500Z</value></Data>'
                 f"</ExtendedData><Point><coordinates>{lon + 0.01:.7f},{lat:.7f}</coordinates></Point></Placemark>")
    x += ["</Folder>", "<Folder>", "<name>Stationary (hidden)</name>", "<visibility>0</visibility>"]
    x += [fix(p, False) for p in still]
    x += ["</Folder>", "<Folder>", "<name>Gaps (1)</name>",
          f'<Placemark><name>Gap</name><TimeSpan><begin>{t0:%Y-%m-%dT%H:%M:%S}.000Z</begin></TimeSpan><styleUrl>#gap</styleUrl>'
          f"<LineString><coordinates>0,0 1,1</coordinates></LineString></Placemark>", "</Folder>",
          "</Folder>", "</Document>", "</kml>"]
    with open(path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(x) + "\n")
    return path


def drive_along(cells, start_s, step_m=20.0, secs_per_point=2):
    """Dense recording points along grid cells, one every step_m."""
    return [(start_s + secs_per_point * i, lat, lon) for i, (lat, lon) in enumerate(walk_points(cells, step_m))]


class RecordingTests(TempDirTest):
    def test_reading_a_recording(self):
        write_recording("2026-10-30_09-00-00.csv", [
            (0, *ll(0, 0)), (10, *ll(0, 0.2), 5.0, "stationary"), (20, *ll(0, 0.4)),
            (30, *ll(0, 0.6), 80.0), (40, *ll(0, 0.8), 5.0, "walking"), (50, *ll(0, 1), 5.0, "")])
        pts, _, _, kind = rt.read_track_file("2026-10-30_09-00-00.csv")
        self.assertEqual(kind, "Waytrace recording")
        self.assertEqual([p.mode for p in pts], ["IN_VEHICLE", "IN_VEHICLE", "IN_VEHICLE", "WALKING", None],
                         "a red light keeps the drive's mode; the 80 m point is left out")
        self.assertEqual(pts[0].t, T_DAY)
        self.assertEqual(pts[0].acc, 5.0)

    def test_reading_a_recording_kml(self):
        """The backup keeps only a recording's KML: read it like the CSV, the hidden
        stationary points too, and not its photos or gaps."""
        rows = [(0, *ll(0, 0)), (10, *ll(0, 0.2), 5.0, "stationary"), (20, *ll(0, 0.4)),
                (30, *ll(0, 0.6), 80.0), (40, *ll(0, 0.8), 5.0, "walking"), (50, *ll(0, 1), 5.0, "")]
        write_recording_kml("2026-10-30_09-00-00.kml", rows)
        write_recording("2026-10-30_09-00-00.csv", rows)
        pts, _, _, kind = rt.read_track_file("2026-10-30_09-00-00.kml")
        self.assertEqual(kind, "Waytrace recording")
        self.assertEqual([p.mode for p in pts], ["IN_VEHICLE", "IN_VEHICLE", "IN_VEHICLE", "WALKING", None])
        self.assertEqual([p.t for p in pts], [p.t for p in rt.read_track_file("2026-10-30_09-00-00.csv")[0]])
        self.assertEqual((pts[0].t, pts[0].acc, pts[1].lat), (T_DAY, 5.0, round(ll(0, 0.2)[0], 7)))
        # road_to_kml's own line KML reads the same way, keeping its activity types
        trip = [rt.TrackPoint(T_DAY + timedelta(seconds=30 * i), *ll(0, i), 8.0, "IN_PASSENGER_VEHICLE", "x")
                for i in range(3)]
        text, _, _ = rt.line_kml("Line", "x", trip)
        with open("line.kml", "w", encoding="utf-8") as fh:
            fh.write(text)
        pts, _, _, kind = rt.read_track_file("line.kml")
        self.assertEqual((kind, len(pts), pts[0].mode, pts[2].t), ("Waytrace recording", 3, "IN_PASSENGER_VEHICLE",
                                                                   T_DAY + timedelta(seconds=60)))
        with open("plain.kml", "w", encoding="utf-8") as fh:            # other KMLs: as before
            fh.write('<kml xmlns="http://www.opengis.net/kml/2.2"><Placemark><LineString><coordinates>'
                     "-77.07,38.93 -77.06,38.94</coordinates></LineString></Placemark></kml>")
        self.assertEqual(rt.read_track_file("plain.kml")[3], "KML")

    def test_picking_recordings_by_date(self):
        os.makedirs("recs")
        for name in ("2026-10-28_08-00-00.csv", "2026-10-29_22-00-00.csv", "2026-10-30_12-00-00.csv",
                     "2026-11-02_08-00-00.csv"):
            write_recording(os.path.join("recs", name), [(0, *ll(0, 0)), (60, *ll(0, 1))])
        with open("recs/2026-10-30_12-00-00.log.json", "w") as fh:
            fh.write("{}")
        files, looked = rt.recording_files(["recs"], date(2026, 10, 30), date(2026, 10, 30))
        # the 29 Oct one may run past midnight (the next starts on the 30th); the 28 Oct one can't
        self.assertEqual([os.path.basename(f) for f in files], ["2026-10-29_22-00-00.csv", "2026-10-30_12-00-00.csv"])
        self.assertEqual(looked, 4)
        with self.assertRaises(ValueError):
            rt.recording_files(["nowhere"], None, None)
        # The backup keeps KMLs: a KML is read where there's no CSV of the same name;
        # other KMLs in the folder (road maps) aren't.
        write_recording_kml("recs/2026-10-30_12-00-00.kml", [(0, *ll(0, 0)), (60, *ll(0, 1))])
        write_recording_kml("recs/2026-10-31_08-00-00.KML", [(0, *ll(0, 0)), (60, *ll(0, 1))])
        write_recording_kml("recs/roads_2026-10-30_12-00-00.kml", [(0, *ll(0, 0)), (60, *ll(0, 1))])
        self.assertTrue(rt._RECORDING_NAME.match("2026-12-23_00-00-00-2.kml"), "how the app names a second one")
        files, looked = rt.recording_files(["recs"], date(2026, 10, 31), date(2026, 10, 31))
        self.assertEqual([os.path.basename(f) for f in files], ["2026-10-30_12-00-00.csv", "2026-10-31_08-00-00.KML"])
        self.assertEqual(looked, 5)

    def timeline_and_recording(self):
        """Timeline: four sparse points down the middle of the grid, 09:00-09:06, where
        Wisconsin and Connecticut fit equally. The recording drove Wisconsin 09:01-09:05."""
        path = [{"point": f"{a:.7f}°, {b:.7f}°", "time": (T_DAY + timedelta(minutes=m)).isoformat()}
                for m, (a, b) in ((0, ll(0, 2.5)), (2, ll(1.5, 2.5)), (4, ll(3, 2.5)), (6, ll(4, 2.5)))]
        with open("Timeline.json", "w", encoding="utf-8") as fh:
            json.dump({"semanticSegments": [
                {"startTime": T_DAY.isoformat(), "endTime": (T_DAY + timedelta(minutes=7)).isoformat(),
                 "activity": {"topCandidate": {"type": "IN_PASSENGER_VEHICLE"}}},
                {"startTime": T_DAY.isoformat(), "endTime": (T_DAY + timedelta(hours=1)).isoformat(),
                 "timelinePath": path}]}, fh)
        os.makedirs("recs", exist_ok=True)
        write_recording("recs/2026-10-30_09-01-30.csv", drive_along([(0, 2), (4, 2)], 90, secs_per_point=5))
        write_recording("recs/2026-10-29_07-00-00.csv", [(0, *ll(5, 5)), (60, *ll(5, 4))],
                        start=T_DAY - timedelta(days=1, hours=2))

    def test_recordings_take_the_place_of_timeline_points(self):
        self.timeline_and_recording()
        log = []
        pts, _, _ = rt.read_points(["Timeline.json"], "2026-10-30", log=log.append, recordings=["recs"])
        self.assertIn("  Recordings: 1 of 2 have points on these dates.", log)
        self.assertIn("  Recordings cover 3 min; 2 point(s) from the other files in that time left out.", log)
        timeline = [p for p in pts if p.acc is None]
        self.assertEqual([p.t.minute for p in timeline], [0, 6], "09:02 and 09:04 are inside the recording")
        wisc = {w["id"] for w in WAYS if w["tags"].get("name", "").startswith("Wisconsin")}
        code, out, path = run_main(["--track", "Timeline.json", "--date", "2026-10-30", "--recordings", "recs",
                                    "--no-outlines", "--no-junctions"])
        self.assertEqual(code, 0, out)
        g = read_kml(path)
        self.assertTrue(g.contains(at(2, 2)), "Wisconsin, from the recording")
        self.assertFalse(g.contains(at(2, 3)), "not Connecticut")

    def test_recording_kmls_work_the_same(self):
        """The same recording as a KML (all the backup keeps of it) gives the same result."""
        self.timeline_and_recording()
        n = len(rt.read_track_file("recs/2026-10-30_09-01-30.csv")[0])
        for name in ("2026-10-30_09-01-30", "2026-10-29_07-00-00"):
            pts, _, _, _ = rt.read_track_file(f"recs/{name}.csv")
            rows = [((p.t - T_DAY).total_seconds(), p.lat, p.lon) for p in pts]
            write_recording_kml(f"recs/{name}.kml", rows, photo=False)
            os.remove(f"recs/{name}.csv")
        log = []
        rt.read_points(["Timeline.json"], "2026-10-30", log=log.append, recordings=["recs"])
        self.assertIn("  Recordings: 1 of 2 have points on these dates.", log)
        self.assertIn(f"  2026-10-30_09-01-30.kml: Waytrace recording, {n} point(s)", log)
        self.assertIn("  Recordings cover 3 min; 2 point(s) from the other files in that time left out.", log)

    def test_recordings_on_the_line(self):
        self.timeline_and_recording()
        code, out, path = run_main(["--track", "Timeline.json", "--date", "2026-10-30", "--recordings", "recs",
                                    "--line-only"])
        self.assertEqual(code, 0, out)
        text = open(path, encoding="utf-8").read()
        self.assertIn("<Data name=\"horizontal_accuracy_m\"><value>5.0</value></Data>", text)
        inside, before = ll(1.5, 2.5), ll(0, 2.5)              # Timeline's 09:02 and 09:00 points
        self.assertNotIn(f"{inside[1]:.7f},{inside[0]:.7f}", text, "inside the recording: left out")
        self.assertIn(f"{before[1]:.7f},{before[0]:.7f}", text)

    def test_recordings_option_and_batch(self):
        self.assertEqual(run_main(["--road", "x", "--state", "DC", "--recordings", "recs"])[0], 2)
        self.assertEqual(rk._batch_row_args({"recordings": "D:/iCloud/Recordings"}),
                         ["--recordings", "D:/iCloud/Recordings"])


class MirrorStatsTests(TempDirTest):
    def setUp(self):
        super().setUp()
        self.path = os.path.join(self.tmp, "stats.txt")
        os.environ["ROAD_TO_KML_MIRROR_STATS"] = self.path

    def tearDown(self):
        os.environ["ROAD_TO_KML_MIRROR_STATS"] = os.path.join(STATS_DIR, "overpass_mirror_stats.txt")
        install_fakes()
        super().tearDown()

    def test_every_attempt_is_counted_and_kept(self):
        import requests
        m = rk.OVERPASS_MIRRORS
        plan = []

        class Resp:
            status_code, reason, text = 504, "Gateway Timeout", ""

        def fake(url, query, timeout=130):
            what = plan.pop(0)
            if what == "504":
                raise requests.HTTPError("HTTP 504", response=Resp())
            if what == "refused":
                raise requests.ConnectionError("Connection refused")
            if what == "busy":
                return {"elements": [], "remark": "runtime error: rate_limited"}
            return {"elements": []}
        rk._overpass_post = fake
        quiet = contextlib.redirect_stdout(io.StringIO())
        plan[:] = ["504", "refused", "busy", "ok"]
        with quiet:
            self.assertEqual(rk.overpass_json("[out:json];"), {"elements": []})
        plan[:] = ["ok"]
        with contextlib.redirect_stdout(io.StringIO()):
            rk.overpass_json("[out:json];")
        text = open(self.path, encoding="utf-8").read()
        data = ms.load(self.path)["mirrors"]
        self.assertEqual(data[m[0]]["outcomes"], {"HTTP 504 Gateway Timeout": 1, "Succeeded": 1})
        self.assertEqual(data[m[1]]["outcomes"], {ms.CONNECTION: 1})
        self.assertEqual(data[m[2]]["outcomes"], {ms.BUSY: 1})
        self.assertEqual(data[m[3]]["outcomes"], {"Succeeded": 1})
        self.assertRegex(text, re.escape(m[0]) + r"\s+2\s+1\s+50\.0%")
        self.assertRegex(text, re.escape(m[4]) + r"\s+0\s+0\s+-\s+never tried")
        self.assertIn("HTTP 504 Gateway Timeout", text)

    def test_damaged_file_is_set_aside(self):
        with open(self.path, "w", encoding="utf-8") as fh:
            fh.write("someone edited this\n")
        with contextlib.redirect_stdout(io.StringIO()) as out:
            ms.record("https://example.org/api/interpreter", ms.SUCCEEDED, 1.0)
        self.assertIn("couldn't read the mirror tally", out.getvalue())
        self.assertTrue([f for f in os.listdir(self.tmp) if ".unreadable-" in f])
        self.assertEqual(ms.load(self.path)["mirrors"]["https://example.org/api/interpreter"]["outcomes"],
                         {"Succeeded": 1})

    def test_file_problems_never_stop_a_run(self):
        os.environ["ROAD_TO_KML_MIRROR_STATS"] = os.path.join(self.tmp, "no", "such", "dir", "s.txt")
        ms._warned = False
        with contextlib.redirect_stdout(io.StringIO()) as out:
            ms.record("u", ms.SUCCEEDED, 1.0)
            ms.record("u", ms.SUCCEEDED, 1.0)
        self.assertEqual(out.getvalue().count("couldn't update the mirror tally"), 1)


class BatchTests(TempDirTest):
    def test_batch(self):
        with open("trips.csv", "w", newline="", encoding="utf-8") as fh:
            w = csv.writer(fh)
            w.writerow(["Road", "State", "From", "To", "Output", "Junctions", "Notes", "Visited"])
            w.writerow(["Connecticut Ave NW", "DC", "Macomb St NW", "Ordway St NW", "a.kml", "no", "lunch run", "2026-10-30"])
            w.writerow(["# commented out", "", "", "", "", "", "", ""])
            w.writerow(["Cathedral Ave NW", "Atlantis", "", "", "b.kml", "", "", ""])
            w.writerow(["Cathedral Ave NW", "DC", "", "", "c.kml", "", "", ""])
        code, out, _ = run_main(["--batch", "trips.csv", "--source", "osm", "--no-outlines"])
        self.assertEqual(code, 1, out)                       # one row failed
        self.assertIn("ignoring column(s) visited", out)
        self.assertIn("2 succeeded, 1 failed", out)
        self.assertIn("State not recognised: 'Atlantis'", out)
        self.assertTrue(os.path.exists("a.kml") and os.path.exists("c.kml"))
        with open("a.kml", encoding="utf-8") as fh:
            self.assertIn("lunch run", fh.read())


# ===========================================================================
# 5. Browser interface server (road_to_kml_ui.py)
# ===========================================================================
import threading                    # noqa: E402
import urllib.error                 # noqa: E402
import urllib.request               # noqa: E402

FAKE_RUNNER = """import sys
sys.path.insert(0, {here!r})
import test_road_to_kml as T
import road_to_kml as rk
T.install_fakes()
T.install_flightaware()
rk.main(sys.argv[1:])
"""


# ---------------------------------------------------------------------------
# Flights (--flight, --flights), with a stand-in for FlightAware's AeroAPI
# ---------------------------------------------------------------------------

FA_NOW = datetime(2026, 10, 31, 12, 0, tzinfo=timezone.utc)
FA_AIRPORTS = {                       # code: (ICAO, latitude, longitude, time zone)
    "DCA": ("KDCA", 38.8521, -77.0377, "America/New_York"), "ORD": ("KORD", 41.9786, -87.9048, "America/Chicago"),
    "DFW": ("KDFW", 32.8968, -97.0380, "America/Chicago"), "SFO": ("KSFO", 37.6190, -122.3749, "America/Los_Angeles"),
}


def utc(day, hour, minute=0):
    return datetime(2026, 10, day, hour, minute, tzinfo=timezone.utc)


def fa_flight(ident, orig, dest, off, on, **more):
    """A flight as AeroAPI describes it (the fields road_flights uses)."""
    def place(c):
        icao, _, _, tz = FA_AIRPORTS[c]
        return {"code": icao, "code_icao": icao, "code_iata": c, "code_lid": c, "timezone": tz, "name": c, "city": c}
    z = lambda t: t.strftime("%Y-%m-%dT%H:%M:%SZ") if t else None          # noqa: E731
    f = {"ident": ident, "ident_icao": ident, "ident_iata": None, "fa_flight_id": f"{ident}-{off:%d%H%M}-schedule-0001",
         "cancelled": False, "diverted": False, "origin": place(orig), "destination": place(dest),
         "scheduled_out": z(off - timedelta(minutes=25)), "actual_out": z(off - timedelta(minutes=15)),
         "scheduled_off": z(off - timedelta(minutes=10)), "actual_off": z(off),
         "actual_on": z(on), "actual_in": z(on + timedelta(minutes=8)) if on else None}
    f.update(more)
    return f


def fly(orig, dest, k):
    """(lat, lon, feet) a fraction k of the way, with a climb, a cruise and a descent."""
    (_, la, lo, _), (_, lb, lob, _) = FA_AIRPORTS[orig], FA_AIRPORTS[dest]
    bow = 0.4 * math.sin(math.pi * k)                       # not quite a straight line
    return la + (lb - la) * k + bow, lo + (lob - lo) * k, 35000 * min(1.0, k / 0.15, (1 - k) / 0.2)


FA_FLIGHTS = [
    fa_flight("UAL512", "DCA", "ORD", utc(30, 15, 0), utc(30, 16, 50)),
    fa_flight("AAL731", "DCA", "ORD", utc(30, 16, 30), utc(30, 18, 20)),
    fa_flight("UAL1204", "DCA", "ORD", utc(30, 18, 10), utc(30, 20, 0)),
    fa_flight("UAL600", "DCA", "ORD", utc(30, 15, 30), utc(30, 17, 20), cancelled=True),
    # a minute apart, the second a little slower
    fa_flight("UAL2400", "DCA", "ORD", utc(30, 21, 0), utc(30, 22, 50)),
    fa_flight("AAL2401", "DCA", "ORD", utc(30, 21, 1), utc(30, 22, 52)),
    fa_flight("SWA528", "DFW", "DCA", utc(29, 13, 0), utc(29, 15, 45)),
    fa_flight("SWA528", "DCA", "ORD", utc(29, 17, 0), utc(29, 18, 55)),
    fa_flight("AAL2177", "DFW", "SFO", utc(30, 21, 0), utc(31, 0, 40)),
    fa_flight("UAL88", "DFW", "SFO", utc(30, 3, 0), utc(30, 6, 40)),
    # leaves with UAL512, and gets there before the ones who change planes at ORD (connection_day)
    fa_flight("UAL7", "DCA", "SFO", utc(30, 15, 0), utc(30, 20, 30)),
    fa_flight("UAL99", "ORD", "SFO", utc(31, 9, 0), None),
]


class FakeFlightAware:
    """Answers the three AeroAPI lookups road_flights makes. `asked` lists them, `replies`
    keeps every answer (crosscheck.py hands them to the Swift port)."""

    def __init__(self):
        self.asked, self.replies, self.fail, self.keys = [], {}, [], set()

    def track(self, fid):
        f = next(f for f in FA_FLIGHTS if f["fa_flight_id"] == fid)
        o, d = f["origin"]["code_iata"], f["destination"]["code_iata"]
        off, on = rf._t(f["actual_off"]), rf._t(f["actual_on"])
        n = int((on - off).total_seconds() // 60)
        pos = [{"latitude": FA_AIRPORTS[o][1], "longitude": FA_AIRPORTS[o][2], "altitude": 0, "groundspeed": 12,
                "timestamp": rf._iso(off - timedelta(minutes=5)), "update_type": "X"}]
        for i in range(n + 1):
            lat, lon, ft = fly(o, d, i / n)
            pos.append({"fa_flight_id": None, "latitude": round(lat, 5), "longitude": round(lon, 5), "altitude": round(ft / 100),
                        "groundspeed": 440, "heading": 280, "altitude_change": "-",
                        "timestamp": rf._iso(off + timedelta(minutes=i)), "update_type": "A"})
        return {"actual_distance": 612, "positions": pos}

    def __call__(self, url, key):
        self.asked.append(url)
        self.keys.add(key)
        if self.fail:
            status, data = self.fail.pop(0)
        else:
            status, data = 200, self.answer(url)
        body = json.dumps(data).encode("utf-8")
        self.replies[url] = [status, body.decode("utf-8")]
        return status, body

    def answer(self, url):
        u = urllib.parse.urlparse(url)
        q = dict(urllib.parse.parse_qsl(u.query))
        parts = [urllib.parse.unquote(p) for p in u.path.split("/")[2:]]
        codes = lambda a: {a["code_icao"], a["code_iata"]}                 # noqa: E731
        inside = lambda f: rf._t(q["start"]) <= rf._t(f["scheduled_out"]) < rf._t(q["end"])      # noqa: E731
        if "start" in q and rf._t(q["start"]) < FA_NOW - timedelta(days=10):
            raise AssertionError("start is more than 10 days ago: AeroAPI refuses that")
        if parts[0] == "flights" and parts[-1] == "track":
            return self.track(parts[1])
        if parts[0] == "flights":
            return {"links": None, "num_pages": 1, "flights": [f for f in FA_FLIGHTS if f["ident"] == parts[1] and inside(f)]}
        if parts[0] == "airports" and parts[2:4] == ["flights", "to"]:
            hits = [f for f in FA_FLIGHTS if parts[1] in codes(f["origin"]) and parts[4] in codes(f["destination"]) and inside(f)]
            return {"links": None, "num_pages": 1, "flights": [{"segments": [f]} for f in hits]}
        raise AssertionError(url)


def install_flightaware():
    fake = FakeFlightAware()
    rf._http_get, rf._now, rf._sleep = fake, lambda: FA_NOW, lambda s: None
    os.environ["FLIGHTAWARE_API_KEY"] = "test-key"
    return fake


def taxi(t0, lat, lon, north, east, labels, step=10):
    """A plane taxiing at 7 m/s (with a stop halfway), with the phone's guesses at what it is."""
    pts, t = [], t0
    for i, a in enumerate(labels):
        pts.append((t, lat + north * 70 * i / 111320, lon + east * 70 * i / (111320 * math.cos(math.radians(lat))), 9.0, a))
        t += 400 if i == len(labels) // 2 else step
    return pts


def flight_day(ident="UAL512", air=True, wait=1200, late=900, drive=True, taxiing=False):
    """A recording of a drive in northwest DC, waiting at DCA, a flight (with or without points
    in the air) and walking around ORD: (seconds after 09:00 EDT, lat, lon, accuracy, activity).
    `taxiing`: with the taxiing at both ends too."""
    f = next(f for f in FA_FLIGHTS if f["ident"] == ident)
    off, on = ((rf._t(f[k]) - T_DAY).total_seconds() for k in ("actual_off", "actual_on"))
    pts = [(s, la, lo, 5.0, "automotive") for s, la, lo in drive_along([(0, 0), (0, 3), (4, 3)], 60, secs_per_point=5)] if drive else []
    dca, ord_ = FA_AIRPORTS["DCA"], FA_AIRPORTS["ORD"]
    pts += [(off - wait - 300 + 30 * i, dca[1] + 0.0003 * i, dca[2] - 0.004, 12.0, "walking") for i in range(8)]
    if air:
        n = int((on - off) // 20)
        for i in range(n + 1):
            if n // 3 < i < n // 2:
                continue                                   # no signal away from the window for a while
            lat, lon, _ = fly("DCA", "ORD", i / n)
            pts.append((off + (on - off) * i / n, lat + 0.0004, lon - 0.0003, 20.0, "stationary"))
    if taxiing:
        out = taxi(0, dca[1] + 0.0021, dca[2] - 0.0035, 0, 1, ["walking"] * 3 + ["automotive"] * 9)
        pts += [(off - 30 - out[-1][0] + t, *rest) for t, *rest in out]
        pts += taxi(on + 40, ord_[1] + 0.004, ord_[2] + 0.012, -0.5, 0, ["automotive"] * 4 + ["walking"] * 2 + ["cycling"] * 4)
    pts += [(on + late + 20 * i, ord_[1] - 0.0002 * i, ord_[2] + 0.012, 10.0, "walking") for i in range(12)]
    return pts


def write_seen(path, seen):
    """A recording's log: where the phone was while its GPS rested, (time, airport code, north in
    degrees), the last one while it had no signal."""
    spots = [{"time": t.timestamp(), "latitude": FA_AIRPORTS[c][1] + north, "longitude": FA_AIRPORTS[c][2] - 0.004} for t, c, north in seen]
    log = {"gaps": [], "battery": [], "rests": [{"from": 1.0, "to": 2.0, "wokeBy": "12 steps"}, {"from": 3.0, "to": 4.0, "seen": spots[:-1]}],
           "lost": [{"from": 5.0, "to": 6.0, "seen": spots[-1:]}]}
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(log, fh)


def connection_day(seen=0, wait=1200):
    """UAL512 to ORD, then a flight to SFO, with no fix at ORD: a point every 20 s for the first
    `seen` minutes, and none after that until SFO."""
    dca, sfo = FA_AIRPORTS["DCA"], FA_AIRPORTS["SFO"]
    off, land = ((utc(*t) - T_DAY).total_seconds() for t in ((30, 15, 0), (30, 22, 0)))
    pts = [(off - wait - 300 + 30 * i, dca[1] + 0.0003 * i, dca[2] - 0.004, 12.0, "walking") for i in range(8)]
    pts += [(off + 20 * i, *fly("DCA", "ORD", i / 330)[:2], 20.0, "stationary") for i in range(3 * seen)]
    return pts + [(land + 900 + 20 * i, sfo[1] - 0.0002 * i, sfo[2], 10.0, "walking") for i in range(12)]


# ---------------------------------------------------------------------------
# Train rides (road_trains.py)
# ---------------------------------------------------------------------------

def metro(r, east=0.0):
    """A place r rows up the subway line, some metres east of its western track."""
    return LAT0 + r * DLAT, LON0 + 5 * DLON + east * M_LON


def subway_day(label="walking", back=False):
    """A recording: a walk to the subway, a ride to its other end (no fixes in the tunnel but one
    at the station on the way; every 10 s in the open) and a walk from it: (seconds, lat, lon,
    accuracy, activity)."""
    pts = [(14 * i, *metro(5.2 - 0.09 * (12 - i), -14 - 3 * (i % 2)), 9.0, "walking") for i in range(13)]
    pts.append((168 + 330, *metro(10.0, 22), 20.0, label))      # "Middle", from its Wi-Fi
    for i in range(10):                                         # out in the open, 8 m/s
        pts.append((168 + 400 + 10 * i, *metro(12.1 + 0.42 * i, 3 + 4 * (-1) ** i), 12.0, "automotive" if i % 3 else label))
    end = pts[-1][0] + 90
    pts += [(end + 14 * i, LAT0 + 16 * DLAT, LON0 + 5 * DLON - (12 + 18 * i) * M_LON, 9.0, "walking") for i in range(14)]
    if back:
        pts = [(pts[-1][0] - p[0], *p[1:]) for p in reversed(pts)]
    return pts


def car_beside(gap=False):
    """The same way by car, on the road beside the tracks."""
    walk = [(14 * i, *metro(5.2 - 0.09 * (12 - i), 26), 9.0, "walking") for i in range(13)]
    drive = [(200 + 10 * i, *metro(5.25 + 0.55 * i, 24 + 3 * (-1) ** i), 8.0, "walking" if i < 2 else "automotive") for i in range(20)]
    if gap:
        drive = [p for i, p in enumerate(drive) if not 4 < i < 11]
    t = drive[-1][0] + 40
    return walk + drive + [(t + 14 * i, LAT0 + 16 * DLAT, LON0 + 5 * DLON - 18 * i * M_LON, 9.0, "walking") for i in range(14)]


def subway_timeline(kind="IN_SUBWAY"):
    """The ride in Google Timeline: a point every minute or two, and what it was."""
    t = lambda m: f"2026-10-30T09:{m:02d}:00.000-04:00"                          # noqa: E731
    pt = lambda r, e: "{:.7f}°, {:.7f}°".format(*metro(r, e))                     # noqa: E731
    path = [(1, 5.3, 30), (4, 10.1, -25), (6, 13.0, 40), (7, 14.8, -20), (9, 15.9, 30)]
    return {"semanticSegments": [
        {"startTime": t(0), "endTime": t(10), "timelinePath": [{"point": pt(r, e), "time": t(m)} for m, r, e in path]},
        {"startTime": t(0), "endTime": t(10), "activity": {
            "start": {"latLng": pt(5.2, 40)}, "end": {"latLng": pt(16, -40)}, "topCandidate": {"type": kind}}}]}


class TrainTests(TempDirTest):
    def rides(self, pts):
        write_recording("rec.csv", pts)
        points = rt.travel_points(*rt.read_track_file("rec.csv")[:3])
        return points, tr.find_rides(points)

    def trains(self, pts):
        ways = RAILS + [{"id": -n, "tags": t, "nodes": [n]} for n, t in STOPS] + WAYS
        rails = tr.Rails(ways, NODES, "EPSG:32618")
        net = rt.RoadNetwork(ways, NODES, "other", "EPSG:32618")
        roads = lambda r: rt.match_trip(net, rt.Trip("other", r.points))               # noqa: E731
        return [t for r in self.rides(pts)[1] for t in tr.find_trains(r, rails, roads)]

    def tracks(self, train):
        """Which of the two tracks it's on: 1, the western, or 2."""
        west = LineString([rt.Transformer.from_crs("EPSG:4326", "EPSG:32618", always_xy=True).transform(*metro(r)[::-1])
                           for r in (5, 17)])
        return {1 if west.distance(line.interpolate(0.5, normalized=True)) < 2 else 2 for line, _ in train.result.lines}

    # -- stretches that weren't on foot

    def test_a_ride_is_what_lies_between_two_walks(self):
        rides = self.rides(subway_day())[1]
        self.assertEqual(len(rides), 1)
        r = rides[0]
        self.assertTrue(r.first and r.last and r.dense and not r.known)
        self.assertEqual((r.points[0].t - T_DAY).total_seconds(), 168, "the last fix before the tunnel")
        self.assertEqual((r.points[-1].t - T_DAY).total_seconds(), 658, "the last one on it")

    def test_walking_running_and_waiting_are_not_rides(self):
        walk = [(12 * i, *ll(0, 0.09 * i), 8.0, "walking") for i in range(50)]
        self.assertEqual(self.rides(walk)[1], [])
        jog = [(5 * i, *ll(0, 0.09 * i), 8.0, "running") for i in range(50)]
        self.assertEqual(self.rides(jog)[1], [], "3.6 m/s, and the phone says running")
        self.assertEqual(len(self.rides([(*p[:4], "walking") for p in jog])[1]), 1, "too fast for walking")
        jumpy = [(15 * i, *ll(0, 0.25 * (i % 2)), 40.0, "walking") for i in range(40)]
        self.assertEqual(self.rides(jumpy)[1], [], "a fix that jumps about indoors")

    def test_too_fast_for_walking(self):
        # The phone says "walking" all through a drive.
        pts = [(12 * i, *ll(0, 0.09 * i), 8.0, "walking") for i in range(20)]
        t, c = pts[-1][0], 0.09 * 19
        pts += [(t + 10 * i, *ll(0, c + 0.55 * i), 8.0, "walking") for i in range(1, 6)]
        t, c = pts[-1][0], c + 0.55 * 5
        pts += [(t + 12 * i, *ll(0.09 * i, c), 8.0, "walking") for i in range(1, 12)]
        points = self.rides(pts)[0]
        trips = rt.split_trips(tr.not_on_foot(points))
        self.assertEqual([t.category for t in trips], ["walk", "drive", "walk"])
        self.assertAlmostEqual(rt.trip_length_km(trips[1]) * 1000, 550, delta=60)
        self.assertEqual(trips[0].points[-1].t, trips[1].points[0].t, "nothing lost between them")
        # and a day where the phone was right is left alone
        points = self.rides(drive_along([(0, 0), (0, 5)], 60))[0]
        self.assertIs(tr.not_on_foot(points), points)

    def labeled(self, modes, blocks=0.5, every=5):
        """A straight way east, one letter a point: driving, biking, walking or still. A block is
        some 200 m, so half of one every 5 seconds is about 45 mph."""
        name = {"d": "automotive", "b": "cycling", "w": "walking", "s": "stationary"}
        pts = [(every * i, *ll(0, blocks * i), 8.0, name[m]) for i, m in enumerate(modes)]
        points = self.rides(pts)[0]
        return points, rt.split_trips(tr.not_on_foot(points))

    def test_one_wrong_guess_doesnt_cut_a_drive(self):
        for modes in ("ddddddwdddddd", "ddddddwwdddddd", "ddwdddwwdddwd", "dddddbbbbbbdddd", "wwdddddddddb", "ddddssdddd",
                      "bbbbbbbbbb", "wwwwbbbddd", "ddwbbwbdd"):
            points, trips = self.labeled(modes)
            self.assertEqual([t.category for t in trips], ["drive"], modes)
            self.assertEqual((trips[0].points[0].t, trips[0].points[-1].t), (points[0].t, points[-1].t), modes)

    def test_a_moments_guess_at_low_speed(self):
        points, trips = self.labeled("dddddwwdddd", blocks=0.05)                    # 4 mph, in traffic
        self.assertEqual([(t.category, t.points[-1].t) for t in trips], [("drive", points[-1].t)])
        self.assertEqual([t.category for t in self.labeled("wwwwwwwddwwwwwww", blocks=0.03)[1]], ["walk"])
        # for longer than that, it's what the phone says
        self.assertEqual([t.category for t in self.labeled("d" * 9 + "w" * 20 + "d" * 9, blocks=0.03)[1]], ["drive", "walk", "drive"])

    def test_a_bike_ride_stays_one(self):
        points, trips = self.labeled("b" * 40, blocks=0.2)                         # 18 mph
        self.assertEqual([t.category for t in trips], ["bike"])
        points, trips = self.labeled("w" * 9 + "b" * 30 + "w" * 9, blocks=0.035)
        self.assertEqual([t.category for t in trips], ["walk", "bike", "walk"])
        self.assertIs(tr.not_on_foot(points), points)

    def test_nothing_is_lost_where_the_label_changes(self):
        points, trips = self.labeled("w" * 9 + "d" * 20 + "b" * 20 + "w" * 9, blocks=0.045)
        self.assertEqual([t.category for t in trips], ["walk", "drive", "bike", "walk"])
        for a, b in zip(trips, trips[1:]):
            self.assertEqual(a.points[-1].t, b.points[0].t)
        self.assertEqual((trips[1].points[0].t, trips[2].points[-1].t), (points[8].t, points[49].t), "the car and the bike get the way between")

    # -- train or not

    def test_a_subway_ride(self):
        for back in (False, True):
            train, = self.trains(subway_day(back=back))
            ends = ("Quebec Street", "North End")
            self.assertEqual((train.start, train.end), ends[::-1] if back else ends)
            self.assertEqual(train.name, "Test Metro - Red Line")
            self.assertEqual(self.tracks(train), {1} if back else {2}, "the track for its direction")
            self.assertAlmostEqual(sum(line.length for line, _ in train.result.lines), 10.8 * 200, delta=30)

    def test_a_car_beside_the_tracks_is_not_a_train(self):
        self.assertEqual(self.trains(car_beside()), [])
        self.assertEqual(self.trains(car_beside(gap=True)), [], "even without a signal for a minute")

    def test_a_bus_over_the_tunnel_is_not_a_train(self):
        bus = [p for p in car_beside() if p[1] < metro(10.1)[0]]
        t = bus[-1][0] + 30
        bus += [(t + 14 * i, *metro(10.0, 30 + 18 * i), 9.0, "walking") for i in range(14)]
        self.assertEqual(self.trains(bus), [], "good fixes between stations: not underground")

    def test_far_from_a_station_is_not_a_train(self):
        self.assertEqual(self.trains([(p[0], p[1] + 3 * DLAT, *p[2:]) for p in subway_day()]), [])

    def test_dropped_off_at_the_station(self):
        # A car to the entrance, a few steps, and the train.
        car = [(10 * i, *metro(5.2, -12 - 100 * (15 - i)), 7.0, "automotive") for i in range(16)]
        pts = car + [(p[0] + 60, *p[1:]) for p in subway_day() if p[0] >= 140]
        self.assertEqual(len(self.rides(pts)[1]), 1, "one stretch, as you hardly walked")
        train, = self.trains(pts)
        self.assertEqual((train.start, train.end), ("Quebec Street", "North End"))

    def test_keep_right_where_the_map_says_nothing(self):
        bare = [dict(w, tags={k: v for k, v in w["tags"].items() if "direction" not in k}) for w in RAILS]
        sides = lambda ways: {w["tags"].get("railway:preferred_direction") for w in tr.keep_right(ways, NODES, "EPSG:32618")}  # noqa: E731
        self.assertEqual(sides(bare), {"forward?"}, "each is drawn the way trains use it")
        self.assertEqual(sides([dict(w, nodes=w["nodes"][::-1]) for w in bare]), {"backward?"})
        self.assertEqual(sides(bare[:1]), {None}, "a single track goes both ways")

    # -- whole runs

    def run_day(self, pts, *extra):
        write_recording("day.csv", pts)
        code, out, _ = run_main(["--track", "day.csv", "--no-outlines", "--source", "osm", *extra])
        self.assertEqual(code, 0, out)
        return out

    def test_a_day_with_a_subway_ride(self):
        out = self.run_day(subway_day())
        self.assertIn("Quebec Street to North End (Test Metro - Red Line), 2.2 km of track.", out)
        self.assertRegex(out, r"3 trip\(s\): train 2\.\d km, walk 0\.5 km")
        poly = read_kml("track_day_osm.kml")
        self.assertTrue(poly.contains(at(8, 5, 4)), "in the tunnel, on the northbound track")
        self.assertFalse(poly.contains(at(8, 5, -1)), "not the other one")
        self.assertFalse(poly.contains(at(8, 5, 24)), "and not the road beside it")

    def test_trains_can_be_left_out(self):
        out = self.run_day(subway_day(), "--travel-modes", "drive,walk,bike,other")
        self.assertIn("Trains aren't among the trips to include", out)
        self.assertRegex(out, r"2 trip\(s\): walk 0\.5 km")
        self.assertFalse(read_kml("track_day_osm.kml").contains(at(8, 5, 4)))

    def test_a_drive_costs_no_extra_download(self):
        out = self.run_day(drive_along([(0, 0), (0, 3), (4, 3)], 60))
        self.assertEqual(len(QUERIES), 1)
        self.assertIn('way["railway"~', QUERIES[0])
        self.assertNotIn("Train:", out)

    def test_timeline_says_it_was_a_train(self):
        with open("t.json", "w", encoding="utf-8") as fh:
            json.dump(subway_timeline(), fh)
        code, out, _ = run_main(["--track", "t.json", "--no-outlines", "--source", "osm"])
        self.assertEqual(code, 0, out)
        self.assertIn("Quebec Street to North End (Test Metro - Red Line)", out)
        self.assertIn("1 trip(s): train", out)
        with open("t.json", "w", encoding="utf-8") as fh:
            json.dump(subway_timeline("FLYING"), fh)
        code, out, _ = run_main(["--track", "t.json", "--no-outlines", "--source", "osm"])
        self.assertEqual(code, 1, "a flight still isn't mapped")


def cut_flight(air=True, at=70):
    """UAL512's day cut in two `at` minutes into the flight, as recordings are at midnight."""
    f = next(f for f in FA_FLIGHTS if f["ident"] == "UAL512")
    cut = (rf._t(f["actual_off"]) - T_DAY).total_seconds() + 60 * at
    pts = flight_day(air=air, taxiing=True)
    return [p for p in pts if p[0] < cut], [p for p in pts if p[0] >= cut]


AIR_KMZ_FLIGHT = """		<Placemark>
			<name>IAH-DCA UAL2311 20250604</name>
			<styleUrl>#default000</styleUrl>
			<gx:Track>
				<tessellate>1</tessellate>
				<altitudeMode>absolute</altitudeMode>
				<gx:coord>-95.30365 29.97778 183</gx:coord>
				<gx:coord>-95.2925 29.98439 366</gx:coord>
			</gx:Track>
		</Placemark>"""


class FlightTests(TempDirTest):
    def setUp(self):
        super().setUp()
        self.real = rf._http_get, rf._now, rf._sleep
        self.fa = install_flightaware()

    def tearDown(self):
        rf._http_get, rf._now, rf._sleep = self.real
        os.environ.pop("FLIGHTAWARE_API_KEY", None)
        super().tearDown()

    def points(self, pts):
        write_recording("rec.csv", pts)
        return rt.read_track_file("rec.csv")[0]

    # -- the KML

    def test_laid_out_like_air_kmz(self):
        text = rf.flight_kml("IAH-DCA UAL2311 20250604", [
            {"latitude": 29.97778, "longitude": -95.30365, "altitude": 6, "timestamp": "2025-06-04T15:00:00Z"},
            {"latitude": 29.98439, "longitude": -95.2925, "altitude": 12, "timestamp": "2025-06-04T15:00:16Z"}])
        self.assertIn(AIR_KMZ_FLIGHT.replace("#default000", "#default00"), text)
        self.assertNotIn("when", text)
        self.assertNotIn("Time", text)
        root = ET.fromstring(text)
        k, g = "{http://www.opengis.net/kml/2.2}", "{http://www.google.com/kml/ext/2.2}"
        folder = root.find(f"{k}Document/{k}Folder")
        self.assertEqual((folder.find(f"{k}name").text, folder.find(f"{k}description").text), ("air", "get from flightaware"))
        self.assertEqual(len(folder.findall(f"{k}Placemark/{g}Track/{g}coord")), 2)
        self.assertEqual([e.text for e in root.iter(f"{k}color")], ["00ffffff", "00ffffff", "99ffffff"] * 2)

    # -- finding flights

    def test_a_flight_recorded_by_the_window(self):
        hops = rf.find_hops(self.points(flight_day()))
        self.assertEqual([(h.origins[0], h.dests[0]) for h in hops], [(("DCA", "KDCA"), ("ORD", "KORD"))])
        self.assertGreater(len(hops[0].air), 200)
        self.assertLess(hops[0].start.t, utc(30, 15, 1))
        self.assertGreater(hops[0].end.t, utc(30, 16, 49))

    def test_a_flight_with_the_phone_off(self):
        hops = rf.find_hops(self.points(flight_day(air=False)))
        self.assertEqual([(h.origins[0][0], h.dests[0][0], len(h.air)) for h in hops], [("DCA", "ORD", 0)])

    def test_a_long_wait_at_the_gate(self):
        """The phone rests at the gate, so the first point in the air comes long after the last one
        on the ground; the same after landing."""
        f = next(f for f in FA_FLIGHTS if f["ident"] == "UAL512")
        off, on = ((rf._t(f[k]) - T_DAY).total_seconds() for k in ("actual_off", "actual_on"))
        for wait in (600, 2700, 7200, 14400):
            for a, b in ((3, 7), (6, 9), (10, 13), (15, 15.2), (95, 99), (99, 103), (50, 50.2)):   # minutes with a signal
                pts = [p for p in flight_day(wait=wait, late=wait, drive=False)
                       if not off <= p[0] <= on or a * 60 <= p[0] - off <= b * 60]
                hops = rf.find_hops(self.points(pts))
                self.assertEqual([(h.origins[0][0], h.dests[0][0]) for h in hops], [("DCA", "ORD")], (wait, a))
                self.assertLess(hops[0].start.t, utc(30, 15, 1), (wait, a))
                self.assertGreater(hops[0].end.t, utc(30, 16, 49), (wait, a))
                self.assertTrue(all(off <= (p.t - T_DAY).total_seconds() <= on for p in hops[0].air), (wait, a))
        # Past one airport on the way to another, and the phone off from there: not the first one.
        dca, iad = FA_AIRPORTS["DCA"], (0, 38.9531, -77.4565)
        road = [(off - 9000 + 20 * i, dca[1] + (iad[1] - dca[1]) * i / 90, dca[2] + (iad[2] - dca[2]) * i / 90 * 0.7) for i in range(91)]
        pts = road + [p for p in flight_day(drive=False, wait=99999, late=900) if p[0] > on]
        self.assertEqual(rf.find_hops(self.points(pts)), [])

    def test_a_short_layover(self):
        """A few minutes of walking between two flights, and hardly a point in the air."""
        ord_ = FA_AIRPORTS["ORD"]
        day = [p for p in flight_day(drive=False, air=False)]
        land = day[-1][0]
        sfo = FA_AIRPORTS["SFO"]
        pts = day + [(land + 4 * 3600 + 3000 + 20 * i, sfo[1] - 0.0002 * i, sfo[2], 10.0, "walking") for i in range(12)]
        hops = rf.find_hops(self.points(pts))
        self.assertEqual([(h.origins[0][0], h.dests[0][0]) for h in hops], [("DCA", "ORD"), ("ORD", "SFO")])
        self.assertLess(abs(hops[1].start.lat - ord_[1]), 0.01)

    def test_repeated_fixes_in_the_air(self):
        # In a metal tube the phone sometimes reports the same place for minutes, then catches up.
        pts, held = [], None
        for p in flight_day():
            if utc(30, 15, 40) <= T_DAY + timedelta(seconds=p[0]) < utc(30, 15, 46):
                held = held or p
                p = (p[0],) + held[1:]
            pts.append(p)
        self.assertEqual(len(rf.find_hops(self.points(pts))), 1)

    def test_not_flights(self):
        a, b = FA_AIRPORTS["DCA"], FA_AIRPORTS["ORD"]
        drive = [(60 * i, a[1] + (b[1] - a[1]) * i / 600, a[2] + (b[2] - a[2]) * i / 600) for i in range(601)]
        self.assertEqual(rf.find_hops(self.points(drive)), [], "a 10-hour drive between two airports")
        spike = drive_along([(0, 0), (0, 5)], 60, secs_per_point=10)
        spike[3] = (spike[3][0], *b[1:3])
        self.assertEqual(rf.find_hops(self.points(spike)), [], "one wild fix")
        self.assertEqual(rf.find_hops(self.points([(0, *ll(0, 0)), (10800, 39.9526, -75.1652)])), [],
                         "a drive to Philadelphia with the phone off")

    def cut_flight(self, **how):
        for name, pts in zip(("one.csv", "two.csv"), cut_flight(**how)):
            write_recording(name, pts)

    def test_a_flight_cut_in_two(self):
        ends = lambda name, before=(): [([o[0] for o in h.origins], [d[0] for d in h.dests])        # noqa: E731
                                        for h in rf.find_hops(rt.read_track_file(name)[0], before)]
        for at in (15, 70, 95):
            self.cut_flight(at=at)
            self.assertEqual(ends("one.csv"), [(["DCA"], [])], at)
            self.assertEqual(ends("two.csv"), [([], ["ORD"])], at)
            self.assertEqual(ends("two.csv", rt.read_track_file("one.csv")[0]), [(["DCA"], ["ORD"])], at)
        self.cut_flight(air=False)
        self.assertEqual(ends("one.csv") + ends("two.csv"), [], "nothing says there was a flight")
        self.assertEqual(ends("two.csv", rt.read_track_file("one.csv")[0]), [(["DCA"], ["ORD"])])

    def test_before(self):
        self.cut_flight()
        code, out, _ = run_main(["--track", "two.csv", "--before", "one.csv", "--flights", "--no-outlines", "--travel-modes", "drive"])
        self.assertIn("Before these: one.csv", out)
        self.assertIn("Saved: DCA-ORD UAL512 20261030.kml", out)
        self.assertEqual(code, 0, "the drive in one.csv isn't mapped, so only the flight is saved\n" + out)
        self.assertIn("No trips on the ground to map; 1 flight(s) saved.", out)
        self.fa.asked.clear()
        out = run_main(["--track", "two.csv", "--flights", "--no-outlines", "--travel-modes", "drive"])[1]
        self.assertIn("Flight: to ORD, landed by", out)
        self.assertIn("add the recording from before with --before", out)
        code, out, path = run_main(["--track", "one.csv", "--flights", "--no-outlines"])
        self.assertIn("Flight: from DCA at", out)
        self.assertIn("It's saved with the ones it landed in.", out)
        self.assertEqual(self.fa.asked, [], "half a flight isn't looked up")
        # and what's in the air, or taxiing, doesn't become a drive
        write_recording("drive.csv", [p for p in flight_day() if p[0] < 3600])
        same = run_main(["--track", "drive.csv", "--no-outlines"])[2]
        self.assertLess(read_kml(path).symmetric_difference(read_kml(same)).area / read_kml(same).area, 1e-6)
        self.assertEqual(run_main(["--road", "x", "--state", "DC", "--before", "one.csv"])[0], 2)
        self.assertEqual(rk._batch_row_args({"before": "a.csv; b.csv"}), ["--before", "a.csv", "b.csv"])

    def test_before_reads_only_a_day_back(self):
        now = T_DAY + timedelta(days=2)
        write_recording("old.csv", [(0, *ll(0, 0)), (3600 * 30, *ll(0, 1)), (3600 * 47, *ll(0, 2)), (3600 * 49, *ll(0, 3))])
        points = [rt.TrackPoint(now, *ll(0, 0), None, None, "x")]
        got = rt.points_before(["old.csv"], points, log=lambda s: None)
        self.assertEqual([(p.t - T_DAY).total_seconds() / 3600 for p in got], [30, 47])
        self.assertEqual(len(rt.points_before(["old.csv"], points, got, log=lambda s: None)), 2, "none twice")

    def test_two_flights_with_a_connection(self):
        one = flight_day()
        out = FA_AIRPORTS["ORD"]
        sfo = FA_AIRPORTS["SFO"]
        t = one[-1][0] + 3600
        two = [(t + 60 * i, out[1] + (sfo[1] - out[1]) * i / 240, out[2] + (sfo[2] - out[2]) * i / 240) for i in range(241)]
        hops = rf.find_hops(self.points(one + two + [(t + 60 * 260, sfo[1], sfo[2])]))
        self.assertEqual([(h.origins[0][0], h.dests[0][0]) for h in hops], [("DCA", "ORD"), ("ORD", "SFO")])

    # -- which flight it was

    def which(self, pts):
        hop, = rf.find_hops(self.points(pts))
        found = rf.identify(hop, "k", log=lambda s: None)
        self.why = found.connection
        return rf.flight_name(found.flight) if found.flight else None, [c.ident for c in found.choices]

    def test_still_seen_at_the_gate(self):
        """A three-hour wait, and the phone off in the air: what was still seen at the gate rules out
        the flight before."""
        day = flight_day("AAL731", air=False, wait=3 * 3600)
        self.assertEqual(self.which(day), (None, ["UAL512", "AAL731"]))

        def seen(*spots):
            write_seen("rec.log.json", spots)
            hop, = rf.still_there(rf.find_hops(self.points(day)), rf.seen_at_rest(["rec.csv"]))
            found = rf.identify(hop, "k", log=lambda s: None)
            return hop.still, rf.flight_name(found.flight) if found.flight else None, [c.ident for c in found.choices]
        gate = (utc(30, 16, 5), "DCA", 0.003)
        self.assertEqual(seen((utc(30, 14, 0), "DCA", 0.0), gate), (gate[0], "DCA-ORD AAL731 20261030", []))
        # somewhere else, before the last point or after the landing: says nothing
        both = (None, None, ["UAL512", "AAL731"])
        self.assertEqual(seen((utc(30, 16, 5), "DCA", 0.1), (utc(30, 13, 0), "DCA", 0.0)), both)
        self.assertEqual(seen((utc(30, 16, 5), "ORD", 0.0), (utc(30, 18, 50), "DCA", 0.0)), both)
        # after every flight that fits took off: something's off, so nothing is saved by itself
        late = utc(30, 17, 30)
        self.assertEqual(seen(gate, (late, "DCA", 0.0)), (late, None, ["UAL512", "AAL731"]))
        day = flight_day(air=False)
        self.assertEqual(self.which(day), ("DCA-ORD UAL512 20261030", []))
        self.assertEqual(seen(gate), (gate[0], None, ["UAL512"]))

    def test_still_seen_at_the_gate_in_a_run(self):
        """The log is found beside each recording a run reads."""
        day = flight_day("AAL731", air=False, wait=3 * 3600, drive=False)
        os.mkdir("recs")
        seen = [(utc(30, 14, 0), "DCA", 0.0), (utc(30, 16, 5), "DCA", 0.003)]
        for stem, argv in (("one", ["--track", "one.csv"]), ("recs/2026-10-30_09-00-00", ["--track", "none.csv", "--recordings", "recs"]),
                           ("first", ["--track", "second.csv", "--before", "first.csv"])):
            write_recording(f"{stem}.csv", day[:8] if stem == "first" else day)
            write_recording("second.csv", day[8:])
            write_recording("none.csv", [(7200, *FA_AIRPORTS["DCA"][1:3])])
            for name in (x for x in os.listdir(".") if x.startswith("DCA-ORD")):
                os.remove(name)
            out = run_main([*argv, "--flights", "--line-only", "--output", "l.kml"])[1]
            self.assertIn("so it may have been a connection", out, stem)
            write_seen(f"{stem}.log.json", seen)
            out = run_main([*argv, "--flights", "--line-only", "--output", "l.kml"])[1]
            self.assertRegex(out, r"\n  You were still at DCA at \d\d:05, by a rough position\.\n", stem)   # in this computer's zone
            self.assertTrue(os.path.exists("DCA-ORD AAL731 20261030.kml"), stem)

    def test_seen_at_the_gate_in_what_the_app_makes(self):
        with open("a.json", "w", encoding="utf-8") as fh:
            json.dump({"locations": [], "waytraceSeen": [{"time": 1793376300, "latitude": 38.85, "longitude": -77.04}]}, fh)
        write_recording("b.csv", [(0, 1, 1)])
        with open("c.log.json", "w", encoding="utf-8") as fh:
            fh.write('{"rests": [{"seen": [{"time": "x"}]}], "lost": null}')
        for name in ("d.json", "e.log.json"):
            with open(name, "w", encoding="utf-8") as fh:
                fh.write("[1, 2")
        self.assertEqual(rf.seen_at_rest(["a.json", "b.csv", "c.csv", "d.json", "e.csv", "f.csv", "g.kml"]),
                         [(datetime.fromtimestamp(1793376300, timezone.utc), 38.85, -77.04)])

    def test_still_at_the_gate_and_the_flight_has_not_landed_yet(self):
        day = flight_day("AAL731", air=False, wait=3 * 3600)
        flights = [dict(f, actual_on=None) if f["ident"] == "AAL731" else f for f in FA_FLIGHTS]
        hop, = rf.find_hops(self.points(day))
        with mock.patch.dict(globals(), FA_FLIGHTS=flights):
            self.assertEqual(rf.identify(hop, "k", log=lambda s: None).choices[0].ident, "UAL512")
            with self.assertRaisesRegex(rf.FlightError, "doesn't have its landing yet"):
                rf.identify(hop._replace(still=utc(30, 16, 5)), "k", log=lambda s: None)

    def test_taxiing_is_left_out_of_the_roads(self):
        day = flight_day(taxiing=True)
        points = self.points(day)
        hops = rf.find_hops(points)
        self.assertEqual([(h.origins[0][0], h.dests[0][0]) for h in hops], [("DCA", "ORD")])
        log = []
        left = rf.without_air(points, hops, log.append)
        walked = [p for p in left if p.mode == "WALKING"]
        self.assertEqual(len(walked), 8 + 1 + 12, "waiting, the first point on the plane and walking around ORD")
        drives = [p for p in left if rt.mode_category(p.mode) in ("drive", "bike")]
        self.assertEqual(len(drives), len(flight_day(air=False)) - 8 - 12 + 1, "the drive to the airport, and the gate at ORD")
        self.assertEqual(log, [f"  Left out of the roads: {len(points) - len(left)} point(s) from the flight, in the air and taxiing."])

    def test_taxiing_never_takes_a_drive_with_it(self):
        t = lambda s: T_DAY + timedelta(seconds=s)                          # noqa: E731
        pt = lambda s, north, mode: rt.TrackPoint(t(s), 40.0 + north / 111320, -80.0, 8.0, mode, "x")      # noqa: E731
        plane = [pt(10 * i, 60 * i, "IN_VEHICLE") for i in range(10)]
        # off the plane, a walk through the terminal, and a drive home
        walk = [pt(300 + 20 * i, 540 + 25 * i, "WALKING") for i in range(10)]
        car = [pt(700 + 10 * i, 800 + 150 * i, "IN_VEHICLE") for i in range(80)]
        self.assertEqual(rf._taxi(plane + walk + car), plane[-1])
        # straight from the plane into a car: can't tell them apart, so nothing goes
        self.assertEqual(rf._taxi(plane + car), plane[0])
        # the recording was stopped at the gate, or began there
        self.assertEqual(rf._taxi(plane), plane[-1])
        self.assertEqual(rf._taxi(plane[:1]), plane[0])

    def test_two_flights_a_minute_apart(self):
        for ident in ("UAL2400", "AAL2401"):
            self.assertEqual(self.which(flight_day(ident, wait=600)), (f"DCA-ORD {ident} 20261030", []))
        self.assertEqual(self.which(flight_day("AAL2401", air=False, wait=600)), (None, ["UAL2400", "AAL2401"]))

    def test_the_right_flight_by_its_times(self):
        self.assertEqual(self.which(flight_day("UAL512")), ("DCA-ORD UAL512 20261030", []))
        self.assertEqual(self.which(flight_day("AAL731")), ("DCA-ORD AAL731 20261030", []))
        self.assertEqual(self.which(flight_day("AAL731", air=False)), ("DCA-ORD AAL731 20261030", []))

    def test_early_at_the_airport_but_points_in_the_air(self):
        # At DCA from before UAL512 left: the points in the air pick AAL731.
        pts = [p for p in flight_day("AAL731", wait=6000) ]
        self.assertEqual(self.which(pts), ("DCA-ORD AAL731 20261030", []))

    def test_no_points_in_the_air_and_several_fit(self):
        self.assertEqual(self.which(flight_day("AAL731", air=False, wait=6000)), (None, ["UAL512", "AAL731"]))

    def test_too_much_spare_time_is_a_guess(self):
        self.assertEqual(self.which(flight_day("UAL512", air=False, wait=4 * 3600, drive=False)), (None, ["UAL512"]))
        self.assertEqual(self.why, "it took 4 h 16 min longer than a nonstop flight")
        self.assertEqual(self.which(flight_day("UAL512", wait=4 * 3600, drive=False)), ("DCA-ORD UAL512 20261030", []),
                         "points in the air settle it")
        only = [p for p in flight_day("UAL512", wait=4 * 3600, drive=False)
                if not 600 < p[0] - (utc(30, 15, 0) - T_DAY).total_seconds() < 6600]
        self.assertEqual(self.which(only), ("DCA-ORD UAL512 20261030", []), "even a few, as they follow it closely")

    def test_a_connection_with_no_fix_between(self):
        # UAL7, nonstop, left at the same minute and landed before them: never taken for it.
        self.assertEqual(self.which(connection_day()), (None, ["UAL7"]))
        self.assertEqual(self.why, "it took 2 h 6 min longer than a nonstop flight")
        self.assertEqual(self.which(connection_day(4)), (None, ["UAL7"]), "just after take-off it could be either")
        self.assertEqual(self.which(connection_day(90)), (None, []))
        self.assertEqual(self.why, "no nonstop flight between those airports fits these points")
        # points on both flights, far more on the one that UAL7 left with
        hop, = rf.find_hops(self.points(connection_day(4)))
        late = [rt.TrackPoint(utc(30, 21, 50 + i), 37.9, -121.4 - 0.1 * i, 20.0, None, "x") for i in range(3)]
        f = next(f for f in FA_FLIGHTS if f["ident"] == "UAL7")
        track = self.fa.track(f["fa_flight_id"])["positions"]
        off, whole = rf.distance_off(hop._replace(air=hop.air + late), f, track)
        self.assertLess(off, rf.FIT_M)
        self.assertFalse(whole, "it had landed by the last ones")

    # -- whole runs

    def test_flights_run(self):
        write_recording("rec.csv", flight_day())
        code, out, path = run_main(["--track", "rec.csv", "--flights", "--no-outlines"])
        self.assertEqual(code, 0, out)
        self.assertIn("Flight: DCA to ORD, between", out)
        self.assertIn("It was DCA-ORD UAL512 20261030, 11:00 to 11:50.", out)
        self.assertIn("Saved: DCA-ORD UAL512 20261030.kml", out)
        self.assertNotIn("test-key", out)
        text = open("DCA-ORD UAL512 20261030.kml", encoding="utf-8").read()
        self.assertEqual(text.count("<gx:coord>"), 111, "every position, less the taxiing one")
        g = read_kml(path)
        self.assertTrue(g.contains(at(2, 3)), "the drive is still mapped")
        self.assertEqual(self.fa.keys, {"test-key"})
        self.assertEqual(len(self.fa.asked), 2, "one lookup and one track")
        # Again: found, but not downloaded or saved twice.
        code, out, _ = run_main(["--track", "rec.csv", "--flights", "--no-outlines"])
        self.assertIn("already in the folder", out)
        self.assertEqual(len(self.fa.asked), 3)
        self.assertEqual([f for f in os.listdir(".") if f.startswith("DCA-")], ["DCA-ORD UAL512 20261030.kml"])

    def test_the_roads_are_the_same_without_flights(self):
        write_recording("rec.csv", flight_day())
        _, out, a = run_main(["--track", "rec.csv", "--no-outlines"])
        self.assertNotIn("Flight", out)
        self.assertEqual(self.fa.asked, [])
        write_recording("drive.csv", [p for p in flight_day() if p[0] < 3600])
        _, _, b = run_main(["--track", "drive.csv", "--no-outlines"])
        self.assertLess(read_kml(a).symmetric_difference(read_kml(b)).area / read_kml(b).area, 1e-6)

    def test_only_a_flight(self):
        write_recording("rec.csv", flight_day(drive=False, air=True))
        code, out, path = run_main(["--track", "rec.csv", "--flights", "--travel-modes", "drive"])
        self.assertEqual((code, path), (0, "DCA-ORD UAL512 20261030.kml"), out)
        self.assertIn("No trips on the ground to map; 1 flight(s) saved.", out)

    def test_landing_after_midnight(self):
        # AAL2177 left DFW at 17:00 EDT on the 30th and landed at SFO at 20:40; shifted here so
        # local midnight falls in the air, split into two recordings as the app does.
        f = next(f for f in FA_FLIGHTS if f["ident"] == "AAL2177")
        off = rf._t(f["actual_off"])
        midnight = off + timedelta(minutes=90)
        zone = timezone(timedelta(hours=24) - timedelta(hours=midnight.hour, minutes=midnight.minute))
        pts = [(-1200 + 60 * i, FA_AIRPORTS["DFW"][1], FA_AIRPORTS["DFW"][2]) for i in range(15)]
        pts += [(60 * i, *fly("DFW", "SFO", i / 220)[:2]) for i in range(221)]
        pts += [(60 * (230 + i), FA_AIRPORTS["SFO"][1], FA_AIRPORTS["SFO"][2]) for i in range(5)]
        os.makedirs("recs")
        real = rt.local_date
        rt.local_date = lambda t: t.astimezone(zone).date()
        try:
            day2 = rt.local_date(off + timedelta(hours=3))
            day1 = day2 - timedelta(days=1)
            write_recording(f"recs/{day1}_10-00-00.csv", [p for p in pts if p[0] < 5400], start=off)
            write_recording(f"recs/{day2}_00-00-00.csv", [p for p in pts if p[0] >= 5400], start=off)
            write_recording("both.csv", pts, start=off)
            for track in (["--track", f"recs/{day2}_00-00-00.csv", "--recordings", "recs"], ["--track", "both.csv"]):
                for day, found in ((day2, True), (day1, False)):
                    out = run_main(track + ["--date", str(day), "--flights", "--line-only"])[1]
                    self.assertEqual("Flight: DFW to SFO" in out, found, (track, day, out))
        finally:
            rt.local_date = real

    def test_no_nonstop_flight_at_all(self):
        # DFW to ORD isn't among FA_FLIGHTS. A quick hop isn't a connection; a slow one must be.
        a, b = FA_AIRPORTS["DFW"], FA_AIRPORTS["ORD"]
        for hours, words in ((3, "another airport nearby?"), (5, "so it was probably a connection")):
            write_recording("rec.csv", [(0, *a[1:3]), (60, *a[1:3]), (60 + 3600 * hours, *b[1:3]), (120 + 3600 * hours, *b[1:3])])
            out = run_main(["--track", "rec.csv", "--flights", "--line-only"])[1]
            self.assertIn("Flight: DFW to ORD", out)
            self.assertIn("FlightAware has no nonstop flight between those airports at that time", out)
            self.assertIn(words, out)

    def test_a_connection_run(self):
        for seen, words in ((0, "it took 2 h 6 min longer than a nonstop flight, so it may have been a connection"),
                            (90, "no nonstop flight between those airports fits these points, so it was probably a connection")):
            write_recording("rec.csv", connection_day(seen))
            code, out, _ = run_main(["--track", "rec.csv", "--flights", "--line-only"])
            self.assertEqual(code, 0, out)
            self.assertIn("Flight: DCA to SFO, between", out)
            self.assertIn(words, out)
            self.assertEqual("If it was a nonstop flight" in out, seen == 0)
            self.assertEqual([f for f in os.listdir(".") if f.startswith("DCA-")], [])

    def test_trouble_never_stops_the_roads(self):
        write_recording("rec.csv", flight_day())
        for fail, words in (([(401, {"title": "Invalid API key"})], "didn't accept the AeroAPI key"),
                            ([(429, {})] * 3, "limit on lookups"),
                            ([(500, {"detail": "oops"})], "HTTP 500: oops")):
            self.fa.fail = list(fail)
            code, out, path = run_main(["--track", "rec.csv", "--flights", "--no-outlines"])
            self.assertEqual(code, 0, out)
            self.assertIn("WARNING: couldn't look this flight up", out)
            self.assertIn(words, out)
        self.fa.fail = [(429, {})]
        self.assertIn("Saved: DCA-ORD", run_main(["--track", "rec.csv", "--flights", "--no-outlines"])[1], "one 429 is waited out")

    def test_no_key(self):
        os.environ.pop("FLIGHTAWARE_API_KEY")
        old, rf.HERE = rf.HERE, self.tmp
        try:
            write_recording("rec.csv", flight_day())
            code, out, _ = run_main(["--track", "rec.csv", "--flights", "--no-outlines"])
            self.assertEqual(code, 0, out)
            self.assertIn("Flight: DCA to ORD", out)
            self.assertIn("Flights need a FlightAware AeroAPI key", out)
            self.assertEqual(run_main(["--flight", "UA512", "--date", "2026-10-30"])[0], 1)
            with open("flightaware_key.txt", "w", encoding="utf-8") as fh:
                fh.write("from-file\n")
            self.assertEqual(run_main(["--flight", "UA512", "--date", "2026-10-30"])[0], 0)
            self.assertEqual(self.fa.keys, {"from-file"})
        finally:
            rf.HERE = old

    def test_one_flight_by_number(self):
        code, out, path = run_main(["--flight", "UA 512", "--date", "2026-10-30"])
        self.assertEqual((code, path), (0, "DCA-ORD UAL512 20261030.kml"), out)
        code, out, path = run_main(["--flight", "ua512", "--date", "2026-10-30"])
        self.assertEqual(path, "DCA-ORD UAL512 20261030_2.kml", "never replaced")
        # 21:00 UTC on the 30th to 00:40 UTC on the 31st: the day it left DFW.
        self.assertEqual(run_main(["--flight", "AA2177", "--date", "2026-10-30"])[2], "DFW-SFO AAL2177 20261030.kml")

    def test_a_number_with_two_legs(self):
        code, out, _ = run_main(["--flight", "WN528", "--date", "2026-10-29"])
        self.assertEqual(code, 1)
        self.assertIn("SWA528 flew 2 legs on 2026-10-29", out)
        self.assertIn("--flight SWA528 --date 2026-10-29 --from DCA --to ORD", out)
        code, out, path = run_main(["--flight", "WN528", "--date", "2026-10-29", "--from", "dca"])
        self.assertEqual((code, path), (0, "DCA-ORD SWA528 20261029.kml"), out)

    def test_one_flight_that_cant_be_saved(self):
        for argv, words in ((["UA99", "2026-10-31"], "hasn't landed yet"),
                            (["UA512", "2026-10-15"], "too long ago"),
                            (["UA512", "2026-11-05"], "hasn't happened yet"),
                            (["UA8", "2026-10-30"], "has no flight UAL8"),
                            (["UA512", "2026-10-29"], "it has DCA-ORD on 2026-10-30")):
            code, out, _ = run_main(["--flight", argv[0], "--date", argv[1]])
            self.assertEqual(code, 1, out)
            self.assertIn(words, out)
        self.assertEqual(run_main(["--flight", "UA512"])[0], 2)
        self.assertEqual(run_main(["--flight", "UA512", "--date", "2026-10"])[0], 2)
        self.assertEqual(run_main(["--road", "Main St", "--state", "DC", "--flights"])[0], 2)

    def test_batch(self):
        write_recording("rec.csv", flight_day("AAL731"))
        with open("b.csv", "w", encoding="utf-8") as fh:
            fh.write("track,flight,date,flights,outlines\n,UA512,2026-10-30,,\nrec.csv,,,yes,no\n")
        code, out, _ = run_main(["--batch", "b.csv"])
        self.assertEqual(code, 0, out)
        self.assertTrue({"DCA-ORD UAL512 20261030.kml", "DCA-ORD AAL731 20261030.kml"} <= set(os.listdir(".")))


class UIServerTests(unittest.TestCase):
    """road_to_kml_ui.py's HTTP API, with road_to_kml.py swapped for a runner
    that uses the same offline fakes as the tests above."""

    @classmethod
    def setUpClass(cls):
        import road_to_kml_ui as ui
        cls.ui = ui
        cls.tmp = tempfile.mkdtemp()
        runner = os.path.join(cls.tmp, "fake_runner.py")
        with open(runner, "w", encoding="utf-8") as fh:
            fh.write(FAKE_RUNNER.format(here=HERE))
        ui.SCRIPT = runner
        cls.out = os.path.join(cls.tmp, "out")
        cls.server = ui.make_server(0, cls.out)
        cls.port = cls.server.server_address[1]
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.ui._cleanup()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def call(self, path, body=None, headers=None, raw=None):
        url = f"http://127.0.0.1:{self.port}{path}"
        h = {"X-Road-KML": "1"} if (body is not None or raw is not None) else {}
        h.update(headers or {})
        data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
        if body is not None:
            h["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, headers=h, method="POST" if data is not None else "GET")
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()

    def j(self, path, body=None, **kw):
        code, data = self.call(path, body, **kw)
        return code, json.loads(data.decode() or "{}")

    def wait(self, job_id, timeout=60):
        end = time.time() + timeout
        while time.time() < end:
            _, d = self.j(f"/api/job?id={job_id}&since=0")
            if d["status"] != "running":
                return d
            time.sleep(0.2)
        self.fail("run didn't finish")

    def test_page_and_info(self):
        code, html = self.call("/")
        self.assertEqual(code, 200)
        self.assertIn(b"Road to KML", html)
        code, info = self.j("/api/info")
        self.assertEqual(code, 200)
        self.assertEqual(info["out_dir"], os.path.abspath(self.out))
        self.assertIn(["DC", "District of Columbia"], info["states"])

    def test_guards(self):
        code, _ = self.call("/api/run", raw=b"{}", headers={"X-Road-KML": "0"})
        self.assertEqual(code, 403)
        code, _ = self.call("/api/info", headers={"Host": "evil.example"})
        self.assertEqual(code, 403)
        code, _ = self.call("/api/file?name=../secret.kml")
        self.assertEqual(code, 404)

    def test_aliases_and_validation(self):
        code, d = self.j("/api/aliases", {"road": "Lee Hwy", "state": "VA", "county": "Arlington County"})
        self.assertEqual(code, 200)
        self.assertEqual(d["results"][0]["county_fips"], "51013")
        self.assertTrue(any("Langston Boulevard" in e["alts"] for e in d["results"][0]["elements"]))
        _, d = self.j("/api/validate", {"argv": ["--road", "x", "--source", "bing"]})
        self.assertIn("invalid mode", d["error"])
        code, d = self.j("/api/run", {"argv": ["--road", "x", "--source", "bing"]})
        self.assertEqual(code, 400)

    def test_run_upload_and_files(self):
        code, job = self.j("/api/run", {"argv": ["--road", "Cathedral Ave NW", "--state", "DC",
                                                 "--source", "osm", "--no-outlines"], "label": "t"})
        self.assertEqual(code, 200, job)
        done = self.wait(job["id"])
        self.assertEqual(done["status"], "done", "\n".join(done["lines"]))
        self.assertEqual([o["name"] for o in done["outputs"]], ["Cathedral_Ave_NW_DC_osm.kml"])
        code, kml = self.call("/api/file?name=Cathedral_Ave_NW_DC_osm.kml")
        self.assertEqual(code, 200)
        self.assertIn(b"<Polygon", kml)
        _, files = self.j("/api/files")
        self.assertIn("Cathedral_Ave_NW_DC_osm.kml", [f["name"] for f in files["files"]])

        gpx = (b'<?xml version="1.0"?><gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1"><trk><trkseg>'
               + b"".join(b'<trkpt lat="%f" lon="%f"><time>2026-10-30T13:%02d:00Z</time></trkpt>'
                          % (lat, lon, i) for i, (lat, lon) in enumerate(walk_points([(0, 0), (0, 3)], 100)))
               + b"</trkseg></trk></gpx>")
        code, up = self.j("/api/upload?name=drive.gpx", raw=gpx,
                          headers={"Content-Type": "application/octet-stream"})
        self.assertEqual(code, 200, up)
        self.assertTrue(os.path.exists(up["path"]))
        code, job = self.j("/api/run", {"argv": ["--track", up["path"], "--date", "2026-10-30", "--no-outlines", "--output", "b.kml"]})
        self.assertEqual(code, 200, job)
        done = self.wait(job["id"])
        self.assertEqual(done["status"], "done", "\n".join(done["lines"]))
        self.assertEqual([o["name"] for o in done["outputs"]], ["b.kml"])

    def test_needs_county(self):
        for states, counties, need in (("DC", "", False), ("MD", "", True), ("MD", "Montgomery County", False), ("MD, DC", "", True),
                                       ("MD, VA", "Montgomery County (MD)", True), ("MD, VA", "Montgomery County (MD), Fairfax County", False),
                                       ("", "", False), ("Mary", "", False), ("Maryland, DC", "Howard", False)):
            self.assertEqual(self.j("/api/needs-county", {"state": states, "county": counties}), (200, {"needed": need}), (states, counties))

    def test_settings(self):
        other = os.path.join(self.tmp, "elsewhere")
        code, info = self.j("/api/settings", {"out_dir": other, "overpass_url": ""})
        self.assertEqual((code, info["out_dir"]), (200, os.path.abspath(other)))
        code, d = self.j("/api/settings", {"overpass_url": "ftp://nope"})
        self.assertEqual(code, 400)
        self.j("/api/settings", {"out_dir": self.out})

    def test_flights_and_the_key(self):
        old, rf.HERE = rf.HERE, self.tmp
        env = os.environ.pop("FLIGHTAWARE_API_KEY", None)
        try:
            self.assertEqual(self.j("/api/info")[1]["flight_key"], "")
            code, i = self.j("/api/settings", {"flightaware_key": " abc123 "})
            self.assertEqual((code, i["flight_key"]), (200, "file"))
            self.assertNotIn("abc123", json.dumps(i), "the key never goes back to the page")
            self.assertEqual(rf.api_key(), "abc123")
            self.assertEqual(self.j("/api/settings", {"flightaware_key": "two words"})[0], 400)
            self.assertEqual(self.j("/api/settings", {"overpass_url": ""})[1]["flight_key"], "file", "left alone")
            self.assertEqual(self.j("/api/settings", {"flightaware_key": ""})[1]["flight_key"], "")
        finally:
            rf.HERE = old
            if env is not None:
                os.environ["FLIGHTAWARE_API_KEY"] = env
        code, job = self.j("/api/run", {"argv": ["--flight", "UA 512", "--date", "2026-10-30"], "label": "Flight UA 512"})
        self.assertEqual(code, 200, job)
        done = self.wait(job["id"])
        self.assertEqual(done["status"], "done", done)
        self.assertEqual([o["name"] for o in done["outputs"]], ["DCA-ORD UAL512 20261030.kml"])
        self.assertIn(b"<gx:coord>", self.call("/api/file?name=" + urllib.parse.quote(done["outputs"][0]["name"]))[1])


if __name__ == "__main__":
    unittest.main(verbosity=2)
