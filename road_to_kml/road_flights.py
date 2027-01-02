#!/usr/bin/env python3
"""
road_flights.py
---------------
Companion module for road_to_kml.py: flights, from FlightAware.

  * --flight UA2311 --date 2026-12-22   downloads one flight's track
  * --track ... --flights               finds the flights in GPS history (a hop between two
                                        airports, faster than anything on the ground or with
                                        the phone off), works out which flight each one was,
                                        and downloads its track

Tracks come from FlightAware's AeroAPI with your own key (a free Personal key works, for
flights up to 10 days old). The key is read from the FLIGHTAWARE_API_KEY environment
variable, or from a file called flightaware_key.txt next to this script. It's only ever sent
to FlightAware, and never printed.

Each flight is saved as "IAH-DCA UAL2311 20250604.kml": one gx:Track with positions and no
times, laid out like the flights in the author's AIR.kmz.
"""
import json
import math
import os
import re
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import namedtuple
from datetime import date, datetime, timedelta, timezone

import road_airports
from road_tracks import haversine, mode_category

HERE = os.path.dirname(os.path.abspath(__file__))
API = "https://aeroapi.flightaware.com/aeroapi"
KEY_FILE = "flightaware_key.txt"
MAX_AGE = timedelta(days=10)         # how far back AeroAPI's (non-history) flights go

# Finding flights in GPS history
AIR_SPEED = 75.0                     # m/s (168 mph): faster than anything on the ground here
KEEP_SPEED = 30.0                    # m/s: still part of the take-off or landing
HOP_MIN_M = 80_000.0                 # a flight takes you at least this far
GAP_MIN_S = 20 * 60                  # a break in the points this long and HOP_MIN_M far may be one
LULL_S = 10 * 60                     # slow or repeated fixes in the air for up to this long are bridged
PART_MIN_M = 20_000.0                # part of a flight, where the points begin or end in the air, is at least this
WAIT_MIN_S, WAIT_MAX_S = 5 * 60, 6 * 3600   # no points at the airport for this long before or after a flight
AIRPORT_M = 8_000.0                  # you were at an airport if you were this close to it
AIRPORT_FAR_M = 40_000.0             # ...or, with points in the air, one of the nearest two this close
TIME_SLOP = timedelta(minutes=5)     # take-off can't be before the last point on the ground, give or take
CONNECT_S = 60 * 60                  # longer than a nonstop by this much may have been a connection
NONSTOP_MS, NONSTOP_S = 180.0, 30 * 60   # a slow nonstop: this fast, plus this long to climb and land
SOON_S = 20 * 60                     # this soon after take-off or before landing, flights to elsewhere look alike
FIT_M = 15_000.0                     # points in the air have to be this close to the flight's track
CLEAR_M = 500.0                      # ...and another flight's more than twice as far off, plus this
SAME_M = 1000.0                      # this close all along, it's the same plane: others keep a minute (miles) apart
WALK_SPEED = 2.5                     # m/s: faster than this at the airport is the plane taxiing
WALK_M = 150.0                       # walking this far says you're off the plane (or not on it yet)

AIRLINES = {                         # IATA -> ICAO, where people usually know the IATA code
    "UA": "UAL", "AA": "AAL", "DL": "DAL", "WN": "SWA", "NK": "NKS", "AS": "ASA", "B6": "JBU", "F9": "FFT",
    "G4": "AAY", "HA": "HAL", "SY": "SCX", "MX": "MXY", "XP": "VXP", "OO": "SKW", "YX": "RPA", "MQ": "ENY",
    "OH": "JIA", "9E": "EDV", "YV": "ASH", "ZW": "AWI", "G7": "GJS", "QX": "QXE", "PT": "PDT", "C5": "UCA",
    "AC": "ACA", "WS": "WJA", "TS": "TSC", "PD": "POE", "Y4": "VOI", "AM": "AMX", "VB": "VIV", "CM": "CMP",
    "AV": "AVA", "LA": "LAN", "BA": "BAW", "VS": "VIR", "AF": "AFR", "KL": "KLM", "LH": "DLH", "LX": "SWR",
    "OS": "AUA", "SN": "BEL", "IB": "IBE", "TP": "TAP", "EI": "EIN", "FI": "ICE", "SK": "SAS", "AY": "FIN",
    "AZ": "ITY", "TK": "THY", "U2": "EZY", "FR": "RYR", "W6": "WZZ", "EK": "UAE", "QR": "QTR", "EY": "ETD",
    "SV": "SVA", "ET": "ETH", "SQ": "SIA", "CX": "CPA", "NH": "ANA", "JL": "JAL", "KE": "KAL", "OZ": "AAR",
    "BR": "EVA", "CI": "CAL", "CA": "CCA", "MU": "CES", "CZ": "CSN", "QF": "QFA", "NZ": "ANZ", "AI": "AIC",
}

# start, end: the last and first points on the ground. A flight that these points only have a part of
# (they begin or end in the air) has no origins or no dests, and start or end is in the air then.
# still: when a position too rough to be a point last had you at the airport, after `start` (see seen_at_rest).
Hop = namedtuple("Hop", "start end air origins dests still", defaults=(None,))
Choice = namedtuple("Choice", "ident day origin dest text")
# What a hop was: the flight and its positions when it's certain, else the flights it could have been.
# `connection` says why it may have been two flights or more, with no point on the ground between them.
Found = namedtuple("Found", "flight track choices connection", defaults=("",))


class FlightError(Exception):
    """A lookup that didn't work, in words for the log."""


# ---------------------------------------------------------------------------
# AeroAPI
# ---------------------------------------------------------------------------

def api_key():
    k = os.environ.get("FLIGHTAWARE_API_KEY", "").strip()
    if k:
        return k
    try:
        with open(os.path.join(HERE, KEY_FILE), encoding="utf-8-sig") as fh:
            return fh.read().strip()
    except OSError:
        return ""


def _http_get(url, key):
    """(status, body bytes). Replaced in tests."""
    req = urllib.request.Request(url, headers={"x-apikey": key, "Accept": "application/json",
                                               "User-Agent": "Waytrace-road_to_kml/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


_sleep = time.sleep
_now = lambda: datetime.now(timezone.utc)                                    # noqa: E731


def _get(path, params, key, log=print):
    url = API + path + ("?" + urllib.parse.urlencode(params) if params else "")
    for attempt in range(3):
        try:
            status, body = _http_get(url, key)
        except OSError as e:
            raise FlightError(f"couldn't reach FlightAware ({getattr(e, 'reason', None) or e})")
        if status != 429:
            break
        if attempt < 2:                      # a Personal key allows 10 lookups a minute
            log("  FlightAware asks to slow down; waiting 30 s...")
            _sleep(30)
    try:
        data = json.loads(body.decode("utf-8"))
    except ValueError:
        data = {}
    if status == 200 and isinstance(data, dict):
        return data
    detail = str((data or {}).get("detail") or "").strip() if isinstance(data, dict) else ""
    if status == 401:
        raise FlightError("FlightAware didn't accept the AeroAPI key (or the key's plan doesn't include this)")
    if status == 429:
        raise FlightError("FlightAware's limit on lookups was reached; try again in a few minutes")
    raise FlightError(f"FlightAware answered HTTP {status}" + (f": {detail}" if detail else ""))


def _t(s):
    if not s:
        return None
    try:
        return datetime.fromisoformat(str(s).replace("Z", "+00:00"))
    except ValueError:
        return None


def _iso(t):
    return t.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _at(t, airport):
    """t as wall-clock time at an airport (this computer's zone if its own isn't known)."""
    name = (airport or {}).get("timezone")
    if name:
        try:
            from zoneinfo import ZoneInfo
            return t.astimezone(ZoneInfo(name))
        except Exception:                    # no time zone data on this computer (pip install tzdata)
            pass
    return t.astimezone()


def _codes(airport):
    a = airport or {}
    return {str(a[k]).upper() for k in ("code", "code_icao", "code_iata", "code_lid") if a.get(k)}


def _label(airport):
    a = airport or {}
    return a.get("code_iata") or a.get("code_lid") or a.get("code") or "unknown"


def _ident(f):
    return f.get("ident_icao") or f.get("ident") or "flight"


def _left(f):
    """When the flight left, as well as FlightAware knows."""
    return next((t for t in (_t(f.get(k)) for k in ("actual_out", "actual_off", "scheduled_out", "scheduled_off")) if t), None)


def _landed(f):
    return bool(f.get("actual_off") and f.get("actual_on")) and not f.get("cancelled")


def flight_day(f):
    """The date it left, where it left from."""
    t = _left(f)
    return _at(t, f.get("origin")).date() if t else None


def flight_name(f):
    """'IAH-DCA UAL2311 20250604'"""
    d = flight_day(f)
    return f"{_label(f.get('origin'))}-{_label(f.get('destination'))} {_ident(f)} {d:%Y%m%d}"


def _times(f):
    off, on = _t(f.get("actual_off")), _t(f.get("actual_on"))
    if not (off and on):
        return ""
    return f"{_at(off, f.get('origin')):%H:%M} to {_at(on, f.get('destination')):%H:%M}"


def _choice(f):
    return Choice(_ident(f), flight_day(f).isoformat(), _label(f.get("origin")), _label(f.get("destination")), _times(f))


def _log_choices(choices, log):
    for c in choices:
        log(f"    {c.origin}-{c.dest} {c.ident}  {c.text}  (--flight {c.ident} --date {c.day} --from {c.origin} --to {c.dest})")


def get_track(f, key, log=print):
    """The flight's positions, without taxiing."""
    data = _get(f"/flights/{urllib.parse.quote(f['fa_flight_id'], safe='')}/track", {}, key, log)
    pos = [p for p in data.get("positions") or [] if p.get("latitude") is not None and p.get("longitude") is not None]

    def taxiing(p):
        return p.get("update_type") == "X" and (p.get("groundspeed") or 0) < 50
    while pos and taxiing(pos[0]):
        pos.pop(0)
    while pos and taxiing(pos[-1]):
        pos.pop()
    if len(pos) < 2:
        raise FlightError(f"FlightAware has no track for {_ident(f)}")
    return pos


# ---------------------------------------------------------------------------
# KML, laid out like AIR.kmz
# ---------------------------------------------------------------------------

def _xml(s):
    return str(s).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def _deg(v):
    s = f"{float(v):.5f}".rstrip("0").rstrip(".")
    return "0" if s in ("-0", "") else s


def _style(sid):
    return [f'\t<Style id="{sid}">', "\t\t<IconStyle>", "\t\t\t<color>00ffffff</color>", "\t\t\t<Icon>",
            "\t\t\t</Icon>", "\t\t</IconStyle>", "\t\t<LabelStyle>", "\t\t\t<color>00ffffff</color>",
            "\t\t</LabelStyle>", "\t\t<LineStyle>", "\t\t\t<color>99ffffff</color>", "\t\t</LineStyle>", "\t</Style>"]


def flight_kml(name, positions):
    """One flight as a gx:Track of longitude, latitude, altitude (m), with no times."""
    x = ['<?xml version="1.0" encoding="UTF-8"?>',
         '<kml xmlns="http://www.opengis.net/kml/2.2" xmlns:gx="http://www.google.com/kml/ext/2.2" '
         'xmlns:kml="http://www.opengis.net/kml/2.2" xmlns:atom="http://www.w3.org/2005/Atom">',
         "<Document>", f"\t<name>{_xml(name)}.kml</name>"]
    x += _style("default0")
    x += ['\t<StyleMap id="default00">', "\t\t<Pair>", "\t\t\t<key>normal</key>", "\t\t\t<styleUrl>#default0</styleUrl>",
          "\t\t</Pair>", "\t\t<Pair>", "\t\t\t<key>highlight</key>", "\t\t\t<styleUrl>#hl</styleUrl>", "\t\t</Pair>",
          "\t</StyleMap>"]
    x += _style("hl")
    x += ["\t<Folder>", "\t\t<name>air</name>", "\t\t<open>1</open>", "\t\t<snippet></snippet>",
          "\t\t<description>get from flightaware</description>", "\t\t<Placemark>", f"\t\t\t<name>{_xml(name)}</name>",
          "\t\t\t<styleUrl>#default00</styleUrl>", "\t\t\t<gx:Track>", "\t\t\t\t<tessellate>1</tessellate>",
          "\t\t\t\t<altitudeMode>absolute</altitudeMode>"]
    for p in positions:
        alt = math.floor((p.get("altitude") or 0) * 30.48 + 0.5)          # hundreds of feet -> m
        x.append(f"\t\t\t\t<gx:coord>{_deg(p['longitude'])} {_deg(p['latitude'])} {alt}</gx:coord>")
    x += ["\t\t\t</gx:Track>", "\t\t</Placemark>", "\t</Folder>", "</Document>", "</kml>"]
    return "\n".join(x) + "\n"


# ---------------------------------------------------------------------------
# --flight: one flight by its number
# ---------------------------------------------------------------------------

def normal_ident(text):
    """'UA 2311', 'ua2311' -> 'UAL2311'; anything else in capitals, without spaces."""
    s = re.sub(r"[\s-]+", "", text or "").upper()
    m = re.fullmatch(r"([A-Z]{3}|[A-Z][A-Z0-9]|[0-9][A-Z])0*([1-9]\d{0,3}[A-Z]?)", s)
    if m:
        return AIRLINES.get(m[1], m[1]) + m[2]
    return s


def find_by_number(ident, day, origin, dest, key, log=print):
    """The one flight with this number that left on `day` (where it left from). Returns
    (flight, choices): choices when it flew several legs that day."""
    now = _now()
    first = datetime(day.year, day.month, day.day, tzinfo=timezone.utc)
    start, end = first - timedelta(hours=38), first + timedelta(hours=60)      # a day either side, for the message
    if first + timedelta(hours=36) <= now - MAX_AGE:
        raise FlightError(f"{day} is too long ago: FlightAware's Personal plan goes back 10 days. For an older "
                          "flight, save its KML from flightaware.com (View track log > Google Earth)")
    if first > now + timedelta(hours=14):
        raise FlightError(f"{day} hasn't happened yet")
    start, end = max(start, now - MAX_AGE + timedelta(minutes=5)), min(end, now + timedelta(days=2) - timedelta(minutes=5))
    data = _get(f"/flights/{urllib.parse.quote(ident, safe='')}", {"start": _iso(start), "end": _iso(end), "max_pages": 1}, key, log)
    flights = [f for f in data.get("flights") or [] if not f.get("cancelled")]
    if not flights:
        raise FlightError(f"FlightAware has no flight {ident} around {day}")

    def days(f):
        ts = [_t(f.get(k)) for k in ("actual_out", "actual_off", "scheduled_out", "scheduled_off")]
        return {_at(t, f.get("origin")).date() for t in ts if t}
    hits = [f for f in flights if day in days(f)
            and (not origin or origin.upper() in _codes(f.get("origin")))
            and (not dest or dest.upper() in _codes(f.get("destination")))]
    if not hits:
        seen = sorted({f"{_label(f.get('origin'))}-{_label(f.get('destination'))} on {flight_day(f)}" for f in flights if flight_day(f)})
        raise FlightError(f"FlightAware has no {ident} leaving on {day}" + (f" from {origin.upper()}" if origin else "")
                          + (f" to {dest.upper()}" if dest else "") + f" (it has {', '.join(seen)})")
    done = [f for f in hits if _landed(f)]
    if not done:
        raise FlightError(f"{ident} hasn't landed yet, as far as FlightAware knows; try again later")
    if len(done) > 1:
        return None, [_choice(f) for f in sorted(done, key=lambda f: f["actual_off"])]
    return done[0], []


# ---------------------------------------------------------------------------
# --flights: the flights in GPS history
# ---------------------------------------------------------------------------

def near_airports(lat, lon, far=False):
    """The airports you were at: every one within AIRPORT_M, else (`far`) the nearest two
    within AIRPORT_FAR_M. Nearest first, as (IATA, ICAO)."""
    near = []
    for iata, icao, la, lo in road_airports.AIRPORTS:
        if abs(la - lat) > 0.5:
            continue
        d = haversine(lat, lon, la, lo)
        if d <= AIRPORT_FAR_M:
            near.append((d, iata, icao))
    near.sort()
    at = [n for n in near if n[0] <= AIRPORT_M]
    return [(iata, icao) for _, iata, icao in (at or (near[:2] if far else []))]


def find_hops(points, eve=()):
    """The flights in these points: [Hop]. Each runs from the last point on the ground at one
    airport to the first at another. `eve` is the points from before these: a flight that took off
    then counts if it landed among `points`. Points that begin or end in the air (a recording
    cut at midnight) give the part of the flight they have."""
    since = min((p.t for p in points if p.t is not None), default=None)
    pts = sorted((p for p in [*eve, *points] if p.t is not None), key=lambda p: p.t)
    legs = []                                       # (metres, seconds, m/s) from pts[i] to pts[i + 1]
    for a, b in zip(pts, pts[1:]):
        m, s = haversine(a.lat, a.lon, b.lat, b.lon), (b.t - a.t).total_seconds()
        legs.append((m, s, m / s if s > 0 else 0.0))

    def air(i):
        m, s, v = legs[i]
        return v >= AIR_SPEED or (m >= HOP_MIN_M and s >= GAP_MIN_S)

    def climbing(i):                                 # one end of this leg is in the air for sure
        return legs[i][2] >= AIR_SPEED and legs[i][1] < GAP_MIN_S
    hops, i, done = [], 0, 0
    while i < len(legs):
        if not air(i):
            i += 1
            continue
        first = last = i
        while first > 0 and legs[first - 1][2] >= KEEP_SPEED and first - 1 >= done:
            first -= 1
        while True:
            j, lull = last + 1, 0.0
            while j < len(legs) and not air(j) and lull + legs[j][1] <= LULL_S:
                lull += legs[j][1]
                j += 1
            if j < len(legs) and air(j) and (lull == 0 or (
                    _still_going(legs[last + 1:j], legs[j]) and not _changing_planes(pts[last + 1:j + 1], legs[last + 1:j]))):
                last = j
                continue
            break
        end = last
        while last + 1 < len(legs) and legs[last + 1][2] >= KEEP_SPEED:
            last += 1
        flown = last > first
        first, last = (_ground(pts, first, -1, done, flown and climbing(i)),
                       _ground(pts, last + 1, 1, len(pts) - 1, flown and climbing(end)) - 1)
        done = i = last + 1
        a, b = pts[first], pts[last + 1]
        flown = last > first
        up = flown and _aloft(a, legs[first], (a.t - pts[0].t).total_seconds(), first == 0)
        down = flown and _aloft(b, legs[last], (pts[-1].t - b.t).total_seconds(), last + 1 == len(legs))
        far = HOP_MIN_M if up == down else PART_MIN_M
        if haversine(a.lat, a.lon, b.lat, b.lon) < far or b.t < since:
            continue
        # With the phone off all the way, only being right at both airports says it was a flight.
        origins = [] if up else near_airports(a.lat, a.lon, flown)
        dests = [] if down else near_airports(b.lat, b.lon, flown)
        if not (origins or up) or not (dests or down) or (origins and dests and origins[0] == dests[0]):
            continue
        hops.append(Hop(a, b, pts[first + 1:last + 1], origins, dests))
    return hops


def seen_at_rest(paths):
    """The rough positions (from wifi, mostly) that a Waytrace recording got while its GPS rested
    or had no signal, as (time, lat, lon): from the log beside a recording's CSV, or kept in the
    Records.json the app makes of it. They're too rough for the roads, but say where you still were."""
    seen = []
    for path in paths:
        stem, ext = os.path.splitext(path)
        try:
            if ext.lower() == ".csv":
                with open(stem + ".log.json", encoding="utf-8") as fh:
                    log = json.load(fh)
                spots = [s for r in (log.get("rests") or []) + (log.get("lost") or []) for s in r.get("seen") or []]
            elif ext.lower() == ".json":
                with open(path, encoding="utf-8") as fh:
                    text = fh.read()
                spots = json.loads(text)["waytraceSeen"] if '"waytraceSeen"' in text else []
            else:
                continue
            seen += [(datetime.fromtimestamp(float(s["time"]), timezone.utc), float(s["latitude"]), float(s["longitude"]))
                     for s in spots]
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
    return seen


def still_there(hops, seen):
    """The hops, with the last time you were seen at the airport before each (`still`)."""
    out = []
    for h in hops:
        until = h.air[0].t if h.air else h.end.t
        at = [t for t, lat, lon in seen if h.start.t < t < until
              and haversine(lat, lon, h.start.lat, h.start.lon) <= AIRPORT_M] if h.origins and h.dests else []
        out.append(h._replace(still=max(at)) if at else h)
    return out


def _ground(pts, i, step, end, sure):
    """The first point in the air can come long after the last one on the ground (the phone rested
    at the gate), which makes the way between them look too slow for a flight; the same after
    landing. If pts[i] is in the air, gives the next point that way (`step`) at an airport, or near
    one if pts[i] is near none, past any slow fixes in the air. Else i itself. If it isn't `sure`
    that pts[i] is in the air, only the point beside it will do, at an airport and after a wait."""
    if near_airports(pts[i].lat, pts[i].lon):
        return i
    if not sure:
        k = i + step
        return k if i != end and WAIT_MIN_S <= abs((pts[k].t - pts[i].t).total_seconds()) <= WAIT_MAX_S \
            and near_airports(pts[k].lat, pts[k].lon) else i
    far = not near_airports(pts[i].lat, pts[i].lon, True)
    k = i
    while k != end:
        k += step
        if abs((pts[k].t - pts[k - step].t).total_seconds()) > WAIT_MAX_S:
            return i
        if near_airports(pts[k].lat, pts[k].lon, far):
            return k
        if abs((pts[k].t - pts[i].t).total_seconds()) > LULL_S:
            return i
    return i


def _aloft(p, leg, left, edge):
    """Is p, where the fast part of the points begins or ends, still in the air? Only near the
    very start or end of the points (`left` seconds from it), as you'd otherwise be on the ground
    there: `edge` says it's the first or last point, and `leg` is the leg beside it."""
    if edge and leg[2] >= AIR_SPEED and leg[1] < GAP_MIN_S:
        return True
    return left <= LULL_S and not near_airports(p.lat, p.lon)


def _still_going(lull, after):
    """Slow fixes between fast ones are the phone repeating itself in the air if the next
    fast leg makes up for them: that's faster than taking off again would look."""
    return sum(m for m, _, _ in lull) + after[0] >= AIR_SPEED * (sum(s for _, s, _ in lull) + after[1]) * 0.5


def _changing_planes(points, lull):
    """A few minutes of moving about at an airport between two fast legs is a layover, not the
    phone repeating itself in the air."""
    about = [k for k, (m, _, v) in enumerate(lull) if m > 0 and v < KEEP_SPEED]
    return len(about) >= 2 and all(near_airports(points[k].lat, points[k].lon) for k in about)


def _taxi(run):
    """The last of these points that was still on the plane. They lead away from the runway:
    run[0] is the last point before the take-off (then back in time) or the first after the
    landing. The plane is anything fast, or that the phone took for driving or cycling, up to
    the first WALK_M on foot. Going far from the airport first means we can't tell: run[0]."""
    last = since = 0
    vehicle = lambda p: mode_category(p.mode) in ("drive", "bike")        # noqa: E731
    for i in range(1, len(run)):
        a, b = run[i - 1], run[i]
        if haversine(run[0].lat, run[0].lon, b.lat, b.lon) > AIRPORT_M:
            return run[0]
        m, s = haversine(a.lat, a.lon, b.lat, b.lon), abs((b.t - a.t).total_seconds())
        if m > WALK_SPEED * s or vehicle(b):
            last = since = i
        elif vehicle(a):
            since = i
        elif haversine(run[since].lat, run[since].lon, b.lat, b.lon) >= WALK_M:
            break
    return run[last]


def without_air(points, hops, log=print):
    """The points, less those on the plane, in the air and taxiing (they could otherwise match
    the roads below, or the airport's own)."""
    if not any(h.air for h in hops):
        return points
    timed = sorted((p for p in points if p.t is not None), key=lambda p: p.t)
    spans = []
    for h in hops:
        a, b = h.start, h.end
        if h.air and h.origins:
            a = _taxi([a] + [p for p in reversed(timed) if p.t < a.t])
        if h.air and h.dests:
            b = _taxi([b] + [p for p in timed if p.t > b.t])
        # points that begin or end in the air: all of them up to there, or from there on
        spans.append((a.t if h.origins else None, b.t if h.dests else None))
    kept = [p for p in points if p.t is None
            or not any((a is None or a < p.t) and (b is None or p.t < b) for a, b in spans)]
    log(f"  Left out of the roads: {len(points) - len(kept)} point(s) from the flight, in the air and taxiing.")
    return kept


def distance_off(hop, flight, track):
    """How far the points recorded in the air are from this flight's track, in metres (the
    median), and whether they all fit it: every stretch of them, not only most. The distance
    is None if there's nothing to go on."""
    line = [(t, p["latitude"], p["longitude"]) for p in track for t in [_t(p.get("timestamp"))] if t]
    first, last = _t(flight["actual_off"]) - TIME_SLOP, _t(flight["actual_on"]) + TIME_SLOP

    def off(points, most):
        away = []
        for p in points[::max(1, len(points) // most)]:
            if not first <= p.t <= last:             # flying, and this flight wasn't
                away.append(math.inf)
                continue
            for (ta, la, lo), (tb, lb, lob) in zip(line, line[1:]):
                if ta <= p.t <= tb and (tb - ta) <= timedelta(minutes=5):
                    k = (p.t - ta) / (tb - ta) if tb > ta else 0.0
                    away.append(haversine(p.lat, p.lon, la + (lb - la) * k, lo + (lob - lo) * k))
                    break
        return sorted(away)[len(away) // 2] if away else None
    stretches = [[hop.air[0]]] if hop.air else []
    for a, b in zip(hop.air, hop.air[1:]):
        if (b.t - a.t).total_seconds() > LULL_S:
            stretches.append([])
        stretches[-1].append(b)
    return off(hop.air, 50), all((off(s, 15) or 0.0) <= FIT_M for s in stretches)


def nonstop_s(hop):
    """About how long a nonstop flight takes, on the slow side."""
    return NONSTOP_S + haversine(hop.start.lat, hop.start.lon, hop.end.lat, hop.end.lon) / NONSTOP_MS


def _one_end(hop, flight):
    """Were all the points in the air recorded just after take-off, or all just before landing?
    A flight to somewhere else that left (or landed) about then would fit them too."""
    off, on = _t(flight["actual_off"]), _t(flight["actual_on"])
    return (all((p.t - off).total_seconds() < SOON_S for p in hop.air)
            != all((on - p.t).total_seconds() < SOON_S for p in hop.air))


def identify(hop, key, log=print, have=lambda name: False):
    """Which flight a hop was, as a Found. The track is None if `have` says that flight is
    already saved."""
    now = _now()
    if hop.end.t <= now - MAX_AGE:
        raise FlightError("it was too long ago: FlightAware's Personal plan goes back 10 days. For an older flight, "
                          "save its KML from flightaware.com (View track log > Google Earth)")
    start = max(hop.start.t - timedelta(hours=6), now - MAX_AGE + timedelta(minutes=5))
    end = min(hop.end.t, now + timedelta(days=1))
    seen, flying = {}, []
    for _, o in hop.origins[:2]:
        for _, d in hop.dests[:2]:
            data = _get(f"/airports/{o}/flights/to/{d}",
                        {"connection": "nonstop", "start": _iso(start), "end": _iso(end), "max_pages": 2}, key, log)
            for item in data.get("flights") or []:
                segs = item.get("segments") or []
                if len(segs) != 1 or segs[0].get("cancelled"):
                    continue
                f = segs[0]
                off, on = _t(f.get("actual_off")), _t(f.get("actual_on"))
                if off and not on and off >= hop.start.t - TIME_SLOP:
                    flying.append(off)
                if off and on and off >= hop.start.t - TIME_SLOP and on <= hop.end.t + TIME_SLOP:
                    seen.setdefault(f["fa_flight_id"], f)
    # It can't have taken off while you were still seen at the airport. If that leaves none, something
    # is off: then it's for you to say.
    since, odd = hop.start.t, False
    if hop.still and seen:
        later = {i: f for i, f in seen.items() if _t(f["actual_off"]) >= hop.still - TIME_SLOP}
        if later:
            seen, since = later, hop.still
        elif any(off >= hop.still - TIME_SLOP for off in flying):
            seen = {}
        else:
            odd = True
    # the least time to spare first
    spare = lambda f: ((hop.end.t - since) - (_t(f["actual_on"]) - _t(f["actual_off"]))).total_seconds()   # noqa: E731
    found = sorted(seen.values(), key=lambda f: (spare(f), f["fa_flight_id"]))
    if not found:
        if flying:
            raise FlightError("FlightAware doesn't have its landing yet; run this again in a while")
        none = "FlightAware has no nonstop flight between those airports at that time"
        if (hop.end.t - hop.start.t).total_seconds() >= nonstop_s(hop) + CONNECT_S:
            return Found(None, None, [], none)
        raise FlightError(none + " (a private flight, or another airport nearby?)")
    could = lambda fs: [_choice(f) for f in sorted(fs, key=lambda f: (f["actual_off"], f["fa_flight_id"]))]   # noqa: E731
    if len(found) == 1 and have(flight_name(found[0])):
        return Found(found[0], None, [])
    # Two flights take at least CONNECT_S longer than one. So does one after a long wait without GPS.
    extra = int(spare(found[0]) // 60)
    longer = (f"it took {extra // 60} h {extra % 60} min longer than a nonstop flight" if spare(found[0]) >= CONNECT_S else "")
    if hop.air:
        # those that were flying when most of the points in the air were recorded
        flown = [f for f in found if 2 * sum(_t(f["actual_off"]) - TIME_SLOP <= p.t <= _t(f["actual_on"]) + TIME_SLOP
                                             for p in hop.air) >= len(hop.air)]
        close = []
        for f in flown[:4]:
            track = get_track(f, key, log)
            off, whole = distance_off(hop, f, track)
            if off is None and len(found) == 1 and not longer:
                off = 0.0
            if off is not None and off <= FIT_M:
                close.append((off, f, track, whole))
        close.sort(key=lambda c: c[0])
        # Flights a minute or two apart fly nearly the same path: the right one is far closer.
        if close and (len(close) == 1 or close[1][0] > 2 * close[0][0] + CLEAR_M):
            off, f, track, whole = close[0]
            if whole and (off <= SAME_M or not (longer and _one_end(hop, f))):
                return Found(f, track, [])
        if longer:
            left = [c[1] for c in close] + flown[4:]
            return Found(None, None, could(left), longer if left else "no nonstop flight between those airports fits these points")
        return Found(None, None, could(found))
    if len(found) == 1 and not longer and not odd:
        return Found(found[0], get_track(found[0], key, log), [])
    return Found(None, None, could(found), longer)
