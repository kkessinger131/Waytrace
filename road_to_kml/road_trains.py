#!/usr/bin/env python3
"""
road_trains.py
--------------
Companion module for road_to_kml.py: tells train rides from drives and walks in GPS history
(--track), so a ride is drawn on the tracks it used and not on the roads beside or above it.

A phone's own guess isn't enough: on a train it says "automotive", or "walking" when the last
steps were yours, and underground there's hardly a fix at all. So each stretch that wasn't on
foot, from where you stopped walking to where you walked again, is tried on OpenStreetMap's
railway tracks (subway, light rail, trains, trams...). It was a train if

  * one connected run of track fits its points,
  * it starts and ends at stations on that track, and
  * the track fits clearly better than any road: closer to the points out in the open, and in
    a tunnel wherever the fixes stop.

Nothing here downloads anything; road_to_kml.py hands over the map.
"""

import math
from collections import defaultdict, namedtuple

from shapely.geometry import LineString, Point
from shapely.strtree import STRtree

import road_tracks as rt

STATIONS = ("station", "halt", "stop", "tram_stop")
RAIL_TYPES = rt.NETWORK_TYPES["train"]

# Not on foot
WALK_SPEED = 2.2          # m/s: faster than this over LEG_M isn't walking...
RUN_SPEED = 6.0           # ...or running, when that's what the phone said
LEG_M = 200.0
BIKE_SPEED, BIKE_M = 13.0, 400.0    # faster than this (29 mph) for this far isn't cycling
BRIEF_S = 60.0            # a guess for less than this, amid another one, is a wrong one
WALK_M = 150.0            # walking this far ends a ride
WAIT_S = 20 * 60          # so does waiting this long
WAIT_M = 60.0             # within this is waiting

# Train or not
STATION_M = 400.0         # a ride starts and ends this close to a station
FIT_M = 30.0              # a point fits the track within this, or twice its accuracy if that's more
FIT_SHARE = 0.8           # this share of the points has to fit
MIN_RIDE_M = 400.0
CLEAR = 3.0               # how much better than the road the track has to do (log-odds)
PLATFORM_M = 150.0        # underground, a fix this close to a station can be from its platform
STOP_M, STOP_S, PASS_S = 80.0, 25.0, 14.0    # from this far before a station to this far after it, a
                          # train that stops takes at least STOP_S; at most PASS_S is driving by
GAP_S, GAP_M = 60.0, 300.0    # no fixes for this long while moving this far
DENSE_S = 30.0            # in files that have a fix this often while moving, a gap means something

# first, last: is there anything before, after it? dense: from a file with a fix every few
# seconds; known: the file itself says it was a train
Ride = namedtuple("Ride", "points first last dense known", defaults=(False,))
# points: the ride's own, on foot at the ends; trip: the same from station to station
TrainRide = namedtuple("TrainRide", "points trip result name start end")


# ===========================================================================
# Stretches that weren't on foot
# ===========================================================================

def _foot(p):
    """On foot or standing still, as far as the phone knows."""
    return rt.mode_category(p.mode) in ("walk", None) or str(p.mode).upper() == "STILL"


def _away(p):
    """On a plane, a boat or a train, says the file."""
    return rt.mode_category(p.mode) in ("skip", "train") and str(p.mode).upper() != "STILL"


def _seconds(a, b):
    """The most time there can have been between two points (Timeline's, the ones that don't say
    how accurate they are, are stamped to the minute)."""
    return max(0.0, (b.t - a.t).total_seconds()) + max(rt.time_slack(p) if p.acc is None else 0.0 for p in (a, b))


def _acc(p):
    return p.acc if p.acc is not None else rt.NO_ACC_SIGMA


def too_fast(pts):
    """For each leg (pts[i] to pts[i + 1]): was it faster than you go on foot? Judged over
    LEG_M at least, less the accuracy of the fixes at its ends."""
    n = len(pts) - 1
    step = [rt.haversine(a.lat, a.lon, b.lat, b.lon) for a, b in zip(pts, pts[1:])]
    fast = [False] * n
    for i in range(n):
        j = i + 1
        if step[i] < LEG_M:
            while j <= n and j - i <= 40 and rt.haversine(pts[i].lat, pts[i].lon, pts[j].lat, pts[j].lon) < LEG_M:
                if j == n or step[j] >= LEG_M:
                    j = n + 1
                    break
                j += 1
            if j > n or j - i > 40:
                continue
        a, b = pts[i], pts[j]
        m = rt.haversine(a.lat, a.lon, b.lat, b.lon) - _acc(a) - _acc(b)
        if m > _on_foot_speed(a, b) * _seconds(a, b):
            fast[i:j] = [True] * (j - i)
    # LEG_M can reach into the walk before or after: not the legs that were slow themselves
    # (but without fixes for a while, a slow one may have been a wait and then a ride)
    slow = [m <= _on_foot_speed(a, b) * _seconds(a, b) and not _gap(a, b) for m, a, b in zip(step, pts, pts[1:])]
    for order in (range(n), range(n - 1, -1, -1)):
        inside = False
        for i in order:
            if fast[i] and slow[i] and not inside:
                fast[i] = False
            inside = fast[i]
    return fast


def _on_foot_speed(a, b):
    return RUN_SPEED if any(str(p.mode or "").upper() == "RUNNING" for p in (a, b)) else WALK_SPEED


def _tracks(points):
    """The points with times, by file segment, in time order."""
    groups = defaultdict(list)
    for p in points:
        groups[p.seg].append(p)
    return [rt._drop_spikes(sorted(g, key=lambda p: p.t)) for g in groups.values()
            if len(g) >= 2 and all(p.t is not None for p in g)]


def _gap(a, b):
    """No fixes for a while, in which you moved."""
    return GAP_S <= (b.t - a.t).total_seconds() <= 2 * WAIT_S \
        and rt.haversine(a.lat, a.lon, b.lat, b.lon) - _acc(a) - _acc(b) >= GAP_M


def find_rides(points):
    """Every stretch that wasn't on foot, from the last point on foot to the first again. Where a
    file has a fix every few seconds, one with none at all (_gap) may be a ride underground."""
    rides = []
    for pts in _tracks(points):
        dense = is_dense(pts)
        fast = [f or (dense and _gap(a, b)) for f, a, b in zip(too_fast(pts), pts, pts[1:])]
        moving = [not (_away(a) or _away(b)) and (f or not (_foot(a) or _foot(b))) for f, a, b in zip(fast, pts, pts[1:])]
        i = 0
        while i < len(moving):
            if not moving[i]:
                i += 1
                continue
            last, walk = i, i + 1                          # the last leg riding; where a walk may have begun
            for j in range(i + 1, len(moving)):
                a, b = pts[walk], pts[j + 1]
                if _away(b) or (not moving[j] and (b.t - pts[last + 1].t).total_seconds() > WAIT_S):
                    break
                if moving[j] or not _foot(b):
                    last, walk = j, j + 1
                elif str(b.mode).upper() == "STILL":
                    walk = j + 1
                elif rt.haversine(a.lat, a.lon, b.lat, b.lon) >= WALK_M:
                    break
            rides.append(Ride(pts[i:last + 2], i > 0, last + 2 < len(pts), dense))
            i = last + 1
    return rides


def not_on_foot(points):
    """The points with the phone's guesses taken back where they can't be right, as a wrong one
    would cut a trip in two and leave out the way across the cut:
      * "cycling" too fast for a bike was driving;
      * "walking" too fast for that was whatever came before or after it, or else driving if it
        was fast enough, else unknown. The points where you got on and off count for both;
      * a guess that lasts only a moment, with the same thing before and after it, was that too."""
    out = []
    changed = False
    done = set()
    for pts in _tracks(points):
        done.add(pts[0].seg)
        new = _brief(_too_fast_on_foot(_too_fast_to_cycle(pts)))
        changed = changed or new is not pts
        out += new
    if not changed:
        return points
    return out + [p for p in points if p.seg not in done]


def _runs(pts, same):
    """[(i, j)]: the runs pts[i..j] for which same(p) stays the same, and is true."""
    runs, i = [], 0
    while i < len(pts):
        j = i
        while j + 1 < len(pts) and same(pts[j + 1]) == same(pts[i]):
            j += 1
        if same(pts[i]):
            runs.append((i, j))
        i = j + 1
    return runs


def _too_fast_to_cycle(pts):
    """A stretch with no walking in it that was mostly too fast for a bike was driving throughout;
    otherwise only the parts that were."""
    step = [rt.haversine(a.lat, a.lon, b.lat, b.lon) for a, b in zip(pts, pts[1:])]
    fast = [m > BIKE_SPEED * _seconds(a, b) for m, a, b in zip(step, pts, pts[1:])]
    bike = [rt.mode_category(p.mode) == "bike" for p in pts]
    out = pts
    for i, j in _runs(pts, lambda p: not (_foot(p) or _away(p))):
        if not any(bike[i:j + 1]):
            continue
        first, end = max(i - 1, 0), min(j + 1, len(pts) - 1)        # with the legs into it and out of it
        quick, k = [], first
        while k < end:
            n = k
            while n < end and fast[n]:
                n += 1
            if sum(step[k:n]) >= BIKE_M:
                quick.append((k, n))                                # pts[k..n]
            k = n + 1
        if quick and 2 * sum(sum(step[k:n]) for k, n in quick) >= sum(step[first:end]):
            quick = [(i, j)]
        for k, n in quick:
            for q in range(max(i, k), min(j, n) + 1):
                if bike[q]:
                    out = list(pts) if out is pts else out
                    out[q] = pts[q]._replace(mode="IN_VEHICLE")
    return out


def _too_fast_on_foot(pts):
    fast = too_fast(pts)
    wrong = [f and (_foot(a) or _foot(b)) and (a.mode or b.mode) is not None and not (_away(a) or _away(b))
             for f, a, b in zip(fast, pts, pts[1:])]
    if not any(wrong):
        return pts
    out, i = [], 0
    while i < len(pts):
        if i == len(wrong) or not wrong[i]:
            out.append(pts[i])
            i += 1
            continue
        j = i
        while j < len(wrong) and wrong[j]:
            j += 1
        a, b = pts[i], pts[j]                                       # the stretch is pts[i..j]
        near = [p.mode for p in (*pts[i:j + 1], pts[i - 1] if i else a, pts[j + 1] if j + 1 < len(pts) else b)
                if not _foot(p) and not _away(p)]
        speed = sum(rt.haversine(p.lat, p.lon, q.lat, q.lon) for p, q in zip(pts[i:j], pts[i + 1:j + 1])) / max(1.0, _seconds(a, b))
        mode = near[0] if near else "IN_VEHICLE" if speed >= 8.0 else "UNKNOWN_TRAVEL"
        if _foot(a):
            out.append(a)
        out += [p._replace(mode=mode, act=None) if _foot(p) else p for p in pts[i:j if not _foot(b) else j + 1]]
        i = j                                                       # pts[j] is on foot again, next round
    return out


def _brief(pts):
    out, kind = pts, [None if _foot(p) and str(p.mode).upper() == "STILL" else rt.mode_category(p.mode) for p in pts]
    known = [i for i, c in enumerate(kind) if c in ("drive", "bike", "walk", "other")]
    k = 0
    while k < len(known):
        before, n = known[k], k + 1
        while n < len(known) and kind[known[n]] != kind[before]:
            n += 1
        k += 1
        if n == k or n == len(known):
            continue                                                # the same again at once, or never
        inside = pts[before:known[n] + 1]
        if (inside[-1].t - inside[0].t).total_seconds() > BRIEF_S or any(_away(p) for p in inside) \
                or (kind[before] == "walk" and any(too_fast(inside))):
            continue
        out = list(pts) if out is pts else out
        for q in range(before + 1, known[n]):
            if kind[q]:
                out[q] = pts[q]._replace(mode=pts[before].mode, act=None)
        k = n
    return out


def end_cells(p):
    """Map cells to look for stations in, around where a ride starts or ends."""
    return rt.corridor_cells(p, p, STATION_M)


def gap_cells(ride):
    """Map cells to look for tracks in where a ride may have been underground: wide, as they
    needn't run anywhere near straight from one fix to the next."""
    cells = set()
    for a, b in zip(ride.points, ride.points[1:]):
        gap = rt.haversine(a.lat, a.lon, b.lat, b.lon)
        if GAP_M <= gap <= 40_000 and (ride.known or (ride.dense and _gap(a, b))):
            cells |= rt.corridor_cells(a, b, min(4000.0, max(1500.0, 0.5 * gap)))
    return cells


# ===========================================================================
# Was it a train?
# ===========================================================================

def _in_tunnel(tags):
    return tags.get("tunnel") not in (None, "no") or tags.get("covered") == "yes" or tags.get("location") == "underground"


def keep_right(ways, nodes, epsg):
    """Where the map doesn't say which way trains use a track, but there's another right beside
    it, on one side only: trains keep right, so that side is their left. Returns the ways, with
    a railway:preferred_direction of "forward?" or "backward?" where that says something."""
    tf = rt.Transformer.from_crs("EPSG:4326", epsg, always_xy=True)
    lines, owner = [], []
    for w in ways:
        if "railway:" + w["tags"].get("railway", "") not in RAIL_TYPES:
            continue
        xy = [tf.transform(nodes[n][1], nodes[n][0]) for n in w["nodes"] if n in nodes]
        for p, q in zip(xy, xy[1:]):
            if p != q:
                lines.append(LineString([p, q]))
                owner.append(w["id"])
    if not lines:
        return ways
    tree = STRtree(lines)
    side = defaultdict(lambda: [0, 0])                     # way -> samples with a track only left, only right
    for line, wid in zip(lines, owner):
        if line.length < 5:
            continue
        (x1, y1), (x2, y2) = line.coords
        ux, uy = (x2 - x1) / line.length, (y2 - y1) / line.length
        mid = Point((x1 + x2) / 2, (y1 + y2) / 2)
        left = right = False
        for k in rt._query_tree(tree, lines, mid.buffer(9.0)):
            if owner[k] == wid:
                continue
            (a1, b1), (a2, b2) = lines[k].coords
            n = lines[k].length
            if abs(((a2 - a1) * ux + (b2 - b1) * uy) / n) < 0.97 or not 2.0 <= lines[k].distance(mid) <= 9.0:
                continue
            across = ux * ((b1 + b2) / 2 - mid.y) - uy * ((a1 + a2) / 2 - mid.x)
            left, right = left or across > 0, right or across < 0
        if left != right:
            side[wid][0 if left else 1] += line.length
    out = []
    for w in ways:
        t = w["tags"]
        a, b = side.get(w["id"], (0, 0))
        if t.get("railway:preferred_direction") in (None, "both") and "oneway" not in t and max(a, b) > 2 * min(a, b):
            w = dict(w, tags=dict(t, **{"railway:preferred_direction": "forward?" if a > b else "backward?"}))
        out.append(w)
    return out


class Rails:
    """The tracks and stations around a ride."""

    def __init__(self, ways, nodes, epsg):
        self.net = rt.RoadNetwork(keep_right(ways, nodes, epsg), nodes, "train", epsg)
        self.tf = rt.Transformer.from_crs("EPSG:4326", epsg, always_xy=True)
        self.stations = [(nodes[w["nodes"][0]], w["tags"].get("name", "")) for w in ways
                         if w["tags"].get("railway") in STATIONS and len(w["nodes"]) == 1 and w["nodes"][0] in nodes]

    def near(self, p, within=STATION_M):
        """The stations this close to a point: the nearest one of each name, nearest first."""
        found = {}
        for (lat, lon), name in self.stations:
            d = rt.haversine(p.lat, p.lon, lat, lon)
            if d <= within and d < found.get(name, (math.inf,))[0]:
                found[name] = (d, lat, lon)
        return [(lat, lon, name) for name, (d, lat, lon) in sorted(found.items(), key=lambda f: (f[1][0], f[0]))]


def _match(net, category, points):
    return rt.match_trip(net, rt.Trip(category, rt._downsample(points, category)))


def _connected(res, tf, points):
    """Is this one run of track from the first point to the last?"""
    if not res.lines or res.breaks or res.skipped > max(1, len(points) // 5):
        return False
    ends = (points[0], res.lines[0][0].coords[0]), (points[-1], res.lines[-1][0].coords[-1])
    return all(math.dist(tf.transform(p.lon, p.lat), xy) <= STATION_M for p, xy in ends)


def _distances(res, tf, points):
    """For each point, how far it is from the matched way and which piece is nearest."""
    lines = [line for line, _ in res.lines]
    out = []
    for p in points:
        q = Point(*tf.transform(p.lon, p.lat))
        k = min(range(len(lines)), key=lambda i: lines[i].distance(q))
        out.append((lines[k].distance(q), k, lines[k].project(q)))
    return out


def as_train(ride, rails, roads, clear=CLEAR):
    """The TrainRide if a ride was on a train, else None. `roads` matches it to the roads, to
    compare with (called only if the tracks fit)."""
    pts = ride.points
    if not rails.net.segments or len(pts) < 2:
        return None
    # where it could have started and ended
    starts, ends = rails.near(pts[0]), rails.near(pts[-1])
    if (ride.first and not starts) or (ride.last and not ends):
        return None
    loose = [pts[0]._replace(acc=max(50.0, _acc(pts[0])))] + pts[1:-1] + [pts[-1]._replace(acc=max(50.0, _acc(pts[-1])))]
    res = _match(rails.net, "train", loose)
    if not _connected(res, rails.tf, loose):
        return None

    # from the station you got on at to the one you got off at
    def moved(k, options):
        nonlocal loose, res
        for lat, lon, name in options[:4]:
            at = loose[k]._replace(lat=lat, lon=lon, acc=30.0)
            trial = [at] + loose[1:] if k == 0 else loose[:-1] + [at]
            r = _match(rails.net, "train", trial)
            if _connected(r, rails.tf, trial):
                loose, res = trial, r
                return name
        return None
    start = moved(0, starts) if starts else ""
    end = moved(-1, ends) if ends else ""
    if start is None or end is None or sum(line.length for line, _ in res.lines) < MIN_RIDE_M:
        return None

    inner = pts[1:-1]
    rail = _distances(res, rails.tf, inner)
    near = sum(1 for p, (d, _, _) in zip(inner, rail) if d <= max(FIT_M, 2 * _acc(p)))
    if near < FIT_SHARE * len(inner):
        return None
    if not ride.known and _evidence(ride, res, rail, rails, roads) < clear:
        return None
    trip = rt.Trip("train", loose)
    return TrainRide(pts, trip, res, _line_name(res), start or "", end or "")


def find_trains(ride, rails, roads):
    """The TrainRides in a ride: the whole of it, or parts of it between waits at a station (a
    lift to the station, or a bus from it, with only a few steps between). What looks like a
    wait may be a car without GPS for a minute, so a part has to be twice as clear."""
    whole = as_train(ride, rails, roads)
    if whole or ride.known:
        return [whole] if whole else []
    pts, n = ride.points, len(ride.points)
    waits = []                                             # (seconds within WAIT_M of here, index)
    k = 1
    while k < n - 1:
        j = k + 1
        while j < n - 1 and rt.haversine(pts[k].lat, pts[k].lon, pts[j].lat, pts[j].lon) < WAIT_M:
            j += 1
        s = (pts[j].t - pts[k].t).total_seconds()
        if s >= GAP_S and rails.near(pts[k]):
            waits.append((s, k))
        k = j
    cuts = [0] + sorted(k for _, k in sorted(waits, key=lambda w: (-w[0], w[1]))[:4]) + [n - 1]
    spans = sorted(((x, y) for a, x in enumerate(cuts) for y in cuts[a + 1:] if (x, y) != (0, n - 1)),
                   key=lambda s: (-(pts[s[1]].t - pts[s[0]].t).total_seconds(), s))
    found = []
    for x, y in spans:
        if any(x < b and a < y for a, b, _ in found):
            continue
        part = as_train(Ride(pts[x:y + 1], x > 0 or ride.first, y < n - 1 or ride.last, ride.dense), rails, roads, 2 * CLEAR)
        if part:
            found.append((x, y, part))
    return [part for _, _, part in sorted(found, key=lambda f: f[0])]


def _evidence(ride, res, rail, rails, roads):
    """How much better the track explains the points than the road does (log-odds)."""
    inner = ride.points[1:-1]
    score = 0.0
    road = None
    if inner:
        r = roads(ride)
        road = _distances(r, rails.tf, inner) if r is not None and r.lines else None
    for i, (p, (d, k, _)) in enumerate(zip(inner, rail)):
        sigma = min(50.0, max(8.0, _acc(p)))
        if _in_tunnel(res.lines[k][1]):
            # Underground there's no fix but at a station.
            if sigma <= 25.0 and not rails.near(p, PLATFORM_M):
                score -= 3.0
            continue
        off = road[i][0] if road else math.inf
        score += max(-4.0, min(4.0, 0.5 * (min(off, 1e4) / sigma) ** 2 - 0.5 * (d / sigma) ** 2))
    if ride.dense:
        at = _chainage(res, [None] + rail + [None])
        score += _stops(ride, res, rails, at)
        for a, b, x, y in zip(ride.points, ride.points[1:], at, at[1:]):
            if _gap(a, b) and y > x:
                score += 0.5 + 3.0 * _tunnel_share(res, x, y)
    return score


def _stops(ride, res, rails, at):
    """Subways, light rail and trams stop at every station on the way; cars beside them don't."""
    length, tags = max(((line.length, tags) for line, tags in res.lines), key=lambda x: x[0])
    each = tags.get("railway") != "rail"
    times = [(x, p.t) for x, p in zip(at, ride.points)]
    score = 0.0
    for c in _stations_on(res, rails):
        before = [x for x in times if x[0] <= c - STOP_M]
        after = [x for x in times if x[0] >= c + STOP_M]
        if not before or not after or after[0][0] - before[-1][0] > 6 * STOP_M:
            continue
        # the time it took, less what the way beyond STOP_M either side would take at its pace
        (x, t), (y, u) = before[-1], after[0]
        seconds = (u - t).total_seconds() * (1.0 if y - x <= 3 * STOP_M else 2 * STOP_M / (y - x))
        if seconds >= STOP_S:
            score += 1.5
        elif each and seconds <= PASS_S:
            score -= 1.5
    return score


def _stations_on(res, rails):
    """Where along the matched track the stations on the way are, one for each name."""
    found = {}
    for (lat, lon), name in rails.stations:
        q = Point(*rails.tf.transform(lon, lat))
        total = 0.0
        for line, _ in res.lines:
            d = line.distance(q)
            if d <= FIT_M and d < found.get(name, (math.inf,))[0]:
                found[name] = (d, total + line.project(q))
            total += line.length
    return [c for _, (_, c) in sorted(found.items()) if STATION_M / 2 <= c <= total - STATION_M / 2]


def _chainage(res, spots):
    """Distances along the matched track; the ends of it for None."""
    begins, total = [], 0.0
    for line, _ in res.lines:
        begins.append(total)
        total += line.length
    out = [begins[s[1]] + s[2] if s else None for s in spots]
    out[0], out[-1] = 0.0, total
    return out


def _tunnel_share(res, x, y):
    under, total = 0.0, 0.0
    for line, tags in res.lines:
        part = min(y, total + line.length) - max(x, total)
        if part > 0 and _in_tunnel(tags):
            under += part
        total += line.length
    return under / (y - x)


def _line_name(res):
    """The name most of the track goes by."""
    names = defaultdict(float)
    for line, tags in res.lines:
        names[tags.get("name") or tags.get("ref") or ""] += line.length
    best = max(names, key=lambda n: (names[n], n)) if names else ""
    return best


def is_dense(points):
    """Does this file have a fix every few seconds while moving?"""
    steps = sorted((b.t - a.t).total_seconds() for a, b in zip(points, points[1:])
                   if b.t > a.t and rt.haversine(a.lat, a.lon, b.lat, b.lon) >= 10.0)
    return len(steps) >= 10 and steps[len(steps) // 2] <= DENSE_S


def label_trains(points, trains):
    """The points with those on the trains marked as such. The points at a ride's ends count for
    both, so the walks before and after keep theirs."""
    for train in trains:
        seg, a, b = train.points[0].seg, train.points[0], train.points[-1]
        same = sorted((p for p in points if p.seg == seg), key=lambda p: p.t)
        rest = [p for p in points if p.seg != seg]
        on = [p._replace(mode="IN_TRAIN", act=None) for p in same if a.t <= p.t <= b.t]
        points = rest + [p for p in same if p.t <= a.t] + on + [p for p in same if p.t >= b.t]
    return points
