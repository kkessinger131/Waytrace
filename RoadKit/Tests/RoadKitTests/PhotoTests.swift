import Foundation
import XCTest
@testable import RoadKit

/// Photos in the matching (--photos) and the line KML (--line, --line-only); the same checks
/// as test_road_to_kml.PhotoTests. CrossCheckTests compares the line files with Python's.
final class PhotoTests: EngineTestCase {
    let t0 = stamp(2026, 10, 30, 9, 0, offsetHours: -4)

    func sparseTrip() -> Trip {
        let a = World.ll(0, 2.5), b = World.ll(4, 2.5)
        return Trip("drive", [TrackPoint(t0, a.lat, a.lon, nil, "IN_PASSENGER_VEHICLE"),
                              TrackPoint(t0.adding(seconds: 240), b.lat, b.lon, nil, "IN_PASSENGER_VEHICLE")])
    }

    func photoList(_ rows: [(String, Double, Double?, Double?)]) throws -> String {
        var text = Tracks.photoListColumns.joined(separator: ",") + "\n"
        for (name, minutes, lat, lon) in rows {
            let t = t0.adding(seconds: minutes * 60).format("yyyy-MM-dd'T'HH:mm:ssxxx")
            text += "\(name),\(t),\(lat.map { String(format: "%.7f", $0) } ?? ""),\(lon.map { String(format: "%.7f", $0) } ?? ""),,,0\n"
        }
        try text.write(to: path("p.csv"), atomically: true, encoding: .utf8)
        return "p.csv"
    }

    func testPhotoList() throws {
        let a = World.ll(2, 2)
        _ = try photoList([("IMG_1", 2, a.lat, a.lon), ("IMG_2", 3, nil, nil), ("IMG_3", 5, 0, 0)])
        let got = Tracks.readPhotoList(try Data(contentsOf: path("p.csv")))
        XCTAssertEqual(got.map(\.name), ["IMG_1", "IMG_2", "IMG_3"])
        XCTAssertEqual(got[0].t, t0.adding(seconds: 120))
        XCTAssertNil(got[1].lat)
        XCTAssertNil(got[2].lat, "0,0 is no location")
    }

    func testPhotosSteerTheMatch() throws {
        let net = TrackFixtures.gridNetwork("drive")
        let conn = Set(World.WAYS.filter { ($0.tags["name"] ?? "").hasPrefix("Connecticut") }.map(\.id))
        let wisc = Set(World.WAYS.filter { ($0.tags["name"] ?? "").hasPrefix("Wisconsin") }.map(\.id))
        for (side, ways, col) in [("Wisconsin", wisc, 2.0), ("Connecticut", conn, 3.0)] {
            let at = World.ll(2, col)
            let photo = Photo("IMG_1", t0.adding(seconds: 120), at.lat, at.lon, 5)
            let trips = Tracks.addPhotos([sparseTrip()], [photo], log: { _ in })
            XCTAssertEqual(trips[0].points.count, 3)
            XCTAssertEqual(trips[0].points[1].seg, "photo")
            let got = try Tracks.matchTrip(net, trips[0]).wayIDs
            XCTAssertFalse(got.isDisjoint(with: ways), "photo on \(side) should pull the route there: \(got)")
        }
    }

    func testPhotosThatDontFitAreLeftOut() {
        var log: [String] = []
        let a = World.ll(2, 2)
        let photos = [Photo("far", t0.adding(seconds: 120), 38.99, -77.07),
                      Photo("stopped", t0.adding(seconds: 1800), a.lat, a.lon),
                      Photo("nowhere", t0.adding(seconds: 120), nil, nil)]
        let trips = Tracks.addPhotos([sparseTrip()], photos, log: { log.append($0) })
        XCTAssertEqual(trips[0].points.count, 2)
        XCTAssertEqual(log, ["  Photos with a location: 0 added to the trips they were taken on; 1 taken while stopped "
                             + "or outside these trips; 1 off the trip's path at the time (left out)."])
    }

    func testLineOnlyNeedsNoDownloads() throws {
        let route = TrackFixtures.walkPoints([(0, 0), (0, 3), (4, 3)], 250)
        let items: [[String: Any]] = route.enumerated().map { i, p in
            ["point": String(format: "%.7f°, %.7f°", p.lat, p.lon), "time": String(format: "2026-10-30T09:%02d:00-04:00", i)]
        }
        let data: [String: Any] = ["semanticSegments": [
            ["startTime": "2026-10-30T09:00:00-04:00", "endTime": "2026-10-30T17:00:00-04:00", "timelinePath": items]]]
        try JSONSerialization.data(withJSONObject: data).write(to: path("Timeline.json"))
        let a = World.ll(0, 1.2)
        _ = try photoList([("IMG_10", 2.5, a.lat, a.lon), ("IMG_11", 4.5, nil, nil), ("IMG_12", 300, nil, nil)])
        let (code, out, p) = runMain(["--track", "Timeline.json", "--date", "2026-10-30", "--photos", "p.csv", "--line-only"])
        XCTAssertEqual(code, 0, out)
        XCTAssertEqual(p, "track_2026-10-30_line.kml")
        XCTAssertTrue(fakes.queries.isEmpty, "a line needs no downloads")
        XCTAssertTrue(out.contains("Line: \(route.count) point(s), 2 photo(s); 1 photo(s) without a location were too far"), out)
        let text = try String(contentsOf: path(p!), encoding: .utf8)
        XCTAssertTrue(text.contains("<name>IMG_10</name><description>Taken 09:02:30, location from the photo. "
                                    + "Between the points at 09:01:00 and 09:02:00.</description>"), text)
        XCTAssertTrue(text.contains("Taken 09:04:30, no location in the photo, so placed on the line by time."))
        XCTAssertFalse(text.contains("IMG_12"))
    }

    func testMinuteTimesPlacePhotosWhereTheyFit() {
        func pts(_ seconds: Double) -> [TrackPoint] {
            [0.0, 1, 2, 3].enumerated().map { m, c in
                let q = World.ll(0, c)
                return TrackPoint(t0.adding(seconds: Double(m) * 60 + seconds), q.lat, q.lon, nil, nil, "x")
            }
        }
        let at = World.ll(0, 1.5)
        let photo = Photo("IMG_1", t0.adding(seconds: 140), at.lat, at.lon)
        XCTAssertEqual(Tracks.photoSlot(pts(0), photo), 2, "between the 09:01 and 09:02 points, where it is")
        XCTAssertEqual(Tracks.photoSlot(pts(7), photo), 3, "exact times: after 09:02:07, as taken")
        XCTAssertEqual(Tracks.timeSlack(pts(0)[0]), 60)
        XCTAssertEqual(Tracks.timeSlack(pts(7)[0]), 0)
        let t = Tracks.addPhotos([Trip("drive", pts(0))], [photo], log: { _ in })
        XCTAssertEqual(t[0].points.map(\.seg), ["x", "x", "photo", "x", "x"])
        var far = photo
        let back = World.ll(0, 0.5)
        far.lat = back.lat; far.lon = back.lon
        var log: [String] = []
        let t2 = Tracks.addPhotos([Trip("drive", pts(7))], [far], log: { log.append($0) })
        XCTAssertEqual(t2[0].points.count, 4)
        XCTAssertTrue(log[0].contains("1 off the trip's path"), log[0])
    }

    func testPhotosGoWithTrackOnly() throws {
        XCTAssertEqual(runMain(["--road", "x", "--state", "DC", "--line"]).0, 2)
        XCTAssertEqual(runMain(["--road", "x", "--state", "DC", "--photos", "p.csv"]).0, 2)
        try "x".write(to: path("t.json"), atomically: true, encoding: .utf8)
        let (code, out, _) = runMain(["--track", "t.json", "--photos", "pics", "--line-only"])
        XCTAssertEqual(code, 1)
        XCTAssertTrue(out.contains("Photos: can't find pics."), out)
        XCTAssertEqual(RoadToKML.batchRowArgs([("photos", "a; b"), ("line", "yes"), ("line_only", "no")]),
                       ["--photos", "a", "b", "--line"])
    }
}
