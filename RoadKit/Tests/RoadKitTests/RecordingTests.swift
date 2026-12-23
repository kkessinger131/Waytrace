import Foundation
import XCTest
@testable import RoadKit

/// Waytrace recordings with a Timeline (--recordings); the same checks as
/// test_road_to_kml.RecordingTests. CrossCheckTests runs a recordings folder through both engines.
final class RecordingTests: EngineTestCase {
    let t0 = stamp(2026, 10, 30, 9, 0, offsetHours: -4)
    static let header = "segment,time_utc,unix_time,latitude,longitude,horizontal_accuracy_m,altitude_m,"
        + "vertical_accuracy_m,speed_mps,speed_accuracy_mps,course_deg,course_accuracy_deg,activity"

    /// write_recording: points are (seconds after start, lat, lon, accuracy, activity).
    func writeRecording(_ name: String, _ points: [(Double, Double, Double, Double, String)], start: Stamp? = nil) throws {
        let start = start ?? t0
        var text = Self.header + "\n"
        for (secs, lat, lon, acc, act) in points {
            let t = start.adding(seconds: secs)
            let unix = t.date.timeIntervalSince1970
            text += "0,\(Stamp(t.date, offset: 0).format("yyyy-MM-dd'T'HH:mm:ss.000'Z'")),\(String(format: "%.3f", unix)),"
                + String(format: "%.7f,%.7f,", lat, lon) + "\(acc),,,,,,,\(act)\n"
        }
        try text.write(to: path(name), atomically: true, encoding: .utf8)
    }

    /// write_recording_kml: a recording's KML laid out like the app's (Exporter.kml), with a
    /// photo, a gap and the stationary points in a hidden folder, as it was until Dec 23, 2026.
    func writeRecordingKML(_ name: String, _ points: [(Double, Double, Double, Double, String)], start: Stamp? = nil) throws {
        let start = start ?? t0
        func fix(_ q: (Double, Double, Double, Double, String), visible: Bool) -> String {
            let t = Stamp(start.adding(seconds: q.0).date, offset: 0)
            let when = t.format("yyyy-MM-dd'T'HH:mm:ss.000'Z'")
            var data = [("time_utc", when), ("latitude", String(format: "%.7f", q.1)), ("longitude", String(format: "%.7f", q.2)),
                        ("horizontal_accuracy_m", String(format: "%.1f", q.3))]
            if !q.4.isEmpty { data.append(("activity", q.4)) }
            data.append(("segment", "0"))
            return "<Placemark><name>\(t.format("HH:mm:ss"))</name>" + (visible ? "" : "<visibility>0</visibility>")
                + "<TimeStamp><when>\(when)</when></TimeStamp><styleUrl>#fix</styleUrl><ExtendedData>"
                + data.map { "<Data name=\"\($0.0)\"><value>\($0.1)</value></Data>" }.joined()
                + String(format: "</ExtendedData><Point><coordinates>%.7f,%.7f</coordinates></Point></Placemark>", q.2, q.1)
        }
        let moving = points.filter { $0.4 != "stationary" }, still = points.filter { $0.4 == "stationary" }
        let t = Stamp(start.date, offset: 0).format("yyyy-MM-dd'T'HH:mm:ss")
        var x = [#"<?xml version="1.0" encoding="UTF-8"?>"#, #"<kml xmlns="http://www.opengis.net/kml/2.2">"#, "<Document>",
                 "<name>\(name)</name>", #"<Style id="fix"><IconStyle><scale>0.6</scale></IconStyle></Style>"#, "<Folder>",
                 "<Placemark><name>Track</name><styleUrl>#track</styleUrl><LineString><coordinates>"
                     + moving.map { String(format: "%.7f,%.7f", $0.2, $0.1) }.joined(separator: " ")
                     + "</coordinates></LineString></Placemark>", "<Folder>", "<name>Points and photos (1 photo)</name>"]
        x += moving.map { fix($0, visible: true) }
        x.append("<Placemark><name>IMG_0001</name><TimeStamp><when>\(t).500Z</when></TimeStamp><styleUrl>#wtPhoto</styleUrl>"
                 + String(format: "<Point><coordinates>%.7f,%.7f</coordinates></Point></Placemark>", moving[0].2 + 0.01, moving[0].1))
        x += ["</Folder>", "<Folder>", "<name>Stationary (hidden)</name>", "<visibility>0</visibility>"]
        x += still.map { fix($0, visible: false) }
        x += ["</Folder>", "<Folder>", "<Placemark><name>Gap</name><TimeSpan><begin>\(t).000Z</begin></TimeSpan>"
                + "<styleUrl>#gap</styleUrl><LineString><coordinates>0,0 1,1</coordinates></LineString></Placemark>",
              "</Folder>", "</Folder>", "</Document>", "</kml>"]
        try (x.joined(separator: "\n") + "\n").write(to: path(name), atomically: true, encoding: .utf8)
    }

    func p(_ secs: Double, _ r: Double, _ c: Double, _ acc: Double = 5, _ act: String = "automotive")
        -> (Double, Double, Double, Double, String) {
        let q = World.ll(r, c)
        return (secs, q.lat, q.lon, acc, act)
    }

    /// drive_along: dense points along grid cells, one every stepM.
    func driveAlong(_ cells: [(Int, Int)], _ startS: Double, stepM: Double = 20, secsPerPoint: Double = 2)
        -> [(Double, Double, Double, Double, String)] {
        TrackFixtures.walkPoints(cells, stepM).enumerated().map {
            (startS + secsPerPoint * Double($0.offset), $0.element.lat, $0.element.lon, 5, "automotive")
        }
    }

    func testReadingARecording() throws {
        try writeRecording("2026-10-30_09-00-00.csv", [
            p(0, 0, 0), p(10, 0, 0.2, 5, "stationary"), p(20, 0, 0.4), p(30, 0, 0.6, 80), p(40, 0, 0.8, 5, "walking"),
            p(50, 0, 1, 5, "")])
        let (r, kind) = try Tracks.readTrackFile(try Data(contentsOf: path("2026-10-30_09-00-00.csv")),
                                                 path: "2026-10-30_09-00-00.csv")
        XCTAssertEqual(kind, "Waytrace recording")
        XCTAssertEqual(r.points.map(\.mode), ["IN_VEHICLE", "IN_VEHICLE", "IN_VEHICLE", "WALKING", nil],
                       "a red light keeps the drive's mode; the 80 m point is left out")
        XCTAssertEqual(r.points[0].t, t0)
        XCTAssertEqual(r.points[0].acc, 5.0)
    }

    func testReadingARecordingKML() throws {
        let rows = [p(0, 0, 0), p(10, 0, 0.2, 5, "stationary"), p(20, 0, 0.4), p(30, 0, 0.6, 80),
                    p(40, 0, 0.8, 5, "walking"), p(50, 0, 1, 5, "")]
        try writeRecordingKML("2026-10-30_09-00-00.kml", rows)
        try writeRecording("2026-10-30_09-00-00.csv", rows)
        let (r, kind) = try Tracks.readTrackFile(try Data(contentsOf: path("2026-10-30_09-00-00.kml")), path: "x.kml")
        XCTAssertEqual(kind, "Waytrace recording")
        XCTAssertEqual(r.points.map(\.mode), ["IN_VEHICLE", "IN_VEHICLE", "IN_VEHICLE", "WALKING", nil],
                       "the hidden stationary point is read; the photo and gap aren't")
        let csv = try Tracks.readTrackFile(try Data(contentsOf: path("2026-10-30_09-00-00.csv")), path: "x.csv").0
        XCTAssertEqual(r.points.map(\.t), csv.points.map(\.t))
        XCTAssertEqual(r.points[0].acc, 5.0)
        // road_to_kml's own line KML reads the same way, keeping its activity types
        let trip = (0..<3).map { i -> TrackPoint in
            let q = World.ll(0, Double(i))
            return TrackPoint(t0.adding(seconds: 30 * Double(i)), q.lat, q.lon, 8.0, "IN_PASSENGER_VEHICLE", "x")
        }
        let line = try Tracks.lineKML(title: "Line", folder: "x", trip, []).text
        let (l, lkind) = try Tracks.readTrackFile(Data(line.utf8), path: "line.kml")
        XCTAssertEqual(lkind, "Waytrace recording")
        XCTAssertEqual(l.points.map(\.mode), ["IN_PASSENGER_VEHICLE", "IN_PASSENGER_VEHICLE", "IN_PASSENGER_VEHICLE"])
        let plain = #"<kml xmlns="http://www.opengis.net/kml/2.2"><Placemark><LineString><coordinates>-77.07,38.93 -77.06,38.94</coordinates></LineString></Placemark></kml>"#
        XCTAssertEqual(try Tracks.readTrackFile(Data(plain.utf8), path: "plain.kml").1, "KML")
    }

    func testPickingRecordingsByDate() throws {
        try FileManager.default.createDirectory(at: path("recs"), withIntermediateDirectories: true)
        for name in ["2026-10-28_08-00-00.csv", "2026-10-29_22-00-00.csv", "2026-10-30_12-00-00.csv",
                     "2026-11-02_08-00-00.csv"] {
            try writeRecording("recs/" + name, [p(0, 0, 0), p(60, 0, 1)])
        }
        try "{}".write(to: path("recs/2026-10-30_12-00-00.log.json"), atomically: true, encoding: .utf8)
        let day = DayDate(iso: "2026-10-30")!
        let (files, looked) = try engine.recordingSource(["recs"])(day, day)
        // the 29 Oct one may run past midnight (the next starts on the 30th); the 28 Oct one can't
        XCTAssertEqual(files.map { ($0.path as NSString).lastPathComponent },
                       ["2026-10-29_22-00-00.csv", "2026-10-30_12-00-00.csv"])
        XCTAssertEqual(looked, 4)
        XCTAssertThrowsError(try engine.recordingSource(["nowhere"])(nil, nil))
        // The backup keeps KMLs: a KML is read where there's no CSV of the same name; other
        // KMLs in the folder (road maps) aren't.
        for name in ["2026-10-30_12-00-00.kml", "2026-10-31_08-00-00.KML", "roads_2026-10-30_12-00-00.kml"] {
            try writeRecordingKML("recs/" + name, [p(0, 0, 0), p(60, 0, 1)])
        }
        let d31 = DayDate(iso: "2026-10-31")!
        let (picked, looked2) = try engine.recordingSource(["recs"])(d31, d31)
        XCTAssertEqual(picked.map { ($0.path as NSString).lastPathComponent }, ["2026-10-30_12-00-00.csv", "2026-10-31_08-00-00.KML"])
        XCTAssertEqual(looked2, 5)
    }

    /// Timeline: four sparse points down the middle of the grid, 09:00-09:06, where
    /// Wisconsin and Connecticut fit equally. The recording drove Wisconsin 09:01-09:05.
    func timelineAndRecording() throws {
        let path_: [[String: Any]] = [(0.0, World.ll(0, 2.5)), (2, World.ll(1.5, 2.5)), (4, World.ll(3, 2.5)),
                                      (6, World.ll(4, 2.5))].map { m, q in
            ["point": String(format: "%.7f°, %.7f°", q.lat, q.lon),
             "time": t0.adding(seconds: m * 60).format("yyyy-MM-dd'T'HH:mm:ssxxx")]
        }
        let start = t0.format("yyyy-MM-dd'T'HH:mm:ssxxx")
        let data: [String: Any] = ["semanticSegments": [
            ["startTime": start, "endTime": t0.adding(seconds: 420).format("yyyy-MM-dd'T'HH:mm:ssxxx"),
             "activity": ["topCandidate": ["type": "IN_PASSENGER_VEHICLE"]]],
            ["startTime": start, "endTime": t0.adding(seconds: 3600).format("yyyy-MM-dd'T'HH:mm:ssxxx"),
             "timelinePath": path_]]]
        try JSONSerialization.data(withJSONObject: data).write(to: path("Timeline.json"))
        try FileManager.default.createDirectory(at: path("recs"), withIntermediateDirectories: true)
        try writeRecording("recs/2026-10-30_09-01-30.csv", driveAlong([(0, 2), (4, 2)], 90, secsPerPoint: 5))
        try writeRecording("recs/2026-10-29_07-00-00.csv", [p(0, 5, 5), p(60, 5, 4)],
                           start: t0.adding(seconds: -(24 + 2) * 3600))
    }

    func testRecordingsTakeThePlaceOfTimelinePoints() throws {
        try timelineAndRecording()
        var log: [String] = []
        let read = try Tracks.readPoints([(path: "Timeline.json", data: try Data(contentsOf: path("Timeline.json")))],
                                         dateSpec: "2026-10-30", recordings: engine.recordingSource(["recs"]),
                                         log: { log.append($0) })
        XCTAssertTrue(log.contains("  Recordings: 1 of 2 have points on these dates."), "\(log)")
        XCTAssertTrue(log.contains("  Recordings cover 3 min; 2 point(s) from the other files in that time left out."), "\(log)")
        let timeline = read.points.filter { $0.acc == nil }
        XCTAssertEqual(timeline.map { Int($0.t!.seconds(since: t0) / 60) }, [0, 6], "09:02 and 09:04 are inside the recording")
        let (code, out, p) = runMain(["--track", "Timeline.json", "--date", "2026-10-30", "--recordings", "recs",
                                      "--no-outlines", "--no-junctions"])
        XCTAssertEqual(code, 0, out)
        let g = try readKML(p!)
        XCTAssertTrue(g.contains(World.at(2, 2)), "Wisconsin, from the recording")
        XCTAssertFalse(g.contains(World.at(2, 3)), "not Connecticut")
    }

    func testRecordingsOnTheLine() throws {
        try timelineAndRecording()
        let (code, out, p) = runMain(["--track", "Timeline.json", "--date", "2026-10-30", "--recordings", "recs",
                                      "--line-only"])
        XCTAssertEqual(code, 0, out)
        let text = try String(contentsOf: path(p!), encoding: .utf8)
        XCTAssertTrue(text.contains("<Data name=\"horizontal_accuracy_m\"><value>5.0</value></Data>"))
        let inside = World.ll(1.5, 2.5), before = World.ll(0, 2.5)
        XCTAssertFalse(text.contains(String(format: "%.7f,%.7f", inside.lon, inside.lat)), "inside the recording: left out")
        XCTAssertTrue(text.contains(String(format: "%.7f,%.7f", before.lon, before.lat)))
    }

    func testRecordingsOptionAndBatch() {
        XCTAssertEqual(runMain(["--road", "x", "--state", "DC", "--recordings", "recs"]).0, 2)
        XCTAssertEqual(RoadToKML.batchRowArgs([("recordings", "D:/iCloud/Recordings")]),
                       ["--recordings", "D:/iCloud/Recordings"])
    }
}
