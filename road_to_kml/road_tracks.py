#!/usr/bin/env python3
"""
road_tracks.py
--------------
Companion module for road_to_kml.py: turn GPS history into the roads you
actually traveled (road_to_kml.py --track ...).

Reads:
  * Google Maps Timeline exports
      - phone export (Timeline.json / location-history.json) with
        semanticSegments / rawSignals and "38.9123°, -77.0456°" points
      - iPhone array export with "geo:38.9123,-77.0456" points
      - older Google Takeout files: Records.json and
        Semantic Location History/YYYY/YYYY_MONTH.json
  * GPX tracks and routes, KML tracks/lines, GeoJSON lines

Then it keeps the dates and travel modes you ask for, splits the history into
trips (at stops, mode changes and long gaps), and map-matches each trip onto
the OpenStreetMap road network. The matcher is a hidden Markov model that
routes along the network between consecutive points, so sparse Timeline
points a few hundred meters to a few kilometers apart still follow the real
roads, ramps and turns rather than cutting corners.

Nothing is written to disk; downloaded road data lives only for the run.
"""

import bisect
import heapq
import json
import math
import os
import re
import xml.etree.ElementTree as ET
from collections import defaultdict, namedtuple
from datetime import date, datetime, timedelta, timezone

from pyproj import Transformer
from shapely.geometry import LineString, Point
from shapely.strtree import STRtree

TrackPoint = namedtuple("TrackPoint", "t lat lon acc mode seg act", defaults=(None,))
Trip = namedtuple("Trip", "category points")
Candidate = namedtuple("Candidate", "eid s d x y")
MatchResult = namedtuple("MatchResult", "lines nodes way_ids used breaks skipped")


# ===========================================================================
# Travel modes
# ===========================================================================
# Timeline / Takeout activity names -> the network a trip is matched on.
# Anything in SKIP_MODES (flights, ferries...) is dropped.
DRIVE_MODES = {"IN_PASSENGER_VEHICLE", "IN_VEHICLE", "IN_ROAD_VEHICLE", "IN_CAR", "DRIVING",
               "DRIVE", "IN_BUS", "IN_TAXI", "MOTORCYCLING", "IN_FOUR_WHEELER_VEHICLE",
               "IN_TWO_WHEELER_VEHICLE"}
WALK_MODES = {"WALKING", "WALK", "ON_FOOT", "RUNNING", "HIKING"}
BIKE_MODES = {"CYCLING", "CYCLE", "ON_BICYCLE", "BIKING"}
TRAIN_MODES = {"IN_TRAIN", "IN_RAIL_VEHICLE", "IN_SUBWAY", "IN_TRAM", "IN_FUNICULAR"}
SKIP_MODES = {"FLYING", "IN_FERRY",
              "SAILING", "BOATING", "IN_CABLECAR", "IN_GONDOLA_LIFT",
              "SKIING", "KAYAKING", "ROWING", "SURFING", "SWIMMING", "STILL"}

CATEGORIES = ("drive", "walk", "bike", "other", "train")   # "other" = mode unknown

# OSM highway types each kind of trip can use.
_ROADS = ["motorway", "motorway_link", "trunk", "trunk_link", "primary", "primary_link",
          "secondary", "secondary_link", "tertiary", "tertiary_link", "unclassified",
          "residential", "living_street", "service", "road", "track", "busway"]
_FOOT = ["footway", "path", "pedestrian", "steps", "cycleway", "bridleway", "corridor"]
NETWORK_TYPES = {
    "drive": _ROADS,
    "walk": [t for t in _ROADS if not t.startswith("motorway")] + _FOOT,
    "bike": [t for t in _ROADS if not t.startswith("motorway")] + [t for t in _FOOT if t != "steps"],
    "other": _ROADS + _FOOT,
    "train": ["railway:" + t for t in ("subway", "light_rail", "rail", "tram", "monorail", "narrow_gauge",
                                       "funicular")],
}
# Ways that don't count as a junction unless the trip actually used them.
MINOR_TYPES = {"service", "track", "footway", "path", "pedestrian", "steps", "cycleway",
               "bridleway", "corridor"}
_PED_TYPES = set(_FOOT)

# Matching parameters per category.
_SPACING = {"drive": 25.0, "bike": 12.0, "walk": 8.0, "other": 15.0, "train": 25.0}   # min m between points
_VMAX = {"drive": 60.0, "bike": 20.0, "walk": 8.0, "other": 60.0, "train": 90.0}     # m/s, sanity limit
END_STUB_M = 12.0     # trim pieces shorter than this at the ends of a matched stretch
NO_ACC_SIGMA = 35.0   # m: assumed GPS error for points that don't say (Google Timeline paths)

# When choosing a driving route between two GPS points, minor roads count as a
# little longer than they are, so a shortcut through side streets only wins
# when the GPS points actually lead there. (A point sitting on a side street
# still pulls the match onto it.)
ROAD_CLASS_COST = {
    "tertiary": 1.1, "tertiary_link": 1.1,
    "unclassified": 1.3, "residential": 1.3, "road": 1.3, "busway": 1.3,
    "living_street": 1.6, "service": 1.6, "track": 2.0,
}


def mode_category(raw):
    """'drive' / 'walk' / 'bike' / 'skip', or None when unknown."""
    if not raw:
        return None
    m = re.sub(r"[\s-]+", "_", str(raw).strip().upper())
    if m in SKIP_MODES:
        return "skip"
    if m in TRAIN_MODES:
        return "train"
    if m in DRIVE_MODES:
        return "drive"
    if m in WALK_MODES:
        return "walk"
    if m in BIKE_MODES:
        return "bike"
    if m == "UNKNOWN_TRAVEL":
        return "other"
    return None


# ===========================================================================
# Parsing helpers
# ===========================================================================
_LATLNG_RE = re.compile(r"(-?\d+(?:\.\d+)?)\s*°?\s*,\s*(-?\d+(?:\.\d+)?)")


def parse_latlng(v):
    """(lat, lon) from '38.9°, -77.0°', 'geo:38.9,-77.0', E7 dicts, etc."""
    if v is None:
        return None
    if isinstance(v, str):
        s = v.strip()
        if s.lower().startswith("geo:"):
            s = s[4:]
        m = _LATLNG_RE.search(s)
        if not m:
            return None
        lat, lon = float(m.group(1)), float(m.group(2))
    elif isinstance(v, dict):
        for la, lo, scale in (("latitudeE7", "longitudeE7", 1e7), ("latE7", "lngE7", 1e7),
                              ("lat", "lng", 1.0), ("lat", "lon", 1.0),
                              ("latitude", "longitude", 1.0)):
            if la in v and lo in v:
                try:
                    lat, lon = float(v[la]) / scale, float(v[lo]) / scale
                except (TypeError, ValueError):
                    return None
                break
        else:
            for key in ("latLng", "LatLng", "point", "placeLocation", "location"):
                if key in v:
                    return parse_latlng(v[key])
            return None
    else:
        return None
    if -90 <= lat <= 90 and -180 <= lon <= 180 and (lat, lon) != (0.0, 0.0):
        return lat, lon
    return None


def parse_time(v):
    """Timezone-aware datetime from ISO strings or epoch (s or ms)."""
    if v is None or v == "":
        return None
    if isinstance(v, (int, float)) or (isinstance(v, str) and re.fullmatch(r"\d{10,16}", v.strip())):
        x = float(v)
        if x > 1e11:
            x /= 1000.0
        return datetime.fromtimestamp(x, timezone.utc)
    s = str(v).strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    m = re.match(r"^(.*T\d{2}:\d{2}:\d{2})(\.\d+)?(.*)$", s)
    if m and m.group(2):                       # normalise fractional seconds to 6 digits
        s = m.group(1) + (m.group(2) + "000000")[:7] + m.group(3)
    try:
        t = datetime.fromisoformat(s)
    except ValueError:
        return None
    return t if t.tzinfo else t.astimezone()


def local_date(t):
    """Calendar date of a timestamp as you lived it: in its own UTC offset when
    the file gives one (Timeline does), else in this computer's time zone."""
    off = t.utcoffset()
    if off is None or off == timedelta(0):
        return t.astimezone().date()
    return t.date()


def local_time(t):
    """A timestamp as wall-clock time where you were (see local_date)."""
    off = t.utcoffset()
    if off is None or off == timedelta(0):
        return t.astimezone()
    return t


def _localize(points, activities, visits, window=timedelta(hours=12)):
    """Give UTC-stamped points the local UTC offset of the nearest activity or
    visit. (The iPhone export stamps path points in UTC but activities and
    visits in local time, so dates and times would otherwise disagree.)"""
    refs = sorted(((t, t.tzinfo) for a in list(activities) + list(visits) for t in a[:2]
                   if t is not None and t.utcoffset() not in (None, timedelta(0))),
                  key=lambda r: r[0])
    if not refs:
        return points
    keys = [r[0] for r in refs]
    out = []
    for p in points:
        if p.t is not None and p.t.utcoffset() == timedelta(0):
            i = bisect.bisect_left(keys, p.t)
            near = [refs[j] for j in (i - 1, i) if 0 <= j < len(refs)]
            best = min(near, key=lambda r: abs(r[0] - p.t))
            if abs(best[0] - p.t) <= window:
                p = p._replace(t=p.t.astimezone(best[1]))
        out.append(p)
    return out


def parse_date_spec(spec):
    """'2026-10-30', '2026-10', '2026-10-01..2026-10-31', '..2026-10-31',
    '2026-10-01..', or 'all'. Returns (first, last) dates or None for all."""
    if spec is None:
        return None
    s = str(spec).strip().lower()
    if s in ("", "all"):
        return None

    def one(part, end=False):
        part = part.strip()
        if not part:
            return None
        if re.fullmatch(r"\d{4}-\d{2}", part):
            y, mth = map(int, part.split("-"))
            if not end:
                return date(y, mth, 1)
            nxt = date(y + (mth == 12), mth % 12 + 1, 1)
            return nxt - timedelta(days=1)
        return date.fromisoformat(part)

    try:
        if ".." in s:
            a, b = s.split("..", 1)
            return one(a), one(b, end=True)
        return one(s), one(s, end=True)
    except ValueError:
        raise ValueError(f"Can't read --date '{spec}'. Use YYYY-MM-DD, YYYY-MM, "
                         "a range like 2026-10-01..2026-10-31, or 'all'.")


def haversine(lat1, lon1, lat2, lon2):
    r = 6371008.8
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp, dl = p2 - p1, math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(min(1.0, math.sqrt(a)))


# ===========================================================================
# File readers. Each returns (points, activities, visits):
#   points:     list of TrackPoint
#   activities: list of (start, end, mode)  -> modes for points without one
#   visits:     list of (start, end)         -> stationary periods, dropped
# ===========================================================================

def _add(points, t, ll, acc=None, mode=None, seg="timeline"):
    if ll:
        points.append(TrackPoint(t, ll[0], ll[1], acc, mode, seg))


def _offset_time(start, minutes):
    try:
        return start + timedelta(minutes=float(minutes)) if start else None
    except (TypeError, ValueError):
        return None


def _read_timeline_segments(items, points, activities, visits, raw_max_acc):
    """Phone export semanticSegments, or the iPhone array (same item shapes)."""
    for seg in items:
        if not isinstance(seg, dict):
            continue
        st, et = parse_time(seg.get("startTime")), parse_time(seg.get("endTime"))
        for p in seg.get("timelinePath") or []:
            t = parse_time(p.get("time")) or _offset_time(st, p.get("durationMinutesOffsetFromStartTime"))
            _add(points, t, parse_latlng(p.get("point")))
        act = seg.get("activity")
        if isinstance(act, dict):
            mode = (act.get("topCandidate") or {}).get("type") or act.get("type")
            if st and et:
                activities.append((st, et, mode))
            _add(points, st, parse_latlng(act.get("start")), mode=mode)
            _add(points, et, parse_latlng(act.get("end")), mode=mode)
        if isinstance(seg.get("visit"), dict) and st and et:
            visits.append((st, et))


def _read_raw_signals(items, points, raw_max_acc):
    for sig in items or []:
        pos = sig.get("position") if isinstance(sig, dict) else None
        if not isinstance(pos, dict):
            continue
        acc = pos.get("accuracyMeters")
        try:
            acc = float(acc) if acc is not None else None
        except (TypeError, ValueError):
            acc = None
        if acc is not None and acc > raw_max_acc:
            continue
        _add(points, parse_time(pos.get("timestamp")),
             parse_latlng(pos.get("LatLng") or pos.get("latLng")), acc=acc)


def _read_records(locs, points, raw_max_acc):
    for r in locs or []:
        acc = r.get("accuracy")
        if acc is not None and acc > raw_max_acc:
            continue
        mode = None
        acts = r.get("activity") or []
        if acts and isinstance(acts[0], dict):
            inner = acts[0].get("activity") or []
            if inner:
                best = max(inner, key=lambda a: a.get("confidence", 0))
                mode = best.get("type")
        _add(points, parse_time(r.get("timestamp") or r.get("timestampMs")),
             parse_latlng(r), acc=acc, mode=mode)


def _read_semantic_history(objs, points, activities, visits):
    for o in objs or []:
        seg = o.get("activitySegment")
        if seg:
            dur = seg.get("duration") or {}
            st = parse_time(dur.get("startTimestamp") or dur.get("startTimestampMs"))
            et = parse_time(dur.get("endTimestamp") or dur.get("endTimestampMs"))
            mode = seg.get("activityType") or (seg.get("waypointPath") or {}).get("travelMode")
            if st and et:
                activities.append((st, et, mode))
            _add(points, st, parse_latlng(seg.get("startLocation")), mode=mode)
            raw = (seg.get("simplifiedRawPath") or {}).get("points") or []
            for p in raw:
                _add(points, parse_time(p.get("timestamp") or p.get("timestampMs")),
                     parse_latlng(p), mode=mode)
            wps = (seg.get("waypointPath") or {}).get("waypoints") or []
            if wps and st and et:
                n = len(wps)
                for i, wp in enumerate(wps):           # no times: spread evenly
                    _add(points, st + (et - st) * ((i + 1) / (n + 1)), parse_latlng(wp), mode=mode)
            _add(points, et, parse_latlng(seg.get("endLocation")), mode=mode)
        visit = o.get("placeVisit")
        if visit:
            dur = visit.get("duration") or {}
            st = parse_time(dur.get("startTimestamp") or dur.get("startTimestampMs"))
            et = parse_time(dur.get("endTimestamp") or dur.get("endTimestampMs"))
            if st and et:
                visits.append((st, et))


def _local(tag):
    return tag.rsplit("}", 1)[-1]


def _read_gpx(root, path, points):
    n = 0
    for trk in root.iter():
        name = _local(trk.tag)
        if name not in ("trkseg", "rte"):
            continue
        n += 1
        seg = f"{path}#{n}"
        for pt in trk:
            if _local(pt.tag) not in ("trkpt", "rtept"):
                continue
            try:
                lat, lon = float(pt.get("lat")), float(pt.get("lon"))
            except (TypeError, ValueError):
                continue
            t = None
            for child in pt:
                if _local(child.tag) == "time":
                    t = parse_time(child.text)
            points.append(TrackPoint(t, lat, lon, None, None, seg))


def _read_kml(root, path, points):
    n = 0
    for el in root.iter():
        name = _local(el.tag)
        if name == "Track":                                   # gx:Track
            n += 1
            whens = [parse_time(c.text) for c in el if _local(c.tag) == "when"]
            coords = [c.text for c in el if _local(c.tag) == "coord"]
            for i, c in enumerate(coords):
                parts = (c or "").split()
                if len(parts) >= 2:
                    t = whens[i] if i < len(whens) else None
                    points.append(TrackPoint(t, float(parts[1]), float(parts[0]), None, None, f"{path}#{n}"))
        elif name == "LineString":
            n += 1
            for child in el:
                if _local(child.tag) == "coordinates":
                    for c in (child.text or "").split():
                        parts = c.split(",")
                        if len(parts) >= 2:
                            points.append(TrackPoint(None, float(parts[1]), float(parts[0]),
                                                     None, None, f"{path}#{n}"))


def _read_geojson(data, path, points):
    feats = data.get("features") if data.get("type") == "FeatureCollection" else [data]
    n = 0
    for f in feats or []:
        geom = f.get("geometry", f) if isinstance(f, dict) else None
        if not geom:
            continue
        lines = []
        if geom.get("type") == "LineString":
            lines = [geom.get("coordinates") or []]
        elif geom.get("type") == "MultiLineString":
            lines = geom.get("coordinates") or []
        times = ((f.get("properties") or {}).get("coordTimes") or []) if isinstance(f, dict) else []
        for line in lines:
            n += 1
            for i, c in enumerate(line):
                t = parse_time(times[i]) if i < len(times) and isinstance(times[i], str) else None
                points.append(TrackPoint(t, float(c[1]), float(c[0]), None, None, f"{path}#{n}"))


# Waytrace's Core Motion labels -> activity types, as the app writes them into
# Records.json (Exporter.recordsModes).
_WAYTRACE_MODES = {"automotive": "IN_VEHICLE", "cycling": "ON_BICYCLE", "running": "RUNNING",
                   "walking": "WALKING", "stationary": "STILL"}


def waytrace_modes(labels):
    """Activity types for a recording's points: a run of 'stationary' between two
    points of the same moving type (a red light) takes that type, so the trip
    isn't cut in two there."""
    modes = [_WAYTRACE_MODES.get(a or "") for a in labels]
    i = 0
    while i < len(modes):
        if modes[i] != "STILL":
            i += 1
            continue
        j = i
        while j < len(modes) and modes[j] == "STILL":
            j += 1
        if i > 0 and j < len(modes) and modes[i - 1] is not None and modes[i - 1] == modes[j] \
                and modes[i - 1] != "STILL":
            for k in range(i, j):
                modes[k] = modes[i - 1]
        i = j
    return modes


def _read_waytrace_csv(text, points, raw_max_acc):
    """A Waytrace recording (.csv): unix_time, latitude, longitude,
    horizontal_accuracy_m, activity, ... Read like the app's Records.json copy of
    it: points less accurate than raw_max_acc are left out."""
    import csv
    import io
    rows = list(csv.reader(io.StringIO(text)))
    col = {h.strip().lower(): i for i, h in enumerate(rows[0])} if rows else {}
    if not {"unix_time", "latitude", "longitude"} <= set(col):
        raise ValueError("not a Waytrace recording")
    raw = []
    for r in rows[1:]:
        def cell(name):
            i = col.get(name)
            return r[i].strip() if i is not None and i < len(r) else ""
        try:
            t, lat, lon = float(cell("unix_time")), float(cell("latitude")), float(cell("longitude"))
        except ValueError:
            continue                              # a damaged line
        if not all(map(math.isfinite, (t, lat, lon))):
            continue
        try:
            acc = float(cell("horizontal_accuracy_m"))
        except ValueError:
            acc = None
        raw.append((t, lat, lon, acc, cell("activity")))
    raw.sort(key=lambda x: x[0])
    for (t, lat, lon, acc, _), mode in zip(raw, waytrace_modes([x[4] for x in raw])):
        if acc is not None and acc > raw_max_acc:
            continue
        _add(points, datetime.fromtimestamp(t, timezone.utc), (lat, lon), acc=acc, mode=mode)


def _waytrace_kml_fixes(root):
    """The point placemarks of a KML in a Waytrace recording's layout (styleUrl #fix,
    with a time): the app's recording KMLs, and road_to_kml's own line KMLs."""
    out = []
    for pm in root.iter():
        if _local(pm.tag) != "Placemark":
            continue
        style = when = coords = None
        data = {}
        for c in pm.iter():
            tag = _local(c.tag)
            if tag == "styleUrl":
                style = (c.text or "").strip()
            elif tag == "when":
                when = c.text
            elif tag == "coordinates":
                coords = c.text
            elif tag == "Data":
                v = next((x for x in c if _local(x.tag) == "value"), None)
                data[c.get("name") or ""] = (v.text or "").strip() if v is not None else ""
        if style == "#fix" and coords and (when or data.get("time_utc")):
            out.append((when or data.get("time_utc"), coords, data))
    return out


def _read_waytrace_kml(fixes, points, raw_max_acc):
    """A Waytrace recording's KML (what the backup keeps): every point, older ones'
    hidden stationary ones too, with its time, accuracy and activity, read like the
    recording's CSV. Activity types road_to_kml itself wrote (a line KML) are kept
    as they are."""
    raw = []
    for when, coords, data in fixes:
        t = parse_time(when)
        parts = coords.strip().split(",")
        try:
            lon, lat = float(parts[0]), float(parts[1])
        except (IndexError, ValueError):
            continue
        if t is None or not (math.isfinite(lat) and math.isfinite(lon)):
            continue
        try:
            acc = float(data.get("horizontal_accuracy_m", ""))
        except ValueError:
            acc = None
        raw.append((t, lat, lon, acc, data.get("activity", "")))
    raw.sort(key=lambda x: x[0])
    modes = waytrace_modes([x[4] for x in raw])
    for (t, lat, lon, acc, label), mode in zip(raw, modes):
        if mode is None and label and label not in _WAYTRACE_MODES and mode_category(label) is not None:
            mode = label
        if acc is not None and acc > raw_max_acc:
            continue
        _add(points, t, (lat, lon), acc=acc, mode=mode)


def read_track_file(path, raw_max_acc=40.0):
    """Read one GPS/history file. Returns (points, activities, visits, kind)."""
    points, activities, visits = [], [], []
    with open(path, "rb") as fh:
        raw = fh.read()
    head = raw[:2000].lstrip()
    if head.startswith(b"<") or head.startswith(b"\xef\xbb\xbf<"):
        root = ET.fromstring(raw)
        if _local(root.tag) == "gpx":
            _read_gpx(root, path, points)
            return points, activities, visits, "GPX"
        fixes = _waytrace_kml_fixes(root)
        if fixes:
            _read_waytrace_kml(fixes, points, raw_max_acc)
            return points, activities, visits, "Waytrace recording"
        _read_kml(root, path, points)
        return points, activities, visits, "KML"

    first = raw.decode("utf-8-sig", errors="replace").split("\n", 1)[0].lower()
    if "unix_time" in first and "latitude" in first:
        _read_waytrace_csv(raw.decode("utf-8-sig", errors="replace"), points, raw_max_acc)
        return points, activities, visits, "Waytrace recording"

    data = json.loads(raw.decode("utf-8-sig"))
    if isinstance(data, list):
        _read_timeline_segments(data, points, activities, visits, raw_max_acc)
        kind = "Google Timeline (iPhone export)"
    elif isinstance(data, dict) and ("semanticSegments" in data or "rawSignals" in data):
        _read_timeline_segments(data.get("semanticSegments") or [], points, activities, visits, raw_max_acc)
        _read_raw_signals(data.get("rawSignals"), points, raw_max_acc)
        kind = "Google Timeline (phone export)"
    elif isinstance(data, dict) and "locations" in data:
        _read_records(data["locations"], points, raw_max_acc)
        kind = "Google Takeout Records.json"
    elif isinstance(data, dict) and "timelineObjects" in data:
        _read_semantic_history(data["timelineObjects"], points, activities, visits)
        kind = "Google Takeout Semantic Location History"
    elif isinstance(data, dict) and data.get("type") in ("FeatureCollection", "Feature",
                                                          "LineString", "MultiLineString"):
        _read_geojson(data, path, points)
        kind = "GeoJSON"
    else:
        raise ValueError(f"Don't recognise the format of {path}.")
    return points, activities, visits, kind


# ===========================================================================
# From points to trips
# ===========================================================================

def _assign_modes(points, activities):
    if not activities:
        return points
    acts = sorted(a for a in activities if a[0] and a[1])
    starts = [a[0] for a in acts]
    out = []
    for p in points:
        if p.t is not None:
            i = bisect.bisect_right(starts, p.t) - 1
            while i >= 0 and acts[i][0] <= p.t:
                if acts[i][1] >= p.t:
                    p = p._replace(mode=p.mode or acts[i][2], act=i)
                    break
                i -= 1
        out.append(p)
    return out


VISIT_MOVE_M = 1000.0      # a "visit" whose points spread wider than this...
VISIT_MIN_SPEED = 0.8      # ...at an average of at least this many m/s (~3 km/h) was really travel


def _drop_visits(points, visits, margin=timedelta(minutes=2), activities=(), log=print):
    """
    Drop the points recorded while you were staying somewhere. Timeline
    sometimes labels a stretch of real travel as a visit (a stop), though;
    when the points inside a visit spread out over more than VISIT_MOVE_M,
    at an average of VISIT_MIN_SPEED or more, they are kept and given a
    travel mode instead (see _moving_visit_mode).
    """
    if not visits:
        return points
    vs = sorted(visits)
    starts = [v[0] for v in vs]
    where = []                       # visit index a point is dropped for, or None
    inside = defaultdict(list)       # visit index -> every point in its whole time span
    for k, p in enumerate(points):
        hit = None
        if p.t is not None:
            i = bisect.bisect_right(starts, p.t) - 1
            while i >= 0:
                s, e = vs[i]
                if s <= p.t <= e:
                    inside[i].append(k)
                    if hit is None and s + margin < p.t < e - margin:
                        hit = i
                if e < p.t - timedelta(days=2):
                    break
                i -= 1
        where.append(hit)

    def path_points(ks):
        """The plain path points among ks, in time order, without one-off
        jumps. (Timeline's activity start/end points are left out: they are
        sometimes placed kilometres from where the trip really began.)"""
        ps = sorted((points[k] for k in ks if not points[k].mode), key=lambda p: p.t)
        out = []
        for j, p in enumerate(ps):
            nb = [q for q in (ps[j - 1] if j else None, ps[j + 1] if j + 1 < len(ps) else None) if q]
            if nb and all(haversine(p.lat, p.lon, q.lat, q.lon)
                          > 60.0 * max(1.0, abs((p.t - q.t).total_seconds())) for q in nb):
                continue                 # faster than 60 m/s to every neighbour: a stray point
            out.append(p)
        return out

    def spread(ps):
        lats = [p.lat for p in ps]
        lons = [p.lon for p in ps]
        return haversine(min(lats), min(lons), max(lats), max(lons))

    def travelled(ks):
        ps = path_points(ks)
        if len(ps) < 3 or spread(ps) <= VISIT_MOVE_M:
            return False
        secs = max(1.0, (ps[-1].t - ps[0].t).total_seconds())
        return _length(ps) / secs >= VISIT_MIN_SPEED     # kept moving, not just arrived and left

    moving = sorted(i for i, ks in inside.items() if travelled(ks))
    # back-to-back mislabeled visits are one stretch of travel
    runs = []
    for i in moving:
        if runs and vs[i][0] <= runs[-1][2] + timedelta(minutes=2):
            runs[-1][1].append(i)
            runs[-1][2] = max(runs[-1][2], vs[i][1])
        else:
            runs.append([vs[i][0], [i], vs[i][1]])

    keep_as = {}                     # point index -> (mode, act id)
    for n, (r_start, idx, r_end) in enumerate(runs):
        ks = sorted({k for i in idx for k in inside[i]}, key=lambda k: points[k].t)
        clean = path_points(ks)
        dist = _length(clean)
        secs = max(1.0, (clean[-1].t - clean[0].t).total_seconds())
        mode = _moving_visit_mode(dist / secs, r_start, r_end, activities)
        for k in ks:
            # the points inside, plus the edge points kept by the margin
            if where[k] in idx or (where[k] is None and not points[k].mode):
                keep_as[k] = (mode, -(n + 1))
        cat = mode_category(mode) or "other"
        log(f"  Note: Timeline marked {local_time(r_start):%Y-%m-%d %H:%M}-{local_time(r_end):%H:%M} "
            f"as a stop, but the GPS moved {dist / 1000:.1f} km (about {dist / secs * 3.6:.0f} km/h); "
            f"treating it as {'unknown travel' if cat == 'other' else {'drive': 'driving', 'walk': 'walking', 'bike': 'cycling'}[cat]}.")

    out = []
    for k, p in enumerate(points):
        if k in keep_as:
            mode, act = keep_as[k]
            out.append(p if p.mode else p._replace(mode=mode, act=act))
        elif where[k] is None:
            out.append(p)
    return out


def _drop_spikes(pts, vmax=90.0):
    """Drop single points that are impossibly far from both their neighbours
    (faster than vmax m/s each way). Timeline sometimes puts an activity's
    start or end point kilometres away; left in, it splits the trip and
    leaves a gap in the road."""
    out = []
    for j, p in enumerate(pts):
        if 0 < j < len(pts) - 1:
            a, b = pts[j - 1], pts[j + 1]
            far = [haversine(p.lat, p.lon, q.lat, q.lon) > vmax * max(1.0, abs((p.t - q.t).total_seconds()))
                   for q in (a, b)]
            # ...and the neighbours themselves are close enough to join up
            if all(far) and haversine(a.lat, a.lon, b.lat, b.lon) <= vmax * max(1.0, (b.t - a.t).total_seconds()):
                continue
        out.append(p)
    return out


def _moving_visit_mode(speed, start, end, activities, near=timedelta(minutes=5)):
    """Travel mode for a mislabeled visit: from its average speed (m/s) and
    the activities just before and after it."""
    around = set()
    for a in activities:
        if a[0] and a[1] and len(a) > 2 and (abs(a[1] - start) <= near or abs(a[0] - end) <= near):
            c = mode_category(a[2])
            if c in ("drive", "walk", "bike"):
                around.add(c)
    if speed >= 8.0:                     # ~29 km/h average: not on foot or bike
        return "IN_PASSENGER_VEHICLE"
    if speed > 2.5 and "drive" in around:
        return "IN_PASSENGER_VEHICLE"
    if speed > 2.5 and "bike" in around:
        return "CYCLING"
    if speed <= 2.5:
        return "WALKING"
    return "UNKNOWN_TRAVEL"              # mapped as 'other' (any road or path)


_RECORDING_NAME = re.compile(r"^(\d{4})-(\d{2})-(\d{2})_\d{2}-\d{2}-\d{2}(?:[-_]\d+)?\.(csv|kml)$", re.I)
RECORDING_GAP = timedelta(minutes=10)     # a longer break in a recording ends what it covers
RECORDING_MARGIN = timedelta(seconds=60)  # Timeline's minute-stamped points either side


def recording_files(paths, first=None, last=None):
    """The Waytrace recordings in these folders and files that may hold points
    from first..last (dates; None = open): recordings (.csv), and their KMLs
    (.kml, all the backup keeps of them), the CSV when a folder has both. A
    recording is named for the local time it started (2026-10-30_09-12-44.csv)
    and ends before the next one starts, so a file is kept if it started by
    `last` and the next one started on or after `first`. Files named otherwise
    are always kept (KMLs in a folder only when named like a recording).
    Returns (files, number of recordings looked at)."""
    files = []
    for path in paths:
        if os.path.isdir(path):
            names = [n for n in sorted(os.listdir(path)) if not n.startswith(".")
                     and (n.lower().endswith(".csv")
                          or (n.lower().endswith(".kml") and _RECORDING_NAME.match(n)))]
            csvs = {os.path.splitext(n)[0].lower() for n in names if n.lower().endswith(".csv")}
            files += [os.path.join(path, n) for n in names
                      if n.lower().endswith(".csv") or os.path.splitext(n)[0].lower() not in csvs]
        elif os.path.isfile(path):
            files.append(path)
        else:
            raise ValueError(f"Recordings: can't find {path}.")
    named, other = [], []
    for f in files:
        m = _RECORDING_NAME.match(os.path.basename(f))
        (named if m else other).append((date(int(m[1]), int(m[2]), int(m[3])) if m else None, f))
    named.sort(key=lambda x: (x[0], os.path.basename(x[1])))
    keep = []
    for i, (start, f) in enumerate(named):
        nxt = named[i + 1][0] if i + 1 < len(named) else None
        if (last is None or start <= last) and (first is None or nxt is None or nxt >= first):
            keep.append(f)
    return keep + [f for _, f in other], len(files)


def _covered(recorded):
    """The time spans the recordings cover: runs of their points with no break
    longer than RECORDING_GAP, widened by RECORDING_MARGIN."""
    spans = []
    for t in sorted(p.t for p in recorded if p.t is not None):
        if spans and t - spans[-1][1] <= RECORDING_GAP:
            spans[-1][1] = t
        else:
            spans.append([t, t])
    return [(a - RECORDING_MARGIN, b + RECORDING_MARGIN) for a, b in spans]


def read_points(paths, date_spec=None, max_days_without_date=31, log=print, recordings=None, eve=None):
    """Read files and keep the dates asked for. Returns (points, activities,
    visits), points in file order. With `recordings` (Waytrace recording folders
    or files), the recordings that overlap those dates (or the files' own dates)
    are read too, and where one covers the time its points are used instead of
    the other files'. `eve`, a list, is filled with the points of the day before the
    first date (a flight that landed after midnight started then)."""
    points, activities, visits = [], [], []
    for path in paths:
        pts, acts, vis, kind = read_track_file(path)
        log(f"  {os.path.basename(path)}: {kind}, {len(pts)} point(s)")
        points += pts
        activities += acts
        visits += vis

    points = _localize(points, activities, visits)
    rng = parse_date_spec(date_spec)
    eve_day = rng[0] - timedelta(days=1) if eve is not None and rng and rng[0] else None
    before = [p for p in points if eve_day and p.t is not None and local_date(p.t) == eve_day]
    before_recorded = []

    if recordings:
        if rng is not None:
            first, last = rng
        elif date_spec is None and any(p.t is not None for p in points):
            days = [local_date(p.t) for p in points if p.t is not None]
            first, last = min(days), max(days)
        else:
            first = last = None
        files, looked = recording_files(recordings, first, last)
        recorded, lines = [], []
        for path in files:
            try:
                pts, _, _, kind = read_track_file(path)
            except (ValueError, ET.ParseError):
                kind = None
            if kind != "Waytrace recording":
                lines.append(f"  Note: {os.path.basename(path)} isn't a Waytrace recording; skipped.")
                continue
            pts = _localize(pts, activities, visits)
            before_recorded += [p for p in pts if eve_day and local_date(p.t) == eve_day]
            pts = [p for p in pts
                   if (first is None or local_date(p.t) >= first) and (last is None or local_date(p.t) <= last)]
            if pts:
                lines.append(f"  {os.path.basename(path)}: {kind}, {len(pts)} point(s)")
            recorded += pts
        used = sum(1 for line in lines if not line.startswith("  Note:"))
        log(f"  Recordings: {used} of {looked} have points on these dates.")
        for line in lines:
            log(line)
        spans = _covered(recorded)
        starts = [a for a, _ in spans]

        def covered(t):
            i = bisect.bisect_right(starts, t) - 1
            return i >= 0 and t <= spans[i][1]

        kept = [p for p in points if p.t is None or not covered(p.t)]
        if spans:
            secs = sum((b - a - 2 * RECORDING_MARGIN).total_seconds() for a, b in spans)
            h, m = divmod(int(round(secs / 60)), 60)
            log(f"  Recordings cover {f'{h} h {m} min' if h else f'{m} min'}; "
                f"{len(points) - len(kept)} point(s) from the other files in that time left out.")
        points = kept + recorded
        for path in (recording_files(recordings, eve_day, eve_day)[0] if eve_day else []):
            if path in files:
                continue
            try:
                pts, _, _, kind = read_track_file(path)
            except (ValueError, ET.ParseError):
                continue
            if kind == "Waytrace recording":
                before_recorded += [p for p in _localize(pts, activities, visits) if local_date(p.t) == eve_day]
        eve_spans = _covered(before_recorded)
        before = [p for p in before if not any(a <= p.t <= b for a, b in eve_spans)]
    if eve is not None:
        eve += before + before_recorded
    timed = [p for p in points if p.t is not None]
    if rng is None and date_spec is None and timed:
        days = {local_date(p.t) for p in timed}
        if len(days) > max_days_without_date:
            raise ValueError(
                f"These files cover {len(days)} days ({min(days)} to {max(days)}). "
                "Pick the dates to map with --date, e.g. --date 2026-10-30 or "
                "--date 2026-10-01..2026-10-31 (or --date all)."
            )

    if rng:
        first, last = rng
        if any(p.t is None for p in points):
            log("  Note: some points have no time, so --date can't filter them; they're kept.")
        points = [p for p in points if p.t is None
                  or ((first is None or local_date(p.t) >= first)
                      and (last is None or local_date(p.t) <= last))]
    return points, activities, visits


BEFORE = timedelta(hours=24)              # how far back --before reads


def points_before(paths, points, eve=(), log=print):
    """--before: the points in these files from the BEFORE up to the first of `points`, added to `eve`
    (what read_points found of the day before)."""
    first = min((p.t for p in points if p.t is not None), default=None)
    if first is None:
        return list(eve)
    out, have = list(eve), {p.t for p in eve}
    for path in paths:
        pts, acts, vis, kind = read_track_file(path)
        pts = [p for p in _localize(pts, acts, vis) if p.t is not None and first - BEFORE <= p.t < first and p.t not in have]
        log(f"  Before these: {os.path.basename(path)}, {len(pts)} point(s), only to see where a flight took off.")
        out += pts
        have |= {p.t for p in pts}
    return out


def load_trips(paths, date_spec=None, travel_modes=CATEGORIES, gap_minutes=10.0,
               max_days_without_date=31, log=print):
    """Read files, filter by date/mode, and split into Trips."""
    points, activities, visits = read_points(paths, date_spec, max_days_without_date, log)
    return trips_from_points(points, activities, visits, travel_modes, gap_minutes, log)


def trips_from_points(points, activities, visits, travel_modes=CATEGORIES, gap_minutes=10.0,
                      log=print):
    """Split points (from read_points) into Trips of the travel modes asked for."""
    return split_trips(travel_points(points, activities, visits, log), travel_modes, gap_minutes)


def travel_points(points, activities, visits, log=print):
    """The points with the files' travel modes, less those from while you stayed somewhere."""
    points = _assign_modes(points, activities)
    return _drop_visits(points, visits, activities=activities, log=log)


CHANGE_S = 90.0     # going from one way of traveling to another within this, the trips join up


def split_trips(points, travel_modes=CATEGORIES, gap_minutes=10.0):
    """Split points that have their travel modes (travel_points) into Trips."""
    wanted = set(travel_modes)
    groups = defaultdict(list)
    for p in points:
        groups[p.seg].append(p)

    trips = []
    for seg, pts in groups.items():
        if all(p.t is not None for p in pts):
            pts.sort(key=lambda p: p.t)
            pts = _drop_spikes(pts)
        cur, cat = [], None

        def flush():
            if len(cur) >= 2:
                c = cat or "other"
                if c in wanted:
                    trips.append(Trip(c, _downsample(cur, c)))

        prev = None
        for p in pts:
            pc = mode_category(p.mode)
            if pc == "skip" or (pc == "train" and "train" not in wanted):
                flush()
                cur, cat, prev = [], None, None
                continue
            split = joined = False
            if prev is not None:
                d = haversine(prev.lat, prev.lon, p.lat, p.lon)
                if p.t is not None and prev.t is not None:
                    dt = (p.t - prev.t).total_seconds()
                    same_activity = p.act is not None and p.act == prev.act
                    if (dt > gap_minutes * 60 and not same_activity) \
                            or (dt > 0 and d / dt > 90) or (dt <= 0 and d > 2000):
                        split = True
                elif d > 5000:
                    split = True
                if (pc and cat and pc != cat) or (pc != cat and "train" in (pc, cat)):
                    if not split and "train" not in (pc, cat) and 0 < d and p.t is not None \
                            and prev.t is not None and dt <= CHANGE_S:
                        joined = True
                    split = True
            if joined and cat != "walk":
                cur.append(p)                # the way from one to the other: by car or bike, not on foot
            if split:
                flush()
                cur, cat = [prev] if joined and cat == "walk" else [], None
            cur.append(p)
            if pc and cat is None:
                cat = pc
            prev = p
        flush()

    trips = [t for t in trips if len(t.points) >= 2 and _length(t.points) >= 50]
    trips.sort(key=trip_start)
    return trips


def trip_start(trip):
    return trip.points[0].t or datetime.min.replace(tzinfo=timezone.utc)


def _length(pts):
    return sum(haversine(a.lat, a.lon, b.lat, b.lon) for a, b in zip(pts, pts[1:]))


def _downsample(pts, category):
    spacing = _SPACING.get(category, 15.0)
    out = [pts[0]]
    for p in pts[1:]:
        if haversine(out[-1].lat, out[-1].lon, p.lat, p.lon) >= spacing:
            out.append(p)
    if out[-1] is not pts[-1] and len(pts) > 1:
        out.append(pts[-1])
    return out


def trip_length_km(trip):
    return _length(trip.points) / 1000.0


# ===========================================================================
# Photos: extra points for the trips they were taken on, and markers on a line
# ===========================================================================

Photo = namedtuple("Photo", "name t lat lon acc alt video")

PHOTO_EXTENSIONS = (".jpg", ".jpeg", ".heic", ".heif", ".png", ".tif", ".tiff", ".dng", ".webp")
PHOTO_LIST_COLUMNS = ("name", "time", "latitude", "longitude", "accuracy_m", "altitude_m", "video")
# A photo joins a trip only if getting to it and back on course is possible in the time
# between the trip's points either side, at this speed (m/s), give or take PHOTO_SLACK_M
# plus the photo's own accuracy each way.
_PHOTO_VMAX = {"drive": 45.0, "bike": 15.0, "walk": 4.0, "other": 45.0}
PHOTO_SLACK_M = 100.0


def _num(v):
    try:
        x = float(str(v).strip())
    except (TypeError, ValueError):
        return None
    return x if math.isfinite(x) else None


def _place(lat, lon):
    """(lat, lon) if it's a real position (not missing, out of range or 0,0)."""
    if lat is None or lon is None or not (-90 <= lat <= 90 and -180 <= lon <= 180) or (lat == 0 and lon == 0):
        return None, None
    return lat, lon


def read_photo_list(path):
    """A photo list CSV, as Waytrace writes it: name, time (ISO 8601 with its UTC
    offset), latitude, longitude, accuracy_m, altitude_m, video (blank where unknown)."""
    import csv
    out = []
    with open(path, newline="", encoding="utf-8-sig") as fh:
        for row in csv.DictReader(fh):
            r = {(k or "").strip().lower(): (v or "").strip() for k, v in row.items()}
            lat, lon = _place(_num(r.get("latitude")), _num(r.get("longitude")))
            out.append(Photo(r.get("name") or "photo", parse_time(r.get("time")), lat, lon,
                             _num(r.get("accuracy_m")), _num(r.get("altitude_m")),
                             r.get("video", "").lower() in ("1", "yes", "true", "y")))
    return out


def _ratio(v):
    try:
        return float(v.num) / float(v.den) if hasattr(v, "num") else float(v)
    except (TypeError, ValueError, ZeroDivisionError):
        return None


def _exif_dms(tags, key, ref_key):
    tag = tags.get(key)
    if tag is None:
        return None
    parts = [_ratio(x) for x in getattr(tag, "values", [])[:3]]
    if len(parts) < 3 or any(x is None for x in parts):
        return None
    v = parts[0] + parts[1] / 60 + parts[2] / 3600
    ref = str(tags.get(ref_key, "")).strip().upper()
    return -v if ref in ("S", "W") else v


def read_photo_file(path, exifread):
    """One photo's Photo from its EXIF. The time is the moment it was taken with its
    UTC offset (OffsetTimeOriginal), else the GPS clock (UTC); a time with no zone
    at all is left out (t None) rather than guessed."""
    with open(path, "rb") as fh:
        tags = exifread.process_file(fh, details=False)
    name = os.path.splitext(os.path.basename(path))[0]
    t = None
    when = str(tags.get("EXIF DateTimeOriginal") or tags.get("Image DateTime") or "").strip()
    offset = str(tags.get("EXIF OffsetTimeOriginal") or tags.get("EXIF OffsetTime") or "").strip()
    m = re.match(r"(\d{4}):(\d{2}):(\d{2}) (\d{2}):(\d{2}):(\d{2})", when)
    if m and re.fullmatch(r"[+-]\d{2}:\d{2}", offset):
        sub = re.sub(r"\D", "", str(tags.get("EXIF SubSecTimeOriginal") or ""))[:6]
        t = parse_time(f"{m[1]}-{m[2]}-{m[3]}T{m[4]}:{m[5]}:{m[6]}{'.' + sub if sub else ''}{offset}")
    if t is None:
        d = re.match(r"(\d{4}):(\d{2}):(\d{2})", str(tags.get("GPS GPSDate") or ""))
        hms = [_ratio(x) for x in getattr(tags.get("GPS GPSTimeStamp"), "values", [])[:3]]
        if d and len(hms) == 3 and None not in hms:
            t = datetime(int(d[1]), int(d[2]), int(d[3]), tzinfo=timezone.utc) + timedelta(
                hours=hms[0], minutes=hms[1], seconds=hms[2])
    lat, lon = _place(_exif_dms(tags, "GPS GPSLatitude", "GPS GPSLatitudeRef"),
                      _exif_dms(tags, "GPS GPSLongitude", "GPS GPSLongitudeRef"))
    acc_tag = tags.get("GPS GPSHPositioningError") or tags.get("GPS Tag 0x001F")
    acc = _ratio(getattr(acc_tag, "values", [None])[0])
    alt = _ratio(getattr(tags.get("GPS GPSAltitude"), "values", [None])[0])
    if alt is not None and str(tags.get("GPS GPSAltitudeRef", "0")).strip() in ("1", "Below Sea Level"):
        alt = -alt
    return Photo(name, t, lat, lon, acc, alt, False)


def read_photos(paths, log=print):
    """Photos from folders (searched with their subfolders), photo files and photo
    list CSVs. Folders and photo files need the exifread package."""
    photos, files = [], []
    for path in paths:
        if os.path.isdir(path):
            for root, dirs, names in os.walk(path):
                dirs.sort()
                files += [os.path.join(root, n) for n in sorted(names)
                          if n.lower().endswith(PHOTO_EXTENSIONS) and not n.startswith("._")]
        elif path.lower().endswith(".csv"):
            got = read_photo_list(path)
            log(f"  {os.path.basename(path)}: photo list, {len(got)} photo(s)")
            photos += got
        elif os.path.isfile(path):
            files.append(path)
        else:
            raise ValueError(f"Photos: can't find {path}.")
    if files:
        try:
            import exifread
        except ImportError:
            raise ValueError("Reading photos needs the exifread package: pip install exifread")
        got, unreadable = [], 0
        for i, f in enumerate(files, 1):
            try:
                got.append(read_photo_file(f, exifread))
            except Exception:
                unreadable += 1
            if i % 1000 == 0:
                log(f"  Read {i} of {len(files)} photo files...")
        no_time = sum(1 for p in got if p.t is None)
        no_place = sum(1 for p in got if p.t is not None and p.lat is None)
        log(f"  Photos: {len(files)} file(s) read" + "".join(
            f"; {n} {what}" for n, what in ((no_time, "without a time and time zone (left out)"),
                                           (no_place, "without a location"),
                                           (unreadable, "couldn't be read")) if n))
        photos += got
    return [p for p in photos if p.t is not None]


def time_slack(p):
    """How far off a point's time may be, in seconds. Timeline's path points are
    stamped only to the whole minute (the iPhone export counts whole minutes from
    the segment's start), so a point at :00 may be from any time that minute or
    the one before; other times (recordings, GPX) are taken as exact."""
    return 60.0 if p.t.second == 0 and p.t.microsecond == 0 else 0.0


def photo_slot(pts, ph):
    """Where a photo with a location goes among time-ordered points: the gap
    (k = between pts[k-1] and pts[k]) that adds the least distance to the path,
    among the gaps its time allows. With exact times that's its own place in
    time; with minute-stamped points it may be a gap or two either side, so a
    photo doesn't send the line back to where it was a minute before."""
    times = [p.t for p in pts]
    i = bisect.bisect_right(times, ph.t)

    def allowed(k):
        lo = pts[k - 1].t - timedelta(seconds=time_slack(pts[k - 1])) if k > 0 else None
        hi = pts[k].t + timedelta(seconds=time_slack(pts[k])) if k < len(pts) else None
        return (lo is None or ph.t >= lo) and (hi is None or ph.t <= hi)

    cands = [i]
    k = i - 1
    while k >= 0 and allowed(k):
        cands.append(k)
        k -= 1
    k = i + 1
    while k <= len(pts) and allowed(k):
        cands.append(k)
        k += 1

    def added(k):
        a = pts[k - 1] if k > 0 else None
        b = pts[k] if k < len(pts) else None
        d = sum(haversine(q.lat, q.lon, ph.lat, ph.lon) for q in (a, b) if q is not None)
        return d - haversine(a.lat, a.lon, b.lat, b.lon) if a is not None and b is not None else d

    return min(cands, key=lambda k: (round(added(k), 6), abs(k - i)))


def _backtracks(a, b, ph, slack):
    """True if the photo lies behind a or past b, along the way from a to b,
    by more than slack metres (it would send the route back on itself)."""
    length = haversine(a.lat, a.lon, b.lat, b.lon)
    if length < 1.0:
        return False
    kx = math.cos(math.radians((a.lat + b.lat) / 2)) * 111320.0
    ky = 111320.0
    bx, by = (b.lon - a.lon) * kx, (b.lat - a.lat) * ky
    px, py = (ph.lon - a.lon) * kx, (ph.lat - a.lat) * ky
    along = (px * bx + py * by) / math.hypot(bx, by)
    return along < -slack or along > math.hypot(bx, by) + slack


def add_photos(trips, photos, log=print):
    """Each photo with a location, taken during a trip, becomes one more point of
    that trip at its time, if it fits: getting there from the trip's point before
    and on to the point after must be possible in the time between them. Photos
    taken while you were stopped (between trips) or outside the dates aren't used.
    Returns the trips, with the photo points added."""
    located = sorted((p for p in photos if p.t is not None and p.lat is not None), key=lambda p: p.t)
    if not located:
        return trips
    taken = [p.t for p in located]
    done = set()
    used = misfit = 0
    out = []
    for trip in trips:
        pts = trip.points
        if len(pts) < 2 or any(p.t is None for p in pts):
            out.append(trip)
            continue
        times = [p.t for p in pts]
        lo, hi = bisect.bisect_left(taken, times[0]), bisect.bisect_right(taken, times[-1])
        extra = []
        vmax = _PHOTO_VMAX.get(trip.category, 45.0)
        for k in range(lo, hi):
            if k in done:
                continue
            done.add(k)
            ph = located[k]
            i = photo_slot(pts, ph)
            before, after = pts[i - 1] if i > 0 else None, pts[i] if i < len(pts) else None
            slack = PHOTO_SLACK_M + (ph.acc or 0.0)
            reach = 0.0
            for q in (before, after):
                if q is not None:
                    reach += haversine(q.lat, q.lon, ph.lat, ph.lon)
            ends = [q for q in (before, after) if q is not None]
            span = (abs((ends[1].t - ends[0].t).total_seconds()) + time_slack(ends[0]) + time_slack(ends[1])
                    if len(ends) == 2 else 0.0)
            fits = reach <= vmax * span + slack * len(ends)
            if fits and before is not None and after is not None and _backtracks(before, after, ph, slack):
                fits = False
            if fits:
                extra.append((i, TrackPoint(ph.t, ph.lat, ph.lon, ph.acc, None, "photo")))
                used += 1
            else:
                misfit += 1
        if extra:
            # each photo goes into its gap; photos in one gap in time order
            merged = sorted([(n, 0, p.t, n, p) for n, p in enumerate(pts)] +
                            [(g - 0.5, 1, p.t, n, p) for n, (g, p) in enumerate(extra)],
                            key=lambda m: m[:4])
            trip = Trip(trip.category, [m[4] for m in merged])
        out.append(trip)
    rest = len(located) - used - misfit
    parts = [f"{used} added to the trips they were taken on"]
    if rest:
        parts.append(f"{rest} taken while stopped or outside these trips")
    if misfit:
        parts.append(f"{misfit} off the trip's path at the time (left out)")
    log(f"  Photos with a location: {'; '.join(parts)}.")
    return out


# ---------------------------------------------------------------------------
# The line: every point in time order, with photos, like a Waytrace recording's KML
# ---------------------------------------------------------------------------

LINE_BREAK_SECONDS = 30 * 60   # a gap this long that also moved this far breaks the line
LINE_BREAK_M = 1000.0
PHOTO_MAX_GAP = 10 * 60        # a photo without a location needs a point this close in time
LEAVE_TIME = 60                # after a wait, about how long before the next point you set off


def line_points(points, activities=()):
    """The points for a line, in time order: untimed points and stray jumps out,
    each with its travel mode where the file gives one."""
    pts = sorted((p for p in _assign_modes(points, activities) if p.t is not None), key=lambda p: p.t)
    return _drop_spikes(pts)


def line_pieces(pts):
    """Indexes where each piece of the line starts: a new piece after a gap that
    was both long and far (the phone was off, or a flight)."""
    starts = [0]
    for i in range(1, len(pts)):
        a, b = pts[i - 1], pts[i]
        if ((b.t - a.t).total_seconds() > LINE_BREAK_SECONDS
                and haversine(a.lat, a.lon, b.lat, b.lon) > LINE_BREAK_M):
            starts.append(i)
    return starts


def place_photo(t, pts, piece_of):
    """Where the line puts you at time t (port of Waytrace's PhotoPlacer.position):
    between two points of one piece, spread over the gap if you were moving, else
    at the earlier point until about a minute before the later one; otherwise the
    nearest point within PHOTO_MAX_GAP. Returns (lat, lon) or None."""
    if not pts:
        return None
    i = bisect.bisect_left([p.t for p in pts], t)
    a = pts[i - 1] if i > 0 else None
    b = pts[i] if i < len(pts) else None
    if a is not None and b is not None and piece_of[i - 1] == piece_of[i]:
        span = (b.t - a.t).total_seconds()
        moved = haversine(a.lat, a.lon, b.lat, b.lon)
        if span <= 2 * LEAVE_TIME or moved / span > 0.5:
            f = (t - a.t).total_seconds() / span if span > 0 else 0.0
        else:
            left = b.t - timedelta(seconds=LEAVE_TIME)
            f = 0.0 if t <= left else (t - left).total_seconds() / LEAVE_TIME
        f = min(1.0, max(0.0, f))
        return a.lat + (b.lat - a.lat) * f, a.lon + (b.lon - a.lon) * f
    near = min((q for q in (a, b) if q is not None), key=lambda q: abs((q.t - t).total_seconds()))
    if abs((near.t - t).total_seconds()) <= PHOTO_MAX_GAP:
        return near.lat, near.lon
    return None


def _xml(s):
    return (str(s).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
            .replace('"', "&quot;"))


def _utc(t):
    return t.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _iso_local(t):
    return local_time(t).isoformat(timespec="seconds")


_LINE_STYLES = [
    '<Style id="track"><LineStyle><color>ff0000ff</color><width>4</width></LineStyle></Style>',
    '<Style id="fix"><IconStyle><scale>0.6</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/placemark_circle.png</href></Icon></IconStyle><LabelStyle><scale>0</scale></LabelStyle></Style>',
]
_PHOTO_STYLES = [
    '<Style id="wtPhoto"><IconStyle><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/camera.png</href></Icon></IconStyle></Style>',
    '<Style id="wtPhotoByTime"><IconStyle><color>ff00ccff</color><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/camera.png</href></Icon></IconStyle></Style>',
    '<Style id="wtVideo"><IconStyle><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/movies.png</href></Icon></IconStyle></Style>',
    '<Style id="wtVideoByTime"><IconStyle><color>ff00ccff</color><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/movies.png</href></Icon></IconStyle></Style>',
]


def line_kml(title, folder, pts, photos=()):
    """KML text in the layout of a Waytrace recording's KML: a red line (broken at
    long, far gaps) through every point and photo in time order, then a folder of
    the points and photos. A photo is placed at its own location, or by its time
    on the line if it has none (yellow icon). Photos on other days than the
    points', or without a location and far in time from any point, are left out.
    Returns (text, photos placed, photos without a place)."""
    if not pts:
        raise ValueError("No points to draw.")
    starts = set(line_pieces(pts))
    piece_of, n = [], -1
    for i in range(len(pts)):
        n += i in starts
        piece_of.append(n)
    days = (local_date(pts[0].t), local_date(pts[-1].t))
    multi_day = days[0] != days[1]

    def clock(t):
        return local_time(t).strftime("%Y-%m-%d %H:%M:%S" if multi_day else "%H:%M:%S")

    # A photo stamped only in UTC (from the GPS clock) shows in the local time of the
    # point nearest to it, like the points themselves.
    ptimes = [p.t for p in pts]

    def localized(ph):
        if ph.t.utcoffset() != timedelta(0):
            return ph
        i = bisect.bisect_left(ptimes, ph.t)
        near = min((pts[j] for j in (i - 1, i) if 0 <= j < len(pts)), key=lambda q: abs(q.t - ph.t))
        if near.t.utcoffset() not in (None, timedelta(0)) and abs(near.t - ph.t) <= timedelta(hours=12):
            return ph._replace(t=ph.t.astimezone(near.t.tzinfo))
        return ph

    # Each photo's gap in the line (between pts[slot-1] and pts[slot]): where it fits
    # best for a photo with a location (photo_slot), its place in time for one placed
    # by time. Photos keep their own order (their clocks agree with each other).
    times = ptimes
    markers, unplaced, last_slot = [], 0, 0
    for ph in sorted((localized(p) for p in photos if p.t is not None), key=lambda p: p.t):
        if not days[0] <= local_date(ph.t) <= days[1]:
            continue
        if ph.lat is not None:
            slot = max(last_slot, photo_slot(pts, ph))
            markers.append((ph, ph.lat, ph.lon, "photo", slot))
        else:
            spot = place_photo(ph.t, pts, piece_of)
            if not spot:
                unplaced += 1
                continue
            slot = max(last_slot, bisect.bisect_right(times, ph.t))
            markers.append((ph, spot[0], spot[1], "line", slot))
        last_slot = slot

    # The line: the points in time order, each photo in its gap; a photo joins the
    # piece of the point before it (or after it, at the start).
    verts = [(k, 0, k, p.lat, p.lon, piece_of[k]) for k, p in enumerate(pts)]
    for k, (ph, lat, lon, _, slot) in enumerate(markers):
        verts.append((slot - 0.5, 1, k, lat, lon, piece_of[max(0, slot - 1)]))
    verts.sort(key=lambda v: (v[0], v[1], v[2]))
    lines = defaultdict(list)
    for v in verts:
        lines[v[5]].append(f"{v[4]:.7f},{v[3]:.7f}")

    x = ['<?xml version="1.0" encoding="UTF-8"?>', '<kml xmlns="http://www.opengis.net/kml/2.2">',
         "<Document>", f"<name>{_xml(title)}</name>"] + _LINE_STYLES + (_PHOTO_STYLES if markers else [])
    x += ["<Folder>", f"<name>{_xml(folder)}</name>"]
    drawn = [lines[k] for k in sorted(lines) if len(lines[k]) >= 2]
    if drawn:
        x += ["<Placemark>", "<name>Track</name>",
              f"<TimeSpan><begin>{_utc(pts[0].t)}</begin><end>{_utc(pts[-1].t)}</end></TimeSpan>",
              "<styleUrl>#track</styleUrl>", "<MultiGeometry>"]
        for coords in drawn:
            x += ["<LineString><tessellate>1</tessellate><coordinates>", " ".join(coords),
                  "</coordinates></LineString>"]
        x += ["</MultiGeometry>", "</Placemark>"]

    items = []
    for k, p in enumerate(pts):
        data = [("time_local", _iso_local(p.t)), ("time_utc", _utc(p.t)),
                ("latitude", f"{p.lat:.7f}"), ("longitude", f"{p.lon:.7f}")]
        if p.acc is not None:
            data.append(("horizontal_accuracy_m", f"{p.acc:.1f}"))
        if p.mode:
            data.append(("activity", str(p.mode)))
        s = (f"<Placemark><name>{clock(p.t)}</name><TimeStamp><when>{_utc(p.t)}</when></TimeStamp>"
             "<styleUrl>#fix</styleUrl><ExtendedData>"
             + "".join(f'<Data name="{a}"><value>{_xml(b)}</value></Data>' for a, b in data)
             + f"</ExtendedData><Point><coordinates>{p.lon:.7f},{p.lat:.7f}</coordinates></Point></Placemark>")
        items.append((k, 0, k, s))
    for k, (ph, lat, lon, source, slot) in enumerate(markers):
        before, after = (pts[slot - 1] if slot > 0 else None), (pts[slot] if slot < len(pts) else None)
        kind = "video" if ph.video else "photo"
        how = (f"location from the {kind}" if source == "photo"
               else f"no location in the {kind}, so placed on the line by time")
        desc = f"Taken {clock(ph.t)}, {how}."
        if before and after:
            desc += f" Between the points at {clock(before.t)} and {clock(after.t)}."
        elif before:
            desc += f" After the last point ({clock(before.t)})."
        elif after:
            desc += f" Before the first point ({clock(after.t)})."
        data = [("file_name", ph.name), ("time_local", _iso_local(ph.t)), ("time_utc", _utc(ph.t)),
                ("location_source", source), ("latitude", f"{lat:.7f}"), ("longitude", f"{lon:.7f}")]
        if ph.alt is not None:
            data.append(("altitude_m", f"{ph.alt:.1f}"))
        if before:
            data.append(("point_before_time", _iso_local(before.t)))
        if after:
            data.append(("point_after_time", _iso_local(after.t)))
        style = "wt" + ("Video" if ph.video else "Photo") + ("" if source == "photo" else "ByTime")
        s = (f"<Placemark><name>{_xml(ph.name)}</name><description>{_xml(desc)}</description>"
             f"<TimeStamp><when>{_utc(ph.t)}</when></TimeStamp><styleUrl>#{style}</styleUrl><ExtendedData>"
             + "".join(f'<Data name="{a}"><value>{_xml(b)}</value></Data>' for a, b in data)
             + f"</ExtendedData><Point><coordinates>{lon:.7f},{lat:.7f}</coordinates></Point></Placemark>")
        items.append((slot - 0.5, 1, k, s))
    items.sort(key=lambda it: (it[0], it[1], it[2]))
    n_ph = len(markers)
    x += ["<Folder>", f"<name>Points and photos ({n_ph} photo{'' if n_ph == 1 else 's'})</name>"
          if n_ph else "<name>Points</name>"]
    x += [it[3] for it in items]
    x += ["</Folder>", "</Folder>", "</Document>", "</kml>"]
    return "\n".join(x) + "\n", n_ph, unplaced


CELL_DEG = 0.005                      # ~550 m north-south, ~430-500 m east-west in the US
_RADIUS_STEPS = (150.0, 300.0, 600.0)


def _corridor_radius(gap_m):
    """How far from the straight line between two points the real road may
    run: wider when points are far apart."""
    want = 120.0 + 0.3 * gap_m
    return next((r for r in _RADIUS_STEPS if r >= want), _RADIUS_STEPS[-1])


def trip_cells(trip):
    """Grid cells (row, col) of CELL_DEG degrees covering a trip's corridor."""
    cells = set()
    pts = trip.points
    if len(pts) == 1:
        pts = pts * 2
    for a, b in zip(pts, pts[1:]):
        cells |= corridor_cells(a, b, _corridor_radius(haversine(a.lat, a.lon, b.lat, b.lon)))
    return cells


def corridor_cells(a, b, r):
    """The grid cells within r metres of the straight line between two points."""
    cells = set()
    n = max(1, int(haversine(a.lat, a.lon, b.lat, b.lon) / 100.0))
    for k in range(n + 1):
        lat = a.lat + (b.lat - a.lat) * k / n
        lon = a.lon + (b.lon - a.lon) * k / n
        dlat = r / 111320.0
        dlon = r / (111320.0 * max(0.2, math.cos(math.radians(lat))))
        for row in range(math.floor((lat - dlat) / CELL_DEG), math.floor((lat + dlat) / CELL_DEG) + 1):
            for col in range(math.floor((lon - dlon) / CELL_DEG), math.floor((lon + dlon) / CELL_DEG) + 1):
                cells.add((row, col))
    return cells


def cells_to_boxes(cells):
    """Merge cells into (south, west, north, east) boxes, one per run of
    neighbouring cells in a row."""
    rows = defaultdict(list)
    for r, c in cells:
        rows[r].append(c)
    boxes = []
    for r in sorted(rows):
        cols = sorted(rows[r])
        start = prev = cols[0]
        for c in cols[1:] + [None]:
            if c is not None and c == prev + 1:
                prev = c
                continue
            boxes.append((round(r * CELL_DEG, 6), round(start * CELL_DEG, 6),
                          round((r + 1) * CELL_DEG, 6), round((prev + 1) * CELL_DEG, 6)))
            if c is not None:
                start = prev = c
    return boxes


def point_cell(lat, lon):
    return (math.floor(lat / CELL_DEG), math.floor(lon / CELL_DEG))


def line_cells(coords, step_m=100.0):
    """Grid cells a polyline of (lat, lon) points passes through (sampled
    every ~step_m, so a long straight segment still marks each cell)."""
    cells = set()
    for a, b in zip(coords, coords[1:]):
        n = max(1, int(haversine(a[0], a[1], b[0], b[1]) / step_m))
        for k in range(n + 1):
            cells.add(point_cell(a[0] + (b[0] - a[0]) * k / n, a[1] + (b[1] - a[1]) * k / n))
    if len(coords) == 1:
        cells.add(point_cell(*coords[0]))
    return cells


def dilate_cells(cells, steps=1):
    out = set(cells)
    for _ in range(steps):
        out |= {(r + dr, c + dc) for r, c in out for dr in (-1, 0, 1) for dc in (-1, 0, 1)}
    return out


def box_area_km2(box):
    s, w, n, e = box
    return (n - s) * 111.32 * (e - w) * 111.32 * math.cos(math.radians((n + s) / 2))


MAX_REQUEST_KM2 = 80.0                # most map area asked of Overpass in one request


def batch_boxes(boxes, max_km2=MAX_REQUEST_KM2):
    """Split boxes into requests of at most ~max_km2 each."""
    batches, cur, area = [], [], 0.0
    for b in boxes:
        a = box_area_km2(b)
        if cur and area + a > max_km2:
            batches.append(cur)
            cur, area = [], 0.0
        cur.append(b)
        area += a
    if cur:
        batches.append(cur)
    return batches


def group_trips(trips, max_km=60.0, max_jump_km=100.0):
    """Group consecutive trips so each group needs one road download."""
    groups, cur, km = [], [], 0.0
    for t in trips:
        tk = trip_length_km(t)
        jump = 0.0
        if cur:
            a, b = cur[-1].points[-1], t.points[0]
            jump = haversine(a.lat, a.lon, b.lat, b.lon) / 1000.0
        if cur and (km + tk > max_km or jump > max_jump_km):
            groups.append(cur)
            cur, km = [], 0.0
        cur.append(t)
        km += tk
    if cur:
        groups.append(cur)
    return groups


def utm_epsg(lons):
    lon = sum(lons) / len(lons)
    return f"EPSG:{32600 + int((lon + 180) / 6) + 1}"


# ===========================================================================
# Road network + HMM map matching
# ===========================================================================

def parse_overpass_network(data):
    """Overpass JSON ('out body; >; out skel') -> (ways, nodes). A station is kept as a way of
    its one node, with the node's id made negative."""
    nodes, ways = {}, []
    for el in data.get("elements", []):
        if el.get("type") == "node":
            nodes[el["id"]] = (el["lat"], el["lon"])
            if "railway" in el.get("tags", {}):
                ways.append({"id": -el["id"], "tags": el["tags"], "nodes": [el["id"]]})
        elif el.get("type") == "way":
            ways.append({"id": el["id"], "tags": el.get("tags", {}), "nodes": el.get("nodes", [])})
    return ways, nodes


def _query_tree(tree, geoms, geom):
    hits = tree.query(geom)
    if len(hits) and not isinstance(hits[0], (int,)) and hasattr(hits[0], "geom_type"):
        ids = {id(g): i for i, g in enumerate(geoms)}          # Shapely 1.8
        return [ids[id(g)] for g in hits]
    return [int(i) for i in hits]


class RoadNetwork:
    """Directed road graph for one kind of trip, in a projected CRS (meters)."""

    def __init__(self, ways, nodes, category, epsg):
        self.category = category
        self.epsg = epsg
        allowed = set(NETWORK_TYPES.get(category, NETWORK_TYPES["other"]))
        tf = Transformer.from_crs("EPSG:4326", epsg, always_xy=True)
        self.xy = {}
        self.edges = []                     # eid -> (u, v, way_id, length, fwd cost x, bwd cost x)
        self.adj = defaultdict(list)        # node -> [(nbr, cost, eid)]
        self.nbrs = defaultdict(set)        # node -> {(nbr, way_id)}
        self.way_tags = {}
        for w in ways:
            tags = w.get("tags", {})
            hw = "railway:" + tags.get("railway", "") if category == "train" else tags.get("highway")
            if hw not in allowed:
                continue
            ns = [n for n in w["nodes"] if n in nodes]
            if len(ns) < 2:
                continue
            self.way_tags[w["id"]] = tags
            ffac, bfac = self._cost_factors(tags, hw)
            for a, b in zip(ns, ns[1:]):
                if a == b:
                    continue
                for n in (a, b):
                    if n not in self.xy:
                        lat, lon = nodes[n]
                        self.xy[n] = tf.transform(lon, lat)
                (x1, y1), (x2, y2) = self.xy[a], self.xy[b]
                length = math.hypot(x2 - x1, y2 - y1)
                if length == 0:
                    continue
                eid = len(self.edges)
                self.edges.append((a, b, w["id"], length, ffac, bfac))
                self.adj[a].append((b, length * ffac, eid))
                self.adj[b].append((a, length * bfac, eid))
                self.nbrs[a].add((b, w["id"]))
                self.nbrs[b].add((a, w["id"]))
        self.segments = [LineString([self.xy[e[0]], self.xy[e[1]]]) for e in self.edges]
        self.tree = STRtree(self.segments) if self.segments else None

    def _cost_factors(self, tags, hw):
        """Cost multipliers for (forward, backward) travel along a way.
        Going against a one-way street is allowed but expensive, so a bad
        one-way tag or a mislabelled trip can't derail the whole match
        (match_trip's `rescue` covers stretches where the expense alone
        would rule it out)."""
        if self.category == "train":
            return self._rail_factors(tags)
        base = 1.5 if self.category == "other" and hw in _PED_TYPES else 1.0
        if self.category in ("drive", "other"):
            base *= ROAD_CLASS_COST.get(hw, 1.0)
        if self.category == "walk":
            return base, base
        if self.category == "bike" and str(tags.get("oneway:bicycle", "")).lower() == "no":
            return base, base
        ow = str(tags.get("oneway", "")).lower()
        if ow in ("yes", "true", "1"):
            fwd, bwd = True, False
        elif ow in ("-1", "reverse"):
            fwd, bwd = False, True
        elif ow == "no":
            fwd, bwd = True, True
        elif tags.get("junction") in ("roundabout", "circular") or hw == "motorway":
            fwd, bwd = True, False
        else:
            fwd, bwd = True, True
        wrong = 3.0 if self.category == "other" else 5.0
        return base * (1 if fwd else wrong), base * (1 if bwd else wrong)

    @staticmethod
    def _rail_factors(tags):
        """Trains nearly always run on their own direction's track, and not through yards.
        (Where the map doesn't say which way a track is used, see road_trains.keep_right.)"""
        base = {"crossover": 2.0, "siding": 3.0, "spur": 5.0, "yard": 5.0}.get(tags.get("service"), 1.0)
        way = tags.get("railway:preferred_direction") or {"yes": "forward", "-1": "backward"}.get(tags.get("oneway"))
        # The other track is a few metres away, too close for GPS to tell, so a small preference
        # is enough; trains do run on the wrong track now and then. ("?": road_trains.keep_right)
        against = {"forward": (1.0, 1.6), "backward": (1.6, 1.0),
                   "forward?": (1.0, 1.3), "backward?": (1.3, 1.0)}.get(way, (1.1, 1.1))
        return base * against[0], base * against[1]

    # -- candidates
    def candidates(self, x, y, radius, k=5):
        if self.tree is None:
            return []
        p = Point(x, y)
        best = {}
        for i in _query_tree(self.tree, self.segments, p.buffer(radius)):
            seg = self.segments[i]
            d = seg.distance(p)
            if d > radius:
                continue
            wid = self.edges[i][2]
            if wid not in best or d < best[wid][0]:
                best[wid] = (d, i)
        out = []
        for d, i in sorted(best.values())[:k]:
            seg = self.segments[i]
            s = seg.project(Point(x, y))
            q = seg.interpolate(s)
            out.append(Candidate(i, s, d, q.x, q.y))
        return out

    # -- routing
    def _sources(self, c):
        u, v, _, length, fwd, bwd = self.edges[c.eid]
        src = {}
        src[v] = (length - c.s) * fwd
        src[u] = min(src.get(u, math.inf), c.s * bwd)
        return src

    def _source_lengths(self, c):
        """_sources in plain meters, without the cost factors."""
        u, v, _, length, _, _ = self.edges[c.eid]
        return {v: length - c.s, u: c.s}

    def _dijkstra(self, sources, cutoff, targets=None, meters=None):
        """Cheapest costs from `sources`, up to `cutoff`. With `meters` (the
        sources' plain distances, filled in for every node reached) the cutoff
        is the distance travelled instead of its cost."""
        dist = dict(sources)
        pred = {n: None for n in sources}
        heap = [(d, n) for n, d in sources.items()]
        heapq.heapify(heap)
        remaining = set(targets) if targets else None
        done = set()
        while heap:
            d, n = heapq.heappop(heap)
            if n in done or d > dist.get(n, math.inf):
                continue
            done.add(n)
            if remaining is not None:
                remaining.discard(n)
                if not remaining:
                    break
            if meters is None and d > cutoff:
                break
            for m, cost, eid in self.adj.get(n, ()):
                nd = d + cost
                far = nd if meters is None else meters[n] + self.edges[eid][3]
                if far <= cutoff and nd < dist.get(m, math.inf):
                    dist[m] = nd
                    if meters is not None:
                        meters[m] = far
                    pred[m] = (n, eid)
                    heapq.heappush(heap, (nd, m))
        return dist, pred

    def _arrivals(self, a, c, dist):
        """Cheapest way to reach candidate c: (cost, entry node or None, direct)."""
        best = (math.inf, None)
        if c.eid == a.eid:
            _, _, _, _, fwd, bwd = self.edges[a.eid]
            if c.s >= a.s:
                best = min(best, ((c.s - a.s) * fwd, "direct"), key=lambda z: z[0])
            else:
                best = min(best, ((a.s - c.s) * bwd, "direct"), key=lambda z: z[0])
        cu, cv, _, cl, cf, cb = self.edges[c.eid]
        if cu in dist:
            best = min(best, (dist[cu] + c.s * cf, cu), key=lambda z: z[0])
        if cv in dist:
            best = min(best, (dist[cv] + (cl - c.s) * cb, cv), key=lambda z: z[0])
        return best

    def route_costs(self, a, cands, cutoff):
        targets = set()
        for c in cands:
            targets.add(self.edges[c.eid][0])
            targets.add(self.edges[c.eid][1])
        dist, _ = self._dijkstra(self._sources(a), cutoff, targets)
        return [self._arrivals(a, c, dist)[0] for c in cands]

    def route_costs_by_distance(self, a, cands, cutoff):
        """[(cost, meters)] like route_costs, but only the distance travelled
        is limited, however much it costs (against a one-way street, say)."""
        targets = {n for c in cands for n in self.edges[c.eid][:2]}
        meters = self._source_lengths(a)
        dist, _ = self._dijkstra(self._sources(a), cutoff, targets, meters)
        out = []
        for c in cands:
            cost, entry = self._arrivals(a, c, dist)
            if entry is None:
                far = math.inf
            elif entry == "direct":
                far = abs(c.s - a.s)
            else:
                u, _, _, length, _, _ = self.edges[c.eid]
                far = meters[entry] + (c.s if entry == u else length - c.s)
            out.append((cost, far) if far <= cutoff else (math.inf, math.inf))
        return out

    def route_path(self, a, b, cutoff):
        """Straight pieces [(way_id, (x1,y1), (x2,y2))] from a to b, plus the
        graph nodes passed through."""
        ends = {self.edges[b.eid][0], self.edges[b.eid][1]}
        dist, pred = self._dijkstra(self._sources(a), cutoff, ends)
        cost, entry = self._arrivals(a, b, dist)
        if cost == math.inf:                    # too expensive, but maybe not too far
            dist, pred = self._dijkstra(self._sources(a), cutoff, ends, self._source_lengths(a))
            cost, entry = self._arrivals(a, b, dist)
        if cost == math.inf:
            return None, []
        wa, wb = self.edges[a.eid][2], self.edges[b.eid][2]
        if entry == "direct":
            return [(wa, (a.x, a.y), (b.x, b.y))], []
        chain = []
        n = entry
        while pred.get(n) is not None:
            prev, eid = pred[n]
            chain.append((prev, n, eid))
            n = prev
        chain.reverse()
        start = n                                       # where we left a's edge
        pieces = [(wa, (a.x, a.y), self.xy[start])]
        for p, q, eid in chain:
            pieces.append((self.edges[eid][2], self.xy[p], self.xy[q]))
        pieces.append((wb, self.xy[entry], (b.x, b.y)))
        nodes = [start] + [q for _, q, _ in chain]
        return pieces, nodes

    # -- junctions
    def junction_nodes(self, nodes, used_ways):
        """Nodes along the path where 3+ road directions meet."""
        out = []
        for n in set(nodes):
            ways = {w for _, w in self.nbrs.get(n, ())
                    if w in used_ways or self.way_tags[w].get("highway") not in MINOR_TYPES}
            if len(ways) < 2:
                continue
            dirs = {m for m, w in self.nbrs[n] if w in ways}
            if len(dirs) >= 3:
                out.append((n, sorted(ways)))
        return out


def match_trip(net, trip, log=print):
    """Map-match one Trip on `net`. Returns MatchResult with
    lines: [(LineString, tags)] in net.epsg."""
    tf = Transformer.from_crs("EPSG:4326", net.epsg, always_xy=True)
    obs = []
    for p in trip.points:
        x, y = tf.transform(p.lon, p.lat)
        sigma = min(50.0, max(8.0, p.acc if p.acc else NO_ACC_SIGMA))
        obs.append((x, y, p.t, sigma))

    vmax = _VMAX.get(trip.category, 60.0)
    chains, layers = [], []          # layers: [(cands, scores, back)]
    skipped = 0

    def finish():
        if not layers:
            return
        cands, scores, _ = layers[-1]
        j = max(range(len(scores)), key=lambda k: scores[k])
        seq = []
        for li in range(len(layers) - 1, -1, -1):
            cands_l, _, back_l = layers[li]
            seq.append(cands_l[j])
            j = back_l[j] if back_l is not None else 0
        seq.reverse()
        chains.append(seq)

    def step(prev, xy, t, cands, emis, by_distance=False):
        """Scores for a point following layers[-1], or None if it can't be
        reached. Normally a route's cost has to be plausible; by_distance only
        asks that of the distance travelled."""
        (px, py), pt = prev
        gc = math.hypot(xy[0] - px, xy[1] - py)
        dt = (t - pt).total_seconds() if (t and pt) else None
        beta = 4.0 + 0.15 * gc
        cutoff = 2.5 * gc + 400.0
        new_scores = [-math.inf] * len(cands)
        back = [0] * len(cands)
        p_cands, p_scores, _ = layers[-1]
        for i, pc in enumerate(p_cands):
            if p_scores[i] == -math.inf:
                continue
            routes = (net.route_costs_by_distance(pc, cands, cutoff) if by_distance
                      else [(c, c) for c in net.route_costs(pc, cands, cutoff)])
            for j, (cost, far) in enumerate(routes):
                if cost == math.inf:
                    continue
                if dt and dt > 0 and far / dt > vmax * 1.5:
                    continue
                sc = p_scores[i] - abs(cost - gc) / beta + emis[j]
                if sc > new_scores[j]:
                    new_scores[j], back[j] = sc, i
        if all(s == -math.inf for s in new_scores):
            return None
        return cands, new_scores, back

    def rescue():
        """The points in `waiting` couldn't be reached at a plausible cost. If
        the last of them can be reached going no further than plausible, the
        trip really went that way (against a one-way tag that's wrong, or that
        doesn't apply to bikes): add them. False, with nothing changed, if not."""
        nonlocal prev, skipped
        kept, before, missed = len(layers), prev, 0
        for xy, t, cands, emis in waiting:
            layer = step(prev, xy, t, cands, emis, by_distance=True)
            if layer is None:
                missed += 1
                continue
            layers.append(layer)
            prev = (xy, t)
        if layer is None:
            del layers[kept:]
            prev = before
            return False
        skipped += missed
        return True

    prev = None                         # ((x, y), t) of the last point used
    waiting = []                        # points since then that couldn't be reached
    against = False                     # the last point needed a rescue
    for x, y, t, sigma in obs:
        radius = min(200.0, max(40.0, 4 * sigma))
        cands = net.candidates(x, y, radius) or net.candidates(x, y, radius * 2)
        if not cands:
            skipped += 1
            continue
        emis = [-0.5 * (c.d / sigma) ** 2 for c in cands]
        if not layers:
            layers.append((cands, emis, None))
            prev = ((x, y), t)
            continue
        layer = step(prev, (x, y), t, cands, emis)
        if layer is not None:
            skipped += len(waiting)             # stray points
            waiting, against = [], False
            layers.append(layer)
            prev = ((x, y), t)
            continue
        waiting.append(((x, y), t, cands, emis))
        if len(waiting) <= 2 and not against:   # probably a stray point
            continue
        against = rescue()
        if against:
            waiting = []
        elif len(waiting) > 2:
            skipped += len(waiting) - 1
            finish()
            layers = [(cands, emis, None)]
            prev, waiting = ((x, y), t), []
    # A trip of a few far-apart points has nothing else to go on.
    if waiting and not (len(layers) == 1 and rescue()):
        skipped += len(waiting)
    finish()

    lines, path_nodes, way_ids = [], [], set()
    for seq in chains:
        pieces = []
        for a, b in zip(seq, seq[1:]):
            gc = math.hypot(b.x - a.x, b.y - a.y)
            pcs, ns = net.route_path(a, b, 3.0 * gc + 1000.0)
            if pcs:
                pieces += pcs
                path_nodes += ns
        merged = _merge_pieces(pieces, net.way_tags, with_ids=True)
        # GPS noise at the very start/end of a stretch can poke a few meters
        # into a cross street; trim those stubs.
        while len(merged) > 1 and merged[0][0].length < END_STUB_M:
            merged.pop(0)
        while len(merged) > 1 and merged[-1][0].length < END_STUB_M:
            merged.pop()
        lines += [(line, tags) for line, tags, _ in merged]
        way_ids |= {wid for _, _, wid in merged}
    return MatchResult(lines, path_nodes, way_ids, len(obs) - skipped,
                       max(0, len(chains) - 1), skipped)


def _merge_pieces(pieces, way_tags, with_ids=False):
    """Join consecutive straight pieces of the same way into LineStrings."""
    lines, cur, cur_way = [], [], None

    def emit():
        if len(cur) >= 2:
            item = (LineString(cur), way_tags.get(cur_way, {}))
            lines.append(item + (cur_way,) if with_ids else item)

    for wid, p, q in pieces:
        if math.hypot(q[0] - p[0], q[1] - p[1]) < 0.01:
            continue
        if cur and wid == cur_way and math.hypot(cur[-1][0] - p[0], cur[-1][1] - p[1]) < 0.01:
            cur.append(q)
            continue
        emit()
        cur, cur_way = [p, q], wid
    emit()
    return lines
