#!/usr/bin/env python3
"""
crosscheck.py OUT_DIR

Runs road_to_kml.py on a fixed set of jobs, offline, with the fake Overpass /
Nominatim / Census servers from test_road_to_kml.py, and saves what it made:

    OUT_DIR/manifest.json        one entry per job: name, argv, exit code, output name
    OUT_DIR/<name>.kml           the KML road_to_kml.py wrote
    OUT_DIR/<name>_line.kml      the line KML, for jobs with --line or --line-only
    OUT_DIR/<name>-<n>.kml       the flight paths it saved, for jobs with --flights or --flight
    OUT_DIR/flightaware.json     every answer the stand-in for FlightAware gave, by URL
    OUT_DIR/inputs/...           GPS files (and the recordings folder) the --track jobs read

RoadKit's CrossCheckTests (the Swift port, in the Waytrace app) then runs the
same jobs through its own engine and checks that both drew the same road
surface. CI runs the pair on every push, so the two stay in step.
"""
import json
import math
import os
import re
import shutil
import sys
import tempfile
from datetime import datetime, timedelta

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import test_road_to_kml as T  # noqa: E402  (installs nothing until asked)


def timeline(path):
    """A drive along Cathedral then up Connecticut, Timeline-style (sparse).
    The same file test_road_to_kml.TrackEndToEndTests.timeline() writes."""
    route = T.walk_points([(0, 0), (0, 3), (4, 3)], 250)
    t0 = datetime(2026, 10, 30, 9, 0)
    pts = [{"point": f"{a:.7f}°, {b:.7f}°", "time": (t0 + timedelta(seconds=30 * i)).isoformat() + ".000-04:00"}
           for i, (a, b) in enumerate(route)]
    data = {"semanticSegments": [
        {"startTime": "2026-10-30T09:00:00.000-04:00", "endTime": "2026-10-30T09:30:00.000-04:00",
         "activity": {"start": {"latLng": pts[0]["point"]}, "end": {"latLng": pts[-1]["point"]},
                      "topCandidate": {"type": "IN_PASSENGER_VEHICLE"}}},
        {"startTime": "2026-10-30T09:00:00.000-04:00", "endTime": "2026-10-30T11:00:00.000-04:00",
         "timelinePath": pts}]}
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(data, fh)


def records(path):
    """A Waytrace recording exported as Records.json: a drive every 15 s
    (Cathedral, Connecticut, Porter), then a walk back down Reno Road, with
    accuracy and the motion coprocessor's label on every point. The wobble
    is a fixed pattern (no random numbers), so both engines read the same file."""
    def leg(cells, step, start, secs, mode, acc):
        out = []
        for i, (lat, lon) in enumerate(T.walk_points(cells, step)):
            wob = 4.0 * math.sin(i * 1.7)
            out.append((start + timedelta(seconds=secs * i),
                        lat + wob * T.M_LAT, lon + 0.6 * wob * T.M_LON, mode, acc))
        return out
    t0 = datetime(2026, 10, 30, 14, 0)
    pts = leg([(0, 0), (0, 3), (4, 3), (4, 5)], 160, t0, 15, "IN_VEHICLE", 6.0)
    pts += leg([(4, 4), (1, 4)], 20, pts[-1][0] + timedelta(minutes=12), 15, "WALKING", 9.0)
    locs = []
    for t, lat, lon, mode, acc in pts:
        stamp = t.isoformat(timespec="milliseconds") + "-04:00"
        locs.append({"latitudeE7": round(lat * 1e7), "longitudeE7": round(lon * 1e7), "timestamp": stamp,
                     "accuracy": acc,
                     "activity": [{"timestamp": stamp, "activity": [{"type": mode, "confidence": 100}]}]})
    with open(path, "w", encoding="utf-8") as fh:
        json.dump({"locations": locs}, fh)


def against_one_way(path):
    """A Waytrace recording of a drive the wrong way along the one-way I-95 at 30 m/s,
    a point every 10 s: what a wrong one-way tag looks like."""
    a, b = T.NODES[6003], T.NODES[6000]                 # the road is straight
    n = max(1, int(T.rt.haversine(*a, *b) / 300))
    pts = [(10 * i, a[0] + (b[0] - a[0]) * i / n, a[1] + (b[1] - a[1]) * i / n) for i in range(n + 1)]
    T.write_recording(path, pts, start=T.T_DAY + timedelta(hours=7))


def flight_window(path):
    """A drive, waiting at DCA, a flight to ORD with points recorded in the air, and ORD."""
    T.write_recording(path, T.flight_day("UAL512"))


def flight_off(path):
    """The same with the phone off in the air, at DCA so long that two flights fit."""
    T.write_recording(path, T.flight_day("AAL731", air=False, wait=6000))


def flight_taxi(path):
    """One of two flights that left a minute apart, with the taxiing at both ends."""
    T.write_recording(path, T.flight_day("UAL2400", wait=1500, taxiing=True))


def subway(path):
    """A walk to the subway, a ride and a walk from it."""
    T.write_recording(path, T.subway_day())


def subway_back(path):
    """The same the other way, which is on the other track."""
    T.write_recording(path, T.subway_day(back=True))


def car_beside(path):
    """The same way by car, on the road beside the tracks, without a signal for a minute."""
    T.write_recording(path, T.car_beside(gap=True))


def fast_walk(path):
    """A drive the phone called walking, between two walks."""
    pts = [(12 * i, *T.ll(0, 0.09 * i), 8.0, "walking") for i in range(20)]
    pts += [(pts[-1][0] + 10 * i, *T.ll(0, 1.71 + 0.55 * i), 8.0, "walking") for i in range(1, 6)]
    pts += [(pts[-1][0] + 12 * i, *T.ll(0.09 * i, 4.46), 8.0, "walking") for i in range(1, 12)]
    T.write_recording(path, pts)


def wrong_labels(path):
    """A walk, then a drive the phone called walking or cycling now and then, a bike ride and a walk."""
    at, pts = 0.0, []
    for modes, step in (("w" * 9, 0.045), ("wdddwddddbbbbbddwwdddddsddd", 0.5), ("d" * 6, 0.05), ("b" * 25, 0.15), ("w" * 9, 0.045)):
        for m in modes:
            at += step
            mode = {"d": "automotive", "b": "cycling", "w": "walking", "s": "stationary"}[m]
            pts.append((5 * len(pts), *(T.ll(0, at) if at <= 5 else T.ll(min(at - 5, 4), 5) if at <= 9 else T.ll(4, 14 - at)), 8.0, mode))
    T.write_recording(path, pts)


def subway_timeline(path):
    """The ride in Google Timeline, and a second where there are no tracks."""
    data = T.subway_timeline()
    off = json.loads(json.dumps(T.subway_timeline("IN_TRAIN")).replace("T09:", "T12:"))
    for seg in off["semanticSegments"]:
        for p in seg.get("timelinePath", []):
            lat, lon = (float(x.strip("°")) for x in p["point"].split(", "))
            p["point"] = f"{lat + 0.05:.7f}°, {lon + 0.05:.7f}°"
    with open(path, "w", encoding="utf-8") as fh:
        json.dump({"semanticSegments": data["semanticSegments"] + off["semanticSegments"]}, fh)


def flight_changed(seen):
    """Two flights with no fix where you changed planes, and points for the first `seen` minutes."""
    return lambda path: T.write_recording(path, T.connection_day(seen))


def flight_early(path):
    """At DCA just as long, but with points in the air, which settle it."""
    T.write_recording(path, T.flight_day("AAL731", wait=6000))


def flight_gate(path):
    """Two hours without a point at the gate, then only three minutes of them in the air."""
    pts = T.flight_day("UAL512", wait=7200)
    off = next(p[0] for p in pts if p[4] == "stationary")
    T.write_recording(path, [p for p in pts if p[4] != "stationary" or 600 <= p[0] - off <= 780])


STILL = [(T.utc(30, 14, 0), "DCA", 0.0), (T.utc(30, 16, 5), "DCA", 0.003)]       # seen at the gate


def still_log(path):
    T.write_seen(path, STILL)


def flight_still(path):
    """Three hours at the gate, and the phone off in the air."""
    T.write_recording(path, T.flight_day("AAL731", air=False, wait=3 * 3600))


def still_recordings(path):
    os.makedirs(path, exist_ok=True)
    flight_still(os.path.join(path, "2026-10-30_09-00-00.csv"))
    still_log(os.path.join(path, "2026-10-30_09-00-00.log.json"))


def still_json(path):
    """The same as the app hands it to a run."""
    locs = [{"latitudeE7": round(la * 1e7), "longitudeE7": round(lo * 1e7), "accuracy": acc,
             "timestamp": (T.T_DAY + timedelta(seconds=s)).isoformat()}
            for s, la, lo, acc, _ in T.flight_day("AAL731", air=False, wait=3 * 3600)]
    seen = [{"time": t.timestamp(), "latitude": T.FA_AIRPORTS[c][1] + n, "longitude": T.FA_AIRPORTS[c][2]} for t, c, n in STILL]
    with open(path, "w", encoding="utf-8") as fh:
        json.dump({"locations": locs, "waytraceSeen": seen}, fh, indent=1)


def flight_part(first):
    """A flight day cut in two in the air, as a recording is at midnight."""
    return lambda path: T.write_recording(path, T.cut_flight()[0 if first else 1])


def redeye(path):
    """A flight that leaves DFW at 23:00 (EDT) on the 29th and lands at SFO on the 30th."""
    f = next(f for f in T.FA_FLIGHTS if f["ident"] == "UAL88")
    off, n = T.rf._t(f["actual_off"]), 220
    pts = [(off - timedelta(minutes=20 - i), *T.FA_AIRPORTS["DFW"][1:3]) for i in range(15)]
    pts += [(off + timedelta(minutes=i), *T.fly("DFW", "SFO", i / n)[:2]) for i in range(n + 1)]
    pts += [(off + timedelta(minutes=n + 10 + i), *T.FA_AIRPORTS["SFO"][1:3]) for i in range(5)]
    locs = [{"latitudeE7": round(lat * 1e7), "longitudeE7": round(lon * 1e7), "accuracy": 10,
             "timestamp": t.astimezone(T.T_DAY.tzinfo).isoformat(timespec="milliseconds")} for t, lat, lon in pts]
    with open(path, "w", encoding="utf-8") as fh:
        json.dump({"locations": locs}, fh)


def photos(path):
    """A photo list like Waytrace's, for the Timeline drive above: one on the route
    (used for matching and on the line), one with no location (placed on the line by
    time), one 6 km off the route (left out of matching), one the day before (not on
    the line) and one taken while stopped later on."""
    def at(minutes):
        return (datetime(2026, 10, 30, 9, 0) + timedelta(minutes=minutes)).isoformat() + "-04:00"
    lat, lon = T.ll(0, 1.2)
    rows = [("IMG_0101", at(0.75), f"{lat:.7f}", f"{lon:.7f}", "5", "31.5", "0"),
            ("IMG_0102", at(2.25), "", "", "", "", "0"),
            ("IMG_0103", at(1.5), "38.99", "-77.07", "", "", "0"),
            ("IMG_0104", at(-24 * 60), f"{lat:.7f}", f"{lon:.7f}", "", "", "0"),
            ("IMG_0105", at(45), f"{lat:.7f}", f"{lon:.7f}", "", "", "1")]
    with open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write(",".join(T.rt.PHOTO_LIST_COLUMNS) + "\n")
        for r in rows:
            fh.write(",".join(r) + "\n")


a, b = T.ll(1, 3), T.ll(2, 3)
CONN = ["--road", "Connecticut Ave NW", "--state", "DC"]
JOBS = [
    # name, argv, input file the job needs (or None)
    ("alias_outline", ["--road", "Conn Ave NW", "--state", "DC", "--source", "osm", "--no-junctions"], None),
    ("outline_both", ["--road", "Conn Ave NW", "--state", "DC", "--source", "osm", "--no-junctions",
                      "--outlines", "both"], None),
    ("junctions", CONN + ["--source", "osm", "--no-outlines"], None),
    ("ramps", ["--road", "I-95", "--state", "DC", "--source", "osm", "--ramps", "--no-outlines"], None),
    ("old_name", ["--road", "Lee Hwy", "--state", "DC", "--source", "osm", "--no-outlines"], None),
    ("clip_streets", CONN + ["--source", "osm", "--from", "Macomb St NW", "--to", "Ordway St NW",
                             "--no-outlines"], None),
    ("clip_points", CONN + ["--source", "osm", "--from", f"{a[0]},{a[1]}", "--to", f"{b[0]},{b[1]}",
                            "--no-outlines"], None),
    ("widths", ["--road", "Reno Rd NW", "--state", "DC", "--source", "osm", "--lanes", "1",
                "--leftwidth", "6", "--rightwidth", "-2", "--no-junctions", "--no-outlines"], None),
    ("tiger_dc", ["--road", "Cathedral Ave NW", "--state", "DC", "--source", "tiger"], None),
    ("tiger_featnames", ["--road", "MD 355", "--state", "MD, DC", "--county", "Montgomery County",
                         "--source", "osm,tiger", "--no-outlines"], None),
    ("tiger_clip", CONN + ["--source", "tiger", "--from", "Macomb St NW", "--to", "Ordway St NW"], None),
    ("no_such_street", CONN + ["--source", "osm", "--from", "Nowhere St NW", "--to", "Ordway St NW"], None),
    ("track", ["--track", "Timeline.json", "--date", "2026-10-30"], "Timeline.json"),
    ("track_tiger", ["--track", "Timeline.json", "--date", "2026-10-30", "--source", "tiger"], "Timeline.json"),
    ("track_both", ["--track", "Timeline.json", "--date", "2026-10-30", "--source", "osm,tiger"], "Timeline.json"),
    ("recording", ["--track", "Records.json", "--date", "2026-10-30"], "Records.json"),
    ("recording_walk", ["--track", "Records.json", "--date", "2026-10-30", "--travel-modes", "walk",
                        "--no-outlines"], "Records.json"),
    ("track_photos_line", ["--track", "Timeline.json", "--date", "2026-10-30", "--photos", "photos.csv", "--line",
                           "--no-outlines"], "Timeline.json;photos.csv"),
    ("line_only", ["--track", "Timeline.json", "--date", "2026-10-30", "--photos", "photos.csv", "--line-only"],
     "Timeline.json;photos.csv"),
    ("recording_line", ["--track", "Records.json", "--date", "2026-10-30", "--line-only", "--output", "rec.kml"],
     "Records.json"),
    ("track_recordings", ["--track", "Timeline.json", "--date", "2026-10-30", "--recordings", "recs", "--line"],
     "Timeline.json;recs"),
    ("recordings_photos", ["--track", "Timeline.json", "--recordings", "recs", "--photos", "photos.csv",
                           "--line-only"], "Timeline.json;recs;photos.csv"),
    ("recording_kmls", ["--track", "Timeline.json", "--date", "2026-10-30", "--recordings", "kmlrecs", "--line"],
     "Timeline.json;kmlrecs"),
    ("against_one_way", ["--track", "wrongway.csv", "--no-outlines"], "wrongway.csv"),
    ("flights", ["--track", "flight.csv", "--flights", "--no-outlines"], "flight.csv"),
    ("flights_taxi", ["--track", "taxi.csv", "--flights", "--no-outlines"], "taxi.csv"),
    ("flights_early", ["--track", "early.csv", "--flights", "--no-outlines"], "early.csv"),
    ("flights_gate", ["--track", "gate.csv", "--flights", "--no-outlines"], "gate.csv"),
    ("flights_still", ["--track", "still.csv", "--flights", "--no-outlines"], "still.csv;still.log.json"),
    ("flights_still_recs", ["--track", "other.csv", "--recordings", "stillrecs", "--flights", "--line-only"], "other.csv;stillrecs"),
    ("flights_still_json", ["--track", "still.json", "--flights", "--line-only"], "still.json"),
    ("flights_still_odd", ["--track", "odd.csv", "--flights", "--line-only"], "odd.csv;odd.log.json"),
    ("flights_midnight", ["--track", "redeye.json", "--date", "2026-10-30", "--flights", "--line-only"], "redeye.json"),
    ("flights_two_fit", ["--track", "off.csv", "--flights", "--no-outlines", "--travel-modes", "drive"], "off.csv"),
    ("wrong_labels", ["--track", "labels.csv", "--no-outlines"], "labels.csv"),
    ("train", ["--track", "subway.csv", "--no-outlines"], "subway.csv"),
    ("train_back", ["--track", "subwayback.csv"], "subwayback.csv"),
    ("train_left_out", ["--track", "subway.csv", "--no-outlines", "--travel-modes", "drive,walk"], "subway.csv"),
    ("train_or_car", ["--track", "beside.csv", "--no-outlines"], "beside.csv"),
    ("train_timeline", ["--track", "Subway.json", "--no-outlines"], "Subway.json"),
    ("fast_walk", ["--track", "fastwalk.csv", "--no-outlines"], "fastwalk.csv"),
    ("flight_half", ["--track", "part1.csv", "--flights", "--no-outlines"], "part1.csv"),
    ("flight_rest", ["--track", "part2.csv", "--flights", "--no-outlines"], "part2.csv"),
    ("flight_before", ["--track", "part2.csv", "--before", "part1.csv", "--flights", "--no-outlines"], "part2.csv;part1.csv"),
    ("flights_changed", ["--track", "changed.csv", "--flights", "--line-only"], "changed.csv"),
    ("flights_changed_seen", ["--track", "changed4.csv", "--flights", "--line-only"], "changed4.csv"),
    ("flights_changed_first", ["--track", "changed90.csv", "--flights", "--line-only"], "changed90.csv"),
    ("flight_number", ["--flight", "aa 2177", "--date", "2026-10-30"], None),
    ("flight_legs", ["--flight", "WN528", "--date", "2026-10-29"], None),
    ("flight_leg", ["--flight", "WN528", "--date", "2026-10-29", "--to", "ORD"], None),
    ("recording_kml_track", ["--track", "kmlrecs/2026-10-30_09-01-00.kml", "--line-only", "--output", "k.kml"],
     "kmlrecs"),
]
def recordings(path):
    """A recordings folder: a Waytrace recording of the drive along Cathedral from
    09:01 (every 4 s, 20 m apart), one from the day before, and a CSV that isn't a
    recording."""
    os.makedirs(path, exist_ok=True)
    T.write_recording(os.path.join(path, "2026-10-30_09-01-00.csv"),
                      T.drive_along([(0, 0), (0, 2)], 60, secs_per_point=4))
    T.write_recording(os.path.join(path, "2026-10-29_07-00-00.csv"), [(0, *T.ll(5, 5)), (60, *T.ll(5, 4))],
                      start=T.T_DAY - timedelta(days=1, hours=2))
    with open(os.path.join(path, "notes.csv"), "w", encoding="utf-8") as fh:
        fh.write("what,where\nlunch,home\n")


def recording_kmls(path):
    """The same recordings as KMLs (all the backup keeps of them), laid out like the app's:
    with stationary points in a hidden folder, a photo and a gap. Plus a road map, which
    isn't read, and a recording that's there as both CSV and KML (the CSV is read)."""
    os.makedirs(path, exist_ok=True)
    drive = T.drive_along([(0, 0), (0, 2)], 60, secs_per_point=4)
    drive = [p + ((5.0, "stationary") if 8 <= i < 11 else ()) for i, p in enumerate(drive)]
    T.write_recording_kml(os.path.join(path, "2026-10-30_09-01-00.kml"), drive)
    T.write_recording_kml(os.path.join(path, "2026-10-29_07-00-00.kml"), [(0, *T.ll(5, 5)), (60, *T.ll(5, 4))],
                          start=T.T_DAY - timedelta(days=1, hours=2))
    later = [(1800, *T.ll(4, 3)), (1810, *T.ll(4, 3.2), 30.0, "walking"), (1820, *T.ll(4, 3.4), 60.0, "walking")]
    T.write_recording(os.path.join(path, "2026-10-30_09-30-00.csv"), later)
    T.write_recording_kml(os.path.join(path, "2026-10-30_09-30-00.kml"), [(1800, *T.ll(5, 5))])
    T.write_recording_kml(os.path.join(path, "roads_2026-10-30_09-01-00.kml"), drive)


MAKERS = {"Timeline.json": timeline, "Records.json": records, "photos.csv": photos, "recs": recordings,
          "kmlrecs": recording_kmls, "wrongway.csv": against_one_way,
          "flight.csv": flight_window, "taxi.csv": flight_taxi, "off.csv": flight_off, "early.csv": flight_early,
          "gate.csv": flight_gate, "still.csv": flight_still, "still.log.json": still_log, "still.json": still_json,
          "stillrecs": still_recordings, "odd.log.json": still_log,
          "odd.csv": lambda path: T.write_recording(path, T.flight_day(air=False)),
          "other.csv": lambda path: T.write_recording(path, [(7200, *T.FA_AIRPORTS["DCA"][1:3])]),
          "changed.csv": flight_changed(0), "changed4.csv": flight_changed(4), "changed90.csv": flight_changed(90),
          "part1.csv": flight_part(True), "part2.csv": flight_part(False),
          "subway.csv": subway, "subwayback.csv": subway_back, "beside.csv": car_beside, "Subway.json": subway_timeline,
          "fastwalk.csv": fast_walk, "labels.csv": wrong_labels, "redeye.json": redeye}


def flight_log(text):
    """The log's lines about flights (both versions word them the same)."""
    keep = ("  Flight", "  It was", "  Left out", "  Note: ", "  If it was", "  You were still", "  WARNING: couldn't look", "    ", "  Saved: ", "ERROR: ")
    return [x for x in text.splitlines() if x.startswith(keep) and (" fli" in x.lower() or re.search(r"[A-Z]{3}-[A-Z]{3} |still at [A-Z]{3}", x))]


def track_log(text):
    """The log's lines about trips and trains (both versions word them the same)."""
    keep = r"  (Train|Note: the train|\d+ trip\(s\)|\d{4}-\d\d-\d\d \d\d:\d\d  )|  Downloading OSM roads"
    return [x for x in text.splitlines() if re.match(keep, x)]


def main(out_dir):
    out_dir = os.path.abspath(out_dir)
    os.makedirs(os.path.join(out_dir, "inputs"), exist_ok=True)
    for name, make in MAKERS.items():
        make(os.path.join(out_dir, "inputs", name))
    T.install_fakes()
    fake = T.install_flightaware()
    manifest, old = [], os.getcwd()
    for name, argv, needs in JOBS:
        work = tempfile.mkdtemp(prefix=f"xc_{name}_")
        os.chdir(work)
        try:
            for need in (needs or "").split(";"):
                src = os.path.join(out_dir, "inputs", need)
                if need and os.path.isdir(src):
                    shutil.copytree(src, need)
                elif need:
                    shutil.copy(src, need)
            code, text, result = T.run_main(argv)
            line = next((m for m in re.findall(r"Saved: (\S+)", text) if m.endswith("_line.kml")
                         or "--line-only" in argv), None)
            entry = {"name": name, "argv": argv, "input": needs, "code": code, "output": result, "line": line}
            if "--track" in argv:
                entry["trackLog"] = track_log(text)
            if any(a.startswith("--flight") for a in argv):
                saved = re.findall(r"Saved: (\w{3}-\w{3} .*\.kml)", text)
                for n, f in enumerate(saved, 1):
                    shutil.copy(f, os.path.join(out_dir, f"{name}-{n}.kml"))
                entry.update(flights=saved, flightLog=flight_log(text))
            if code == 0 and result:
                shutil.copy(result, os.path.join(out_dir, f"{name}.kml"))
            if code == 0 and line:
                shutil.copy(line, os.path.join(out_dir, f"{name}_line.kml"))
            manifest.append(entry)
            print(f"{name:16} exit {code}  {result or ''}")
            if code not in (0, 1):
                print(text)
        finally:
            os.chdir(old)
            shutil.rmtree(work, ignore_errors=True)
    with open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8") as fh:
        json.dump(manifest, fh, indent=1)
    with open(os.path.join(out_dir, "flightaware.json"), "w", encoding="utf-8") as fh:
        json.dump(fake.replies, fh, indent=1)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
