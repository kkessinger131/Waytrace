import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import XCTest
#if canImport(FormsCheck)
@testable import FormsCheck
#endif

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private func pt(_ s: TimeInterval, _ lat: Double, _ lon: Double, seg: Int = 0, activity: String? = nil) -> TrackPoint {
    pt(at: t0.addingTimeInterval(s), lat, lon, seg: seg, activity: activity)
}

private func pt(at time: Date, _ lat: Double, _ lon: Double, seg: Int = 0, activity: String? = nil) -> TrackPoint {
    TrackPoint(segment: seg, time: time, latitude: lat, longitude: lon, horizontalAccuracy: 5,
               altitude: nil, verticalAccuracy: nil, speed: nil, speedAccuracy: nil, course: nil, courseAccuracy: nil,
               activity: activity)
}

private func photo(_ s: TimeInterval, _ name: String, lat: Double? = nil, lon: Double? = nil) -> PhotoInfo {
    PhotoInfo(id: name, fileName: name, taken: t0.addingTimeInterval(s), latitude: lat, longitude: lon)
}

final class PhotoPlacerTests: XCTestCase {
    // A walk north 0.001° (≈111 m) a minute for 10 minutes, a 30-minute stop, then on again.
    let walk: [TrackPoint] = (0...10).map { pt(Double($0) * 60, 38.900 + Double($0) * 0.001, -77.0) }
        + [pt(10 * 60 + 30 * 60, 38.9102, -77.0), pt(41 * 60 + 60, 38.912, -77.0)]

    func testOwnLocationWins() {
        let (m, u) = PhotoPlacer.place([photo(90, "IMG_1.HEIC", lat: 40, lon: -75)], on: walk)
        XCTAssertEqual(u, [])
        XCTAssertEqual(m.count, 1)
        XCTAssertEqual(m[0].source, .photo)
        XCTAssertEqual(m[0].latitude, 40)
    }

    func testPlacedBetweenPointsByTime() throws {
        let (m, _) = PhotoPlacer.place([photo(90, "IMG_2.HEIC")], on: walk)
        let one = try XCTUnwrap(m.first)
        XCTAssertEqual(one.latitude, 38.9015, accuracy: 1e-9)
        XCTAssertEqual(one.source, .track(gap: 30))
    }

    func testDuringAStopItStaysWhereYouStopped() throws {
        // 10 minutes into the 30-minute stop: still at the 10:00 point, not part way along.
        let (m, _) = PhotoPlacer.place([photo(20 * 60, "IMG_3.HEIC")], on: walk)
        XCTAssertEqual(try XCTUnwrap(m.first).latitude, 38.910, accuracy: 1e-9)
        // 30 s before the next point: on the way.
        let (n, _) = PhotoPlacer.place([photo(40 * 60 - 30, "IMG_4.HEIC")], on: walk)
        XCTAssertEqual(try XCTUnwrap(n.first).latitude, 38.9101, accuracy: 1e-9)
    }

    func testBeforeAndAfterTheRecording() {
        let (m, u) = PhotoPlacer.place([photo(-180, "early"), photo(42 * 60 + 240, "late"), photo(-3600, "way before"),
                                        photo(42 * 60 + 3600, "way after")], on: walk)
        XCTAssertEqual(m.map(\.photo.fileName), ["early", "late"], "an hour out is another day's business")
        XCTAssertEqual(m[0].latitude, 38.900)
        XCTAssertEqual(m[0].source, .track(gap: 180))
        XCTAssertEqual(m[1].latitude, 38.912)
        XCTAssertEqual(u, [])
    }

    func testAcrossAnInterruptionNeedsANearbyPoint() {
        let pts = [pt(0, 38.9, -77.0, seg: 0), pt(40 * 60, 39.0, -77.0, seg: 1)]
        let (m, u) = PhotoPlacer.place([photo(20 * 60, "lost"), photo(5 * 60, "near the start")], on: pts)
        XCTAssertEqual(m.map(\.photo.fileName), ["near the start"])
        XCTAssertEqual(m[0].latitude, 38.9)
        XCTAssertEqual(u.map(\.fileName), ["lost"])
    }

    func testNullIslandIsNoLocation() {
        let (m, _) = PhotoPlacer.place([photo(90, "zero", lat: 0, lon: 0)], on: walk)
        XCTAssertNotEqual(m.first?.source, .photo)
    }

    func testPhotosInTheLineKML() throws {
        let markers = PhotoPlacer.place([photo(90, "IMG_0001.HEIC", lat: 38.95, lon: -77.01), photo(150, "IMG_<2>.HEIC")], on: walk).markers
        let kml = Exporter.kml([ExportTrack(name: "walk", points: walk)], title: "Walk & photos", photos: [markers])
        XCTAssertNoThrow(try XMLParserCheck.parse(kml))
        XCTAssertTrue(kml.contains("<name>Walk &amp; photos</name>"))
        XCTAssertTrue(kml.contains("<name>IMG_0001</name>"), "labelled by file name")
        XCTAssertTrue(kml.contains("<name>IMG_&lt;2&gt;</name>"))
        XCTAssertTrue(kml.contains("<name>Points and photos (2 photos)</name>"))
        XCTAssertTrue(kml.contains("#wtPhotoByTime"), "the one placed by time is yellow")
        XCTAssertTrue(kml.contains("location from the photo"))
        // A vertex of the line at each photo, in time order: 60 s, photo at 90 s, 120 s, photo at 150 s, 180 s.
        XCTAssertTrue(kml.contains("-77.0000000,38.9010000 -77.0100000,38.9500000 -77.0000000,38.9020000 -77.0000000,38.9025000 -77.0000000,38.9030000"))
        // Among the points, between the ones before and after it.
        let before = try XCTUnwrap(kml.range(of: "<coordinates>-77.0000000,38.9010000</coordinates>")).lowerBound
        let img = try XCTUnwrap(kml.range(of: "<name>IMG_0001</name>")).lowerBound
        let after = try XCTUnwrap(kml.range(of: "<coordinates>-77.0000000,38.9020000</coordinates>")).lowerBound
        XCTAssertTrue(before < img && img < after)

        let plain = Exporter.kml([ExportTrack(name: "walk", points: walk)], title: "Walk")
        XCTAssertTrue(plain.contains("<name>Points</name>"))
        XCTAssertFalse(plain.contains("wtPhoto"))
    }

    // MARK: Check for photos again

    /// The markers as they come back out of a KML.
    private func saved(_ m: [PhotoMarker]) -> [PhotoMarker] {
        PhotoCheck.markers(inKML: Exporter.kml([ExportTrack(name: "walk", points: walk)], title: "walk", photos: [m]))
    }

    func testPhotosReadBackFromAKML() throws {
        var film = photo(200, "IMG_0003.MOV", lat: 38.93, lon: -77.03)
        film.isVideo = true
        let m = PhotoPlacer.place([photo(90, "IMG_0001.HEIC", lat: 38.95, lon: -77.01), photo(150, "A & <b> \"c\".JPG"), film], on: walk).markers
        let back = saved(m)
        XCTAssertEqual(back.map(\.photo.fileName), ["IMG_0001.HEIC", "A & <b> \"c\".JPG", "IMG_0003.MOV"])
        XCTAssertEqual(back.map(\.photo.isVideo), [false, false, true])
        XCTAssertEqual(back.map(\.source), [.photo, .track(gap: 0), .photo])
        XCTAssertEqual(back[0].latitude, 38.95)
        XCTAssertEqual(back[0].longitude, -77.01)
        XCTAssertEqual(back[0].photo.taken.timeIntervalSince(m[0].photo.taken), 0, accuracy: 0.002)
        XCTAssertEqual(saved(back).map(\.latitude), back.map(\.latitude), "and survive another round")
        XCTAssertEqual(saved([]), [], "points aren't photos")
        XCTAssertFalse(PhotoCheck(inKML: back, found: m).changes(keepingGone: false), "nothing changed")
    }

    func testNewPhotosAreAdded() {
        let one = photo(90, "IMG_0001.HEIC", lat: 38.95, lon: -77.01), late = photo(150, "DSC_0042.JPG")
        let c = PhotoCheck(inKML: saved(PhotoPlacer.place([one], on: walk).markers), found: PhotoPlacer.place([one, late], on: walk).markers)
        XCTAssertEqual([c.new, c.changed, c.gone.count], [1, 0, 0])
        XCTAssertTrue(c.changes(keepingGone: true))
        XCTAssertEqual(c.summary(keepingGone: true, remade: true, backedUp: true), "The KML now has 2 photos and videos: 1 added. It's being backed up.")
        let same = PhotoCheck(inKML: saved(c.found), found: c.found)
        XCTAssertFalse(same.changes(keepingGone: true))
        XCTAssertEqual(same.summary(keepingGone: true, remade: false, backedUp: true), "Nothing new: the KML already has 2 photos and videos.")
        XCTAssertEqual(PhotoCheck(inKML: [], found: [], unplaced: 1).summary(keepingGone: true, remade: false, backedUp: false),
                       "No photos or videos were taken during this recording. 1 without a location couldn't be placed on the recording.")
    }

    func testPhotosGoneFromTheLibraryStayUnlessYouSaySo() {
        let one = photo(90, "IMG_0001.HEIC", lat: 38.95, lon: -77.01), two = photo(150, "IMG_0002.HEIC", lat: 38.96, lon: -77.01)
        let new = photo(100, "DSC_0042.JPG")
        let c = PhotoCheck(inKML: saved(PhotoPlacer.place([one, two], on: walk).markers), found: PhotoPlacer.place([two, new], on: walk).markers)
        XCTAssertEqual(c.gone.map(\.photo.fileName), ["IMG_0001.HEIC"])
        XCTAssertEqual(c.new, 1)
        XCTAssertEqual(c.markers(keepingGone: true).map(\.photo.fileName), ["IMG_0001.HEIC", "DSC_0042.JPG", "IMG_0002.HEIC"], "in time order")
        XCTAssertEqual(c.markers(keepingGone: false).map(\.photo.fileName), ["DSC_0042.JPG", "IMG_0002.HEIC"])
        XCTAssertTrue(c.question.hasPrefix("Waytrace can't find 1 photo "))
        XCTAssertEqual(c.summary(keepingGone: false, remade: true, backedUp: false), "The KML now has 2 photos and videos: 1 added, 1 removed.")
        let all = PhotoCheck(inKML: saved([c.gone[0]]), found: [])
        XCTAssertFalse(all.changes(keepingGone: true), "every photo cleared off the phone: nothing is lost")
        XCTAssertTrue(all.changes(keepingGone: false))
    }

    func testEditedPhotosAreUpdated() {
        let a = photo(90, "IMG_0001.HEIC"), b = photo(150, "IMG_0002.HEIC", lat: 38.96, lon: -77.01), k = photo(160, "IMG_0003.HEIC")
        let old = saved(PhotoPlacer.place([a, b, k], on: walk).markers)
        // A location was added to the first, and the second's time was corrected.
        let now = PhotoPlacer.place([photo(90, "IMG_0001.HEIC", lat: 38.97, lon: -77.02), photo(300, "IMG_0002.HEIC", lat: 38.96, lon: -77.01), k], on: walk).markers
        let c = PhotoCheck(inKML: old, found: now)
        XCTAssertEqual([c.new, c.changed, c.gone.count], [0, 2, 0])
        XCTAssertEqual(c.summary(keepingGone: true, remade: true, backedUp: false), "The KML now has 3 photos and videos: 2 updated.")
    }

    func testAnOlderKMLIsBroughtUpToDate() {
        let c = PhotoCheck(inKML: [], found: [])
        XCTAssertEqual(c.summary(keepingGone: true, remade: true, backedUp: true),
                       "No photos or videos were taken during this recording. It was remade in the app's newest layout. It's being backed up.")
        let m = PhotoPlacer.place((0..<40).map { photo(Double($0) * 7.013, "IMG_\($0).HEIC") }, on: walk).markers
        for hours in [-8, 0, 5] {
            let zone = TimeZone(secondsFromGMT: hours * 3600)!
            let kml = Exporter.kml([ExportTrack(name: "walk", points: walk)], title: "walk", photos: [m], zone: zone)
            XCTAssertEqual(PhotoCheck.zone(ofKML: kml), zone)
            XCTAssertEqual(Exporter.kml([ExportTrack(name: "walk", points: walk)], title: "walk", photos: [PhotoCheck.markers(inKML: kml)], zone: zone), kml,
                           "with its own photos and zone it comes out the same, to the letter")
        }
        XCTAssertNil(PhotoCheck.zone(ofKML: "<kml></kml>"))
    }

    func testPhotosTakenDuringAGapStayTogether() {
        // The phone died for 70 minutes; another one took photos every minute from 20 to 50.
        let pts = [pt(0, 38.9, -77.0, seg: 0), pt(60, 38.901, -77.0, seg: 0), pt(70 * 60, 39.0, -77.0, seg: 1), pt(71 * 60, 39.001, -77.0, seg: 1)]
        func photos(_ minutes: any Sequence<Int>) -> [PhotoMarker] {
            minutes.map { PhotoMarker(photo: photo(Double($0) * 60, "IMG"), latitude: 1, longitude: 2, source: .photo) }
        }
        func segments(_ m: [PhotoMarker]) -> [Int] { Exporter.lineWithPhotos(pts, m).filter { $0.latitude == 1 }.map(\.segment) }
        XCTAssertEqual(segments(photos(20...50)), Array(repeating: 0, count: 31), "one line, broken before the drive")
        XCTAssertEqual(segments(photos(40...65)), Array(repeating: 1, count: 26), "nearer the end: they lead into the drive")
        XCTAssertEqual(segments(photos([5, 6, 60, 61])), [0, 0, 1, 1], "two groups: broken between them")
        XCTAssertEqual(Exporter.lineWithPhotos(pts, photos(20...50)).map(\.time), Exporter.lineWithPhotos(pts, photos(20...50)).map(\.time).sorted())
    }

    func testPhotoVertexJoinsTheNearerStretch() {
        let pts = [pt(0, 38.9, -77.0, seg: 0), pt(60, 38.901, -77.0, seg: 0), pt(600, 38.95, -77.0, seg: 1)]
        let m = { (s: TimeInterval) in PhotoMarker(photo: photo(s, "IMG"), latitude: 1, longitude: 2, source: .photo) }
        XCTAssertEqual(Exporter.lineWithPhotos(pts, [m(30)]).map(\.segment), [0, 0, 0, 1])
        XCTAssertEqual(Exporter.lineWithPhotos(pts, [m(100)]).first { $0.latitude == 1 }?.segment, 0, "nearer the first stretch")
        XCTAssertEqual(Exporter.lineWithPhotos(pts, [m(550)]).first { $0.latitude == 1 }?.segment, 1, "nearer the second")
        XCTAssertEqual(Exporter.lineWithPhotos(pts, [m(700)]).last?.latitude, 1, "after the end, last")
    }
}

final class DefaultsAndVersionTests: XCTestCase {
    func testNewDefaults() {
        XCTAssertEqual(SamplingPolicy.defaults.interval, 10)
        XCTAssertEqual(SamplingPolicy.defaults.minDistance, 10)
        XCTAssertEqual(SamplingPolicy.defaultsSummary, "10 s, 10 m, ±50 m, drift guard on, rest after 4 min")
    }

    func testOldDefaultsMoveToTheNewOnes() {
        let k = SamplingPolicy.Key.self
        XCTAssertEqual(SamplingPolicy.migration(storedInterval: 15, storedMinDistance: 20, version: 0),
                       [k.interval: 10, k.minDistance: 10])
        XCTAssertEqual(SamplingPolicy.migration(storedInterval: 30, storedMinDistance: 20, version: 0),
                       [k.minDistance: 10], "a chosen interval stays")
        XCTAssertEqual(SamplingPolicy.migration(storedInterval: nil, storedMinDistance: nil, version: 0), [:],
                       "never set: the new defaults apply anyway")
        XCTAssertEqual(SamplingPolicy.migration(storedInterval: 15, storedMinDistance: 20, version: 2), [:],
                       "only once: 15 s chosen after the update stays")
        XCTAssertEqual(SamplingPolicy.migration(storedInterval: 15, storedMinDistance: 20, storedRestAfter: 5, version: 2),
                       [k.restAfterMinutes: 4], "the GPS now rests after 4 minutes")
        XCTAssertEqual(SamplingPolicy.migration(storedInterval: nil, storedMinDistance: nil, storedRestAfter: 10, version: 2), [:])
        XCTAssertEqual(SamplingPolicy.migration(storedInterval: nil, storedMinDistance: nil, storedRestAfter: 5, version: 3), [:],
                       "only once: 5 minutes chosen after the update stays")
    }

    func testVersionText() {
        XCTAssertEqual(AppVersion(version: "1.0", build: "57", commit: "4d5b3a5").text, "1.0 (build 57, commit 4d5b3a5)")
        XCTAssertEqual(AppVersion(version: "1.0", build: "1", commit: "").text, "1.0 (1)")
        XCTAssertEqual(AppVersion(version: "1.0", build: "1", commit: "$(WAYTRACE_COMMIT)").text, "1.0 (1)")
    }
}

/// Just enough to show the KML is well-formed.
enum XMLParserCheck {
    final class Delegate: NSObject, XMLParserDelegate {
        var error: Error?
        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { error = parseError }
    }

    static func parse(_ text: String) throws {
        let p = XMLParser(data: Data(text.utf8))
        let d = Delegate()
        p.delegate = d
        if !p.parse() { throw d.error ?? NSError(domain: "xml", code: 1) }
    }
}

final class SigningInfoTests: XCTestCase {
    func profile(expiry: String) -> Data {
        var d = Data([0x30, 0x82, 0x0f, 0x01, 0x06, 0x09])          // CMS header bytes
        d += Data((0..<300).map { UInt8($0 % 251) })
        d += Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>AppIDName</key><string>Waytrace</string>
            <key>CreationDate</key><date>2026-11-01T15:00:00Z</date>
            <key>ExpirationDate</key><date>\(expiry)</date>
            <key>Name</key><string>iOS Team Provisioning Profile</string>
        </dict>
        </plist>
        """.utf8)
        d += Data((0..<500).map { UInt8(($0 * 7) % 256) })          // signature
        return d
    }

    func testReadsTheExpiry() {
        let date = SigningInfo.expirationDate(fromProfile: profile(expiry: "2026-11-08T15:00:00Z"))
        XCTAssertEqual(date, ISO8601DateFormatter().date(from: "2026-11-08T15:00:00Z"))
        XCTAssertNil(SigningInfo.expirationDate(fromProfile: Data("not a profile".utf8)))
    }

    func testReminderTime() {
        let expiry = ISO8601DateFormatter().date(from: "2026-11-08T15:00:00Z")!
        let early = expiry.addingTimeInterval(-3 * 24 * 3600)
        XCTAssertEqual(SigningInfo.reminderDate(expiry: expiry, now: early), expiry.addingTimeInterval(-24 * 3600))
        let late = expiry.addingTimeInterval(-3600)
        XCTAssertEqual(SigningInfo.reminderDate(expiry: expiry, now: late), late.addingTimeInterval(5), "right away")
        XCTAssertNil(SigningInfo.reminderDate(expiry: expiry, now: expiry.addingTimeInterval(1)))
        XCTAssertTrue(SigningInfo.describe(expiry: expiry, now: early).hasSuffix("(in 3 days)"))
        XCTAssertTrue(SigningInfo.describe(expiry: expiry, now: late).hasSuffix("(in 1 h)"))
    }
}

final class RunSummaryTests: XCTestCase {
    func testCleanRun() {
        let t = RunSummary.make(label: "Roads traveled: Nov 8", outcome: .done, error: nil,
                                log: ["  Saved: roads_2026-11-08.kml", "Done. Open roads_2026-11-08.kml"],
                                outputs: ["/x/Road KML/roads_2026-11-08.kml"])
        XCTAssertEqual(t.title, "Road to KML finished")
        XCTAssertEqual(t.body, "Roads traveled: Nov 8\nSaved roads_2026-11-08.kml.")
        XCTAssertFalse(t.hasProblems)
    }

    func testTrackWarnings() {
        let log = ["  WARNING: part of the OSM road data is missing.", "  WARNING: part of the OSM road data is missing.",
                   "", "  WARNING: 2 trip(s) couldn't be matched to any road (re-run with --wait if the map servers were busy).",
                   "", "  Note: 3 gap(s) where a trip couldn't be followed on the road network (missing road, tunnel, or GPS jump); those stretches are left out."]
        let t = RunSummary.make(label: "Daily roads: 2026-11-08", outcome: .done, error: nil, log: log, outputs: ["a.kml"])
        XCTAssertEqual(t.title, "Road to KML finished, with problems")
        XCTAssertTrue(t.body.hasSuffix("Problems: some map data couldn't be downloaded; 2 trip(s) couldn't be matched to a road; 3 gap(s) left out."), t.body)
        XCTAssertTrue(t.hasProblems)
    }

    func testFlights() {
        let saved = RunSummary.make(label: "Daily roads: 2026-10-30", outcome: .done, error: nil,
                                    log: ["  Saved: DCA-ORD UAL512 20261030.kml", "  Saved: roads.kml"],
                                    outputs: ["/x/DCA-ORD UAL512 20261030.kml", "/x/roads.kml"])
        XCTAssertFalse(saved.hasProblems)
        let two = RunSummary.make(label: "Daily roads: 2026-10-30", outcome: .done, error: nil,
                                  log: ["  Note: 2 flight(s) could be it, and your points don't settle which. Save the right one with:"], outputs: ["a.kml"])
        XCTAssertTrue(two.body.hasSuffix("Problems: it isn't clear which flight you took, so open Waytrace to pick it."), two.body)
        let none = RunSummary.make(label: "Daily roads: 2026-10-30", outcome: .done, error: nil,
                                   log: ["  WARNING: couldn't look this flight up: FlightAware said no."], outputs: ["a.kml"])
        XCTAssertTrue(none.body.hasSuffix("Problems: a flight couldn't be looked up."), none.body)
        let changed = RunSummary.make(label: "Daily roads: 2026-10-30", outcome: .done, error: nil, log: [
            "  Note: it took 2 h 6 min longer than a nonstop flight, so it may have been a connection: if so, save each of its flights by number with --flight.",
            "  Note: no nonstop flight between those airports fits these points, so it was probably a connection. Save each of its flights by number with --flight.",
        ], outputs: ["a.kml"])
        XCTAssertTrue(changed.body.hasSuffix("Problems: a flight looks like a connection, so save each of its flights by number."), changed.body)
    }

    func testTrains() {
        let ride = "  Train: 2026-10-30 09:02 to 09:12, A to B (Red Line), 2.2 km of track."
        XCTAssertFalse(RunSummary.make(label: "x", outcome: .done, error: nil, log: [ride], outputs: ["a.kml"]).hasProblems)
        let off = RunSummary.make(label: "x", outcome: .done, error: nil,
                                  log: ["  Note: the train ride from 2026-10-30 09:02 doesn't fit any track on the map; it's left out."], outputs: ["a.kml"])
        XCTAssertTrue(off.body.hasSuffix("Problems: a train ride doesn't fit any track on the map."), off.body)
    }

    func testBatchWithFailures() {
        let t = RunSummary.make(label: "Batch: 3 rows", outcome: .failed, error: "ERROR: State not recognised: 'Atlantis'.",
                                log: ["  Row 2    OK      ...", "", "  2 succeeded, 1 failed."], outputs: ["a.kml", "c.kml"])
        XCTAssertEqual(t.title, "Road to KML failed")
        XCTAssertEqual(t.body, "Batch: 3 rows\nState not recognised: 'Atlantis'.\nSaved 2 KML files.\nAlso: 1 of 3 batch rows failed.")
    }

    func testCancelled() {
        XCTAssertEqual(RunSummary.make(label: "x", outcome: .cancelled, error: nil, log: [], outputs: []).title,
                       "Road to KML cancelled")
    }
}

final class DailyPlanTests: XCTestCase {
    var newYork: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }

    func testTwoRecordingsOnOneDayAreTwoMaps() {
        var p = DailyPlan()
        p.add(recording: "2026-11-07_09-12-44", days: ["2026-11-07"])
        p.add(recording: "2026-11-07_17-30-02", days: ["2026-11-07"])
        p.add(recording: "2026-11-06_22-00-00", days: ["2026-11-07", "2026-11-06", "2026-11-07"])
        XCTAssertEqual(p.entries.map(\.id), ["2026-11-06|2026-11-06_22-00-00", "2026-11-07|2026-11-06_22-00-00",
                                              "2026-11-07|2026-11-07_09-12-44", "2026-11-07|2026-11-07_17-30-02"])
        XCTAssertEqual(p.pendingSummary, "2026-11-06, 2026-11-07 (3 recordings)")
        let first = p.next(now: t0)!
        XCTAssertEqual(first.recording, "2026-11-06_22-00-00")
        p.setOutput("roads_2026-11-06_22-00-00.kml", for: first.id)
        XCTAssertEqual(p.reservedOutputs(except: "2026-11-07|2026-11-07_09-12-44"), ["roads_2026-11-06_22-00-00.kml"])
        XCTAssertEqual(p.reservedOutputs(except: first.id), [], "an entry doesn't block its own name")
    }

    func testQueueRetryAndGiveUp() {
        var p = DailyPlan()
        let a = "2026-11-06|2026-11-06_08-00-00", b = "2026-11-07|2026-11-07_08-00-00"
        p.add(recording: "2026-11-07_08-00-00", days: ["2026-11-07"])
        p.add(recording: "2026-11-06_08-00-00", days: ["2026-11-06"])
        XCTAssertEqual(p.next(now: t0)?.id, a)
        p.setOutput("roads_2026-11-06_08-00-00.kml", for: a)
        XCTAssertNotNil(p.failed(a, now: t0))
        XCTAssertEqual(p.next(now: t0)?.id, b, "a failed map waits")
        XCTAssertEqual(p.nextRetry(after: t0), t0.addingTimeInterval(1800))
        XCTAssertEqual(p.next(now: t0.addingTimeInterval(1800))?.id, a)
        XCTAssertNotNil(p.failed(a, now: t0))
        XCTAssertEqual(p.nextRetry(after: t0), t0.addingTimeInterval(7200))
        p.add(recording: "2026-11-06_08-00-00", days: ["2026-11-06"])          // queued again: fresh start
        XCTAssertEqual(p.next(now: t0)?.id, a)
        XCTAssertEqual(p.next(now: t0)?.output, "roads_2026-11-06_08-00-00.kml", "keeps the name it was given")
        XCTAssertNotNil(p.failed(a, now: t0))
        XCTAssertNotNil(p.failed(a, now: t0))
        XCTAssertNil(p.failed(a, now: t0), "third failure: dropped")
        XCTAssertEqual(p.entries.map(\.id), [b])
        let round = try? JSONDecoder().decode(DailyPlan.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(round, p)
        p.finished(b)
        XCTAssertTrue(p.isEmpty)
    }

    func testBusyMapServersAreTriedUntilTheMapIsComplete() {
        var p = DailyPlan()
        let a = "2026-11-06|2026-11-06_08-00-00"
        p.add(recording: "2026-11-06_08-00-00", days: ["2026-11-06"])
        let waits = (0..<6).map { _ in p.failed(a, servers: true, now: t0)!.timeIntervalSince(t0) / 3600 }
        XCTAssertEqual(waits, [0.5, 2, 6, 24, 24, 24])
        XCTAssertNil(p.entries[0].partial, "nothing was saved")
        // A map was saved with parts missing: it's still tried again, and the best one counts.
        p.failed(a, servers: true, partial: 40, now: t0)
        p.failed(a, servers: true, partial: 55, now: t0)
        XCTAssertEqual(p.entries[0].partial, 40)
        p.failed(a, servers: true, partial: 3, now: t0)
        XCTAssertEqual(p.entries[0].partial, 3)
        for _ in 0..<25 { p.failed(a, servers: true, now: t0) }
        XCTAssertTrue(p.isEmpty, "not for ever")
    }

    func testRerunsComeAfterTheDaysOwnMaps() throws {
        var p = DailyPlan()
        p.rerun(["2026-11-06_08-00-00", "2026-12-23_00-00-00", "2026-12-01_09-00-00", "2026-12-01_09-00-00"])
        XCTAssertEqual(p.rerunsLeft, 3)
        p.add(recording: "2026-12-26_00-00-00", days: ["2026-12-26"])
        p.add(recording: "2026-12-23_00-00-00", days: ["2026-12-23"])       // its own map, besides its rerun
        XCTAssertEqual(p.entries.map(\.id), ["2026-12-23|2026-12-23_00-00-00", "2026-12-26|2026-12-26_00-00-00",
                                             "2026-12-23|2026-12-23_00-00-00|rerun", "2026-12-01|2026-12-01_09-00-00|rerun",
                                             "2026-11-06|2026-11-06_08-00-00|rerun"], "newest first")
        XCTAssertEqual(p.pendingSummary, "2026-12-23, 2026-12-26")
        XCTAssertEqual(p.next(now: t0, daily: false)?.id, "2026-12-23|2026-12-23_00-00-00|rerun")
        XCTAssertEqual(p.next(now: t0, reruns: false)?.id, "2026-12-23|2026-12-23_00-00-00")
        // The map servers are down: the others wait too, but the days' own maps don't.
        p.failed("2026-12-23|2026-12-23_00-00-00|rerun", servers: true, now: t0)
        XCTAssertNil(p.next(now: t0.addingTimeInterval(1700), daily: false))
        XCTAssertNotNil(p.next(now: t0.addingTimeInterval(1800), daily: false))
        XCTAssertNotNil(p.next(now: t0, reruns: false))
        XCTAssertEqual(try JSONDecoder().decode(DailyPlan.self, from: JSONEncoder().encode(p)), p)
        // The last one says how it went.
        p.finished("2026-12-23|2026-12-23_00-00-00|rerun")
        XCTAssertNil(p.reran(.saved))
        p.finished("2026-12-01|2026-12-01_09-00-00|rerun")
        XCTAssertNil(p.reran(.empty))
        p.finished("2026-11-06|2026-11-06_08-00-00|rerun")
        XCTAssertEqual(p.reran(.saved), "Reran 2 road maps. 1 had no roads to map.")
        p.rerun(["2026-11-06_08-00-00"])
        p.stopReruns()
        XCTAssertEqual(p.entries.count, 2)
        XCTAssertNil(p.reran(.failed), "stopped: nothing to say")
    }

    func testWhichMapsCanBeRerun() {
        let maps = DailyPlan.takenNames(["roads_2026-12-23_00-00-00_2.kml", ".roads_2026-12-01_09-00-00.kml.icloud", "roads_2026-11-06.kml",
                                         "track_2026-11-10_07-30-00_Records_osm.kml", "roads_2026-12-26_08-00-00.kml", "DCA-ORD UAL512 20261030.kml"])
        let names = ["2026-12-23_00-00-00", "2026-12-23_00-00-00-2", "2026-12-01_09-00-00", "2026-11-06_08-00-00", "2026-11-10_07-30-00",
                     "2026-12-24_00-00-00", "2026-12-26_08-00-00", "notes"]
        XCTAssertEqual(Rerun.mapped(recordings: names, maps: maps, active: "2026-12-26_08-00-00"),
                       ["2026-12-23_00-00-00", "2026-12-01_09-00-00", "2026-11-10_07-30-00", "2026-11-06_08-00-00"])
        XCTAssertTrue(Rerun.question(1, build: "25").hasPrefix("Waytrace was updated to build 25. 1 recording has a road map from before"))
    }

    func testTheTimesInARecordingsKML() {
        let pts = (0..<5).map { pt(Double($0) * 60, 38.9, -77 + 0.01 * Double($0), activity: "automotive") }
        let kml = Exporter.kml([ExportTrack(name: "day", points: pts)], title: "day")
        XCTAssertEqual(Rerun.span(ofKML: kml), pts[0].time...pts[4].time)
        XCTAssertNil(Rerun.span(ofKML: "<kml></kml>"))
    }

    func testQueueFromEarlierVersionIsSplitPerRecording() throws {
        let old = #"{"days":[{"day":"2026-11-06","attempts":1},{"day":"2026-11-07","attempts":0}]}"#
        var p = try JSONDecoder().decode(DailyPlan.self, from: Data(old.utf8))
        XCTAssertEqual(p.entries.map(\.id), ["2026-11-06|*", "2026-11-07|*"])
        p.split("2026-11-06|*", into: ["2026-11-06_09-00-00", "2026-11-06_14-00-00"])
        XCTAssertEqual(p.entries.map(\.id), ["2026-11-06|2026-11-06_09-00-00", "2026-11-06|2026-11-06_14-00-00", "2026-11-07|*"])
        XCTAssertEqual(p.entries.map(\.attempts), [0, 0, 0])
    }

    func testFileNamesAreNeverReused() {
        XCTAssertEqual(DailyPlan.preferredStem(day: "2026-11-07", recording: "2026-11-07_09-12-44"), "roads_2026-11-07_09-12-44")
        XCTAssertEqual(DailyPlan.preferredStem(day: "2026-11-07", recording: "2026-11-07_09-12-44-2"), "roads_2026-11-07_09-12-44-2")
        XCTAssertEqual(DailyPlan.preferredStem(day: "2026-11-08", recording: "2026-11-07_22-00-00"), "roads_2026-11-08_00-00-00",
                       "the part after midnight")
        let stem = "roads_2026-11-07_09-12-44"
        XCTAssertEqual(DailyPlan.uniqueName(stem, taken: []), "roads_2026-11-07_09-12-44.kml")
        XCTAssertEqual(DailyPlan.uniqueName(stem, taken: ["roads_2026-11-07_09-12-44.kml"]), "roads_2026-11-07_09-12-44_2.kml")
        XCTAssertEqual(DailyPlan.uniqueName(stem, taken: ["roads_2026-11-07_09-12-44.kml", "roads_2026-11-07_09-12-44_2.kml"]),
                       "roads_2026-11-07_09-12-44_3.kml")
        XCTAssertEqual(DailyPlan.uniqueName(stem, taken: [], exists: { $0 == "roads_2026-11-07_09-12-44.kml" }),
                       "roads_2026-11-07_09-12-44_2.kml", "the file system is asked too")
        // Listing names: lowercased; a file iCloud has offloaded still counts.
        let taken = DailyPlan.takenNames(["Roads_2026-11-07_09-12-44.KML", ".roads_2026-11-07_09-12-44_2.kml.icloud", ".icloud", "notes.txt"])
        XCTAssertEqual(taken, ["roads_2026-11-07_09-12-44.kml", "roads_2026-11-07_09-12-44_2.kml", ".icloud", "notes.txt"])
        XCTAssertEqual(DailyPlan.uniqueName(stem, taken: taken), "roads_2026-11-07_09-12-44_3.kml")
        // The old one-file-per-day name is never produced again.
        XCTAssertNotEqual(DailyPlan.uniqueName(DailyPlan.preferredStem(day: "2026-11-07", recording: "2026-11-07_17-30-02"), taken: []),
                          "roads_2026-11-07.kml")
    }

    func testPointsBeforeARecording() {
        func d(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
        let evening = [pt(at: d("2026-12-22T05:59:00Z"), 41.9, -87.9), pt(at: d("2026-12-23T04:20:00Z"), 41.98, -87.9)]
        let flight = [pt(at: d("2026-12-23T06:00:10Z"), 42, -100), pt(at: d("2026-12-23T08:30:00Z"), 38.7, -121.6)]
        let got = DailyPlan.points(before: flight[0].time, from: [flight, evening])
        XCTAssertEqual(got.map(\.latitude), [41.98], "the evening before, not the night before that, nor the recording itself")
    }

    func testOneFileADayAcrossTimeZones() {
        func d(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
        func zone(_ id: String) -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: id)!; return c }
        let chicago = zone("America/Chicago"), pacific = zone("America/Los_Angeles")
        XCTAssertFalse(DailyPlan.needsNewFile(at: d("2026-12-23T05:59:00Z"), session: "2026-12-22_14-01-42", calendar: chicago))
        XCTAssertTrue(DailyPlan.needsNewFile(at: d("2026-12-23T06:00:00Z"), session: "2026-12-22_14-01-42", calendar: chicago))
        // Landed in California before and after the same midnight there: no second cut
        XCTAssertFalse(DailyPlan.needsNewFile(at: d("2026-12-23T07:30:00Z"), session: "2026-12-23_00-00-00", calendar: pacific))
        XCTAssertFalse(DailyPlan.needsNewFile(at: d("2026-12-23T08:30:00Z"), session: "2026-12-23_00-00-00", calendar: pacific))
        XCTAssertTrue(DailyPlan.needsNewFile(at: d("2026-12-24T08:00:00Z"), session: "2026-12-23_00-00-00", calendar: pacific))
        // Flying east, midnight comes early
        XCTAssertTrue(DailyPlan.needsNewFile(at: d("2026-12-24T06:00:00Z"), session: "2026-12-23_00-00-00-2", calendar: chicago))
    }

    func testPointsOfOneDayFromSeveralRecordings() {
        func d(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
        let morning = [pt(at: d("2026-10-30T13:00:00Z"), 38.9, -77.0),                // 09:00 in New York
                       pt(at: d("2026-10-30T13:01:00Z"), 38.91, -77.0, seg: 1)]
        let night = [pt(at: d("2026-10-31T03:30:00Z"), 39.0, -77.0),                  // 23:30
                     pt(at: d("2026-10-31T05:00:00Z"), 39.1, -77.0)]                  // 01:00 the next day
        XCTAssertEqual(DailyPlan.days(of: morning + night, calendar: newYork), ["2026-10-30", "2026-10-31"])
        let day = DailyPlan.points(on: "2026-10-30", from: [morning, night], calendar: newYork)
        XCTAssertEqual(day.map(\.latitude), [38.9, 38.91, 39.0])
        XCTAssertEqual(day.map(\.segment), [0, 1, 2], "recordings are never joined")
    }
}

final class BackgroundPacerTests: XCTestCase {
    final class FakeClock: @unchecked Sendable {
        var wall = 0.0, cpu = 0.0
        var slept: [Double] = []
    }

    func testHoldsTheRunToHalfACoreInTheBackground() {
        let c = FakeClock()
        let pacer = BackgroundPacer(sleep: { c.slept.append($0); c.wall += $0 }, clock: { (c.wall, c.cpu) })
        pacer.attachToCurrentThread()
        c.wall += 0.5; c.cpu += 0.5
        XCTAssertEqual(pacer.tick(), 0, "window not over yet")
        c.wall += 0.7; c.cpu += 0.7                              // flat out for 1.2 s
        XCTAssertEqual(pacer.tick(), 0, "in the foreground nothing slows down")
        pacer.inBackground = true
        c.wall += 2; c.cpu += 2
        XCTAssertEqual(pacer.tick(), 2, accuracy: 1e-9, "2 s busy -> 2 s idle")
        c.wall += 4; c.cpu += 1                                  // mostly waiting on the network
        XCTAssertEqual(pacer.tick(), 0)
        c.wall += 20; c.cpu += 20
        XCTAssertEqual(pacer.tick(), 5, "one sleep is capped")
    }

    func testOnlyTheRunsThreadIsPaced() {
        let c = FakeClock()
        let pacer = BackgroundPacer(sleep: { c.slept.append($0) }, clock: { (c.wall, c.cpu) })
        pacer.inBackground = true
        c.wall += 5; c.cpu += 5
        XCTAssertEqual(pacer.tick(), 0, "not attached")
        pacer.attachToCurrentThread()
        c.wall += 5; c.cpu += 5
        let other = Thread {
            XCTAssertEqual(pacer.tick(), 0)
        }
        other.start()
        while !other.isFinished { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(pacer.tick(), 5)
    }
}

final class ExporterTests: XCTestCase {
    func testRecordsModesBridgeShortStops() {
        let pts = ["walking", "stationary", "walking", "automotive", "stationary", "stationary"].enumerated().map {
            pt(Double($0.offset) * 15, 38.9, -77.0, activity: $0.element)
        }
        XCTAssertEqual(Exporter.recordsModes(pts), ["WALKING", "WALKING", "WALKING", "IN_VEHICLE", "STILL", "STILL"])
    }

    func testNoPointsFromWhileYouStayedPut() throws {
        // A walk, a pause in it, half an hour in one place with a fix that jumps away and back, and a drive.
        var pts = (0..<5).map { pt(Double($0) * 10, 38.9 + 0.0001 * Double($0), -77, activity: $0 == 2 ? "stationary" : "walking") }
        pts += (0..<30).map { pt(60 + 60 * Double($0), $0 == 12 ? 38.91 : 38.90042, -77.0001, activity: "stationary") }
        pts += (0..<5).map { pt(1900 + 10 * Double($0), 38.9005, -76.999 + 0.002 * Double($0), activity: "automotive") }
        XCTAssertEqual(Exporter.movingPoints(pts), Array(pts[..<5]) + Array(pts[35...]))
        let kml = Exporter.kml([ExportTrack(name: "day", points: pts)], title: "day")
        XCTAssertNoThrow(try XMLParserCheck.parse(kml))
        XCTAssertEqual(kml.components(separatedBy: "#fix</styleUrl>").count - 1, 10)
        XCTAssertFalse(kml.contains("Stationary"))
        XCTAssertFalse(kml.contains("<visibility>"))
        XCTAssertFalse(kml.contains("38.9004200"))
    }

    func testAPlaneIsntStationary() {
        // On a plane the phone may say you're sitting still.
        var pts = (0..<4).map { pt(Double($0) * 20, 38.9, -77 + 0.00001 * Double($0), activity: "stationary") }
        let air = (1..<20).map { pt(60 + 20 * Double($0), 38.9 + 0.03 * Double($0), -77, activity: "stationary") }
        pts += air + (1..<4).map { pt(440 + 60 * Double($0), 39.47, -77, activity: "stationary") }
        XCTAssertEqual(Exporter.movingPoints(pts), Array(air.dropLast()))
    }

    func testNeverMovingKeepsTheFirstAndLastPoint() throws {
        let pts = (0..<6).map { pt(Double($0) * 60, 38.9 + 0.00001 * Double($0), -77, activity: "stationary") }
        let kml = Exporter.kml([ExportTrack(name: "home", points: pts)], title: "home")
        XCTAssertNoThrow(try XMLParserCheck.parse(kml))
        XCTAssertEqual(kml.components(separatedBy: "#fix</styleUrl>").count - 1, 2)
        XCTAssertFalse(kml.contains("<LineString>"), "no line")
        let one = Exporter.kml([ExportTrack(name: "home", points: [pts[0]])], title: "home")
        XCTAssertEqual(one.components(separatedBy: "#fix</styleUrl>").count - 1, 1)
    }

    func testCSVRoundTrip() {
        let p = pt(12.345, 38.9123456, -77.0654321, seg: 2, activity: "cycling")
        XCTAssertEqual(TrackPoint(csvLine: p.csvLine)?.latitude, 38.9123456)
        XCTAssertEqual(TrackPoint(csvLine: p.csvLine)?.activity, "cycling")
        XCTAssertNil(TrackPoint(csvLine: TrackPoint.csvHeader))
    }
}

final class TurnDetectorTests: XCTestCase {
    func testUsableCourse() {
        XCTAssertEqual(TurnDetector.usableCourse(course: 90, courseAccuracy: 10, speed: 5), 90)
        XCTAssertNil(TurnDetector.usableCourse(course: -1, courseAccuracy: 10, speed: 5), "no direction")
        XCTAssertNil(TurnDetector.usableCourse(course: 90, courseAccuracy: -1, speed: 5), "direction invalid")
        XCTAssertNil(TurnDetector.usableCourse(course: 90, courseAccuracy: 45, speed: 5), "too uncertain")
        XCTAssertNil(TurnDetector.usableCourse(course: 90, courseAccuracy: 10, speed: 0.5), "too slow")
    }

    func testAngleWrapsAround() {
        XCTAssertEqual(TurnDetector.angle(350, 20), 30)
        XCTAssertEqual(TurnDetector.angle(20, 350), 30)
        XCTAssertEqual(TurnDetector.angle(0, 180), 180)
        XCTAssertEqual(TurnDetector.angle(90, 90), 0)
    }

    func testSixtyDegreesMakesATurn() {
        var t = TurnDetector()
        XCTAssertFalse(t.isTurn(course: 0), "the first usable direction becomes the reference")
        XCTAssertEqual(t.reference, 0)
        XCTAssertFalse(t.isTurn(course: 45), "a bend")
        XCTAssertFalse(t.isTurn(course: 59.9))
        XCTAssertFalse(t.isTurn(course: nil), "no usable direction: nothing to say")
        XCTAssertTrue(t.isTurn(course: 60))
        XCTAssertTrue(t.isTurn(course: 300), "60° the other way, across north")
        t.saved(course: 90)
        XCTAssertFalse(t.isTurn(course: 120), "measured from the new point")
        XCTAssertTrue(t.isTurn(course: 170))
        t.saved(course: nil)
        XCTAssertFalse(t.isTurn(course: 270), "saved while too slow: the next direction is the reference")
        XCTAssertEqual(t.reference, 270)
        t.reset()
        XCTAssertNil(t.reference)
    }
}

final class PhotoListTests: XCTestCase {
    func testPathsForDates() {
        for (spec, path) in [("2026-10-30", "Inputs/photos_2026-10-30.csv"), ("2026-10", "Inputs/photos_2026-10.csv"),
                             ("2026-10-01..2026-10-31", "Inputs/photos_2026-10-01_to_2026-10-31.csv"),
                             ("all", "Inputs/photos_all.csv")] {
            XCTAssertEqual(PhotoList.argPath(spec), path)
            XCTAssertEqual(PhotoList.dateSpec(of: path), spec)
        }
        XCTAssertNil(PhotoList.dateSpec(of: "Inputs/Timeline.json"))
        XCTAssertNil(PhotoList.dateSpec(of: "/Users/me/photos_2026.csv"), "only the lists Waytrace writes")
    }

    func testWindowHasADayToSpare() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: -4 * 3600)!
        let day = cal.date(from: DateComponents(year: 2026, month: 10, day: 30))!
        let w = PhotoList.window("2026-10-30", calendar: cal)
        XCTAssertEqual(w.lowerBound, day.addingTimeInterval(-86400))
        XCTAssertEqual(w.upperBound, day.addingTimeInterval(2 * 86400))
        let m = PhotoList.window("2026-10-01..2026-10-31", calendar: cal)
        XCTAssertEqual(m.upperBound, cal.date(from: DateComponents(year: 2026, month: 11, day: 2))!)
        XCTAssertEqual(PhotoList.window("all", calendar: cal), Date.distantPast...Date.distantFuture)
    }

    /// Map roads traveled: the recording's own days, not every photo there is.
    func testAListForOneRecording() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
        let t = Date(timeIntervalSince1970: 1_798_020_000)          // 2026-12-23 10:00:00 UTC, 02:00 there
        let argv = ["--track", "Inputs/a.json", "--date", "all", "--photos", "Inputs/photos_all.csv", "--flights"]
        XCTAssertEqual(PhotoList.argv(argv, from: t, to: t.addingTimeInterval(3600), calendar: cal)[5], "Inputs/photos_2026-12-23.csv")
        XCTAssertEqual(PhotoList.argv(argv, from: t.addingTimeInterval(-10 * 3600), to: t, calendar: cal),
                       ["--track", "Inputs/a.json", "--date", "all", "--photos", "Inputs/photos_2026-12-22_to_2026-12-23.csv", "--flights"])
        XCTAssertEqual(PhotoList.argv(["--track", "x"], from: t, to: t, calendar: cal), ["--track", "x"])
    }

    func testAMissingListNeverStopsARun() {
        let argv = ["--track", "a.json", "--photos", "Inputs/photos_all.csv", "--flights"]
        let there = PhotoList.withoutMissing(argv) { _ in true }
        XCTAssertEqual(there.argv, argv)
        XCTAssertEqual(there.missing, 0)
        let gone = PhotoList.withoutMissing(argv) { _ in false }
        XCTAssertEqual(gone.argv, ["--track", "a.json", "--flights"])
        XCTAssertEqual(gone.missing, 1)
        let mine = PhotoList.withoutMissing(["--photos", "my.csv", "Inputs/photos_2026-10-30.csv"]) { _ in false }
        XCTAssertEqual(mine.argv, ["--photos", "my.csv"], "a file you named yourself is still asked for")
    }

    func testCSV() {
        let t = Date(timeIntervalSince1970: 1_793_365_320)          // 2026-10-30 13:02:00 UTC
        var a = PhotoInfo(id: "1", fileName: "IMG_1234.HEIC", taken: t, latitude: 38.9312345, longitude: -77.0612345)
        a.accuracy = 4.7
        a.altitude = 31.25
        let b = PhotoInfo(id: "2", fileName: "IMG_1235, copy.MOV", taken: t.addingTimeInterval(60), latitude: nil,
                          longitude: nil, isVideo: true)
        XCTAssertEqual(PhotoList.csv([a, b]).components(separatedBy: "\n"), [
            "name,time,latitude,longitude,accuracy_m,altitude_m,video",
            "IMG_1234,2026-10-30T13:02:00.000Z,38.9312345,-77.0612345,4.7,31.2,0",
            "\"IMG_1235, copy\",2026-10-30T13:03:00.000Z,,,,,1",
            "",
        ])
    }
}

final class CleanupTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func rec(_ name: String, daysAgo: Double, kml: Int? = 5000) -> Cleanup.Local {
        Cleanup.Local(name: name, ended: now.addingTimeInterval(-daysAgo * 86400), kmlSize: kml)
    }

    func testOnlyOldRecordingsWithTheirKMLBackedUpGo() {
        let backup: [String: Cleanup.Backed] = [
            "a.kml": .init(size: 5000, uploaded: true),
            "b.kml": .init(size: 4000),                       // KML changed since
            "c.kml": .init(size: nil, inCloudOnly: true),
            "d.kml": .init(size: 5000, uploaded: false),      // not uploaded yet
            "e.csv": .init(size: 1000),                       // a CSV from an older backup isn't enough
        ]
        XCTAssertEqual(Cleanup.check(rec("a", daysAgo: 8), backup: backup, active: nil, now: now), .delete)
        XCTAssertEqual(Cleanup.check(rec("a", daysAgo: 6.9), backup: backup, active: nil, now: now), .tooNew)
        XCTAssertEqual(Cleanup.check(rec("a", daysAgo: 8), backup: backup, active: "a", now: now), .recording)
        XCTAssertEqual(Cleanup.check(rec("b", daysAgo: 8), backup: backup, active: nil, now: now), .notBackedUp("b.kml"))
        XCTAssertEqual(Cleanup.check(rec("c", daysAgo: 8), backup: backup, active: nil, now: now), .delete, "kept in iCloud only")
        XCTAssertEqual(Cleanup.check(rec("d", daysAgo: 8), backup: backup, active: nil, now: now), .notBackedUp("d.kml"))
        XCTAssertEqual(Cleanup.check(rec("e", daysAgo: 8), backup: backup, active: nil, now: now), .notBackedUp("e.kml"))
        XCTAssertEqual(Cleanup.check(rec("a", daysAgo: 8, kml: nil), backup: backup, active: nil, now: now), .notBackedUp("a.kml"),
                       "no current KML on the phone: never deleted")
        XCTAssertEqual(Cleanup.check(rec("z", daysAgo: 30), backup: backup, active: nil, now: now), .notBackedUp("z.kml"))
    }

    func testOnlyKMLIsBackedUp() {
        for name in ["2026-11-08_09-12-44.kml", "roads_2026-11-08_09-12-44.KML"] {
            XCTAssertTrue(Cleanup.isBackedUp(name), name)
        }
        for name in ["2026-11-08_09-12-44.csv", "2026-11-08_09-12-44.log.json", "Inputs", "notes.json",
                     "2026-11-08.gpx", ".DS_Store"] {
            XCTAssertFalse(Cleanup.isBackedUp(name), name)
        }
    }

    func testReadingTheBackupListing() {
        let p = Cleanup.backed(name: ".2026-11-08_09-12-44.csv.icloud", size: 120, notDownloaded: false, uploaded: nil)
        XCTAssertEqual(p.key, "2026-11-08_09-12-44.csv")
        XCTAssertTrue(p.value.inCloudOnly)
        let f = Cleanup.backed(name: "2026-11-08_09-12-44.KML", size: 99, notDownloaded: false, uploaded: true)
        XCTAssertEqual(f.key, "2026-11-08_09-12-44.kml")
        XCTAssertEqual(f.value, Cleanup.Backed(size: 99, inCloudOnly: false, uploaded: true))
        XCTAssertTrue(Cleanup.backed(name: "x.csv", size: 10, notDownloaded: true, uploaded: nil).value.inCloudOnly)
    }
}

final class LiveBackupTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_780_000_000)
    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    func testEveryHalfHourOnTheMove() {
        var b = LiveBackup(last: start)
        XCTAssertFalse(b.isDue(now: at(29), points: 170, stopped: false))
        XCTAssertTrue(b.isDue(now: at(30), points: 180, stopped: false))
        b.started(now: at(30), points: 180)
        XCTAssertFalse(b.isDue(now: at(45), points: 270, stopped: false))
        XCTAssertTrue(b.isDue(now: at(60), points: 360, stopped: false))
    }

    func testSoonerOnceStoppedButOnlyWithSomethingNew() {
        var b = LiveBackup(last: start)
        XCTAssertFalse(b.isDue(now: at(9), points: 40, stopped: true))
        XCTAssertTrue(b.isDue(now: at(12), points: 40, stopped: true))
        b.started(now: at(12), points: 40)
        // A night at home: nothing added, nothing copied.
        XCTAssertFalse(b.isDue(now: at(600), points: 40, stopped: true))
        XCTAssertFalse(b.isDue(now: at(600), points: 40, stopped: false))
        XCTAssertTrue(b.isDue(now: at(601), points: 41, stopped: false))
    }

    func testAnInterruptedRecordingIsCopiedStraightAway() {
        let b = LiveBackup(last: .distantPast)
        XCTAssertTrue(b.isDue(now: start, points: 1, stopped: false))
        XCTAssertFalse(b.isDue(now: start, points: 0, stopped: false))
    }
}

final class PhotoPathTests: XCTestCase {
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Chicago")!
        return c
    }
    private func date(_ s: String) -> Date {
        let f = DateFormatter()
        f.calendar = cal; f.timeZone = cal.timeZone; f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: s)!
    }

    func testWhatTheTabSays() {
        func say(_ span: PhotoPath.Span, _ shown: Int, _ unlocated: Int, limited: Bool = false) -> String {
            PhotoPath.countText(span, shown: shown, all: 8214, unlocated: unlocated, limited: limited)
        }
        XCTAssertEqual(say(.all, 8214, 3), "8214 photo(s) and video(s) with a location; 3 without one aren't shown.")
        XCTAssertEqual(say(.day, 0, 0), "0 photo(s) and video(s) with a location on this day, of 8214 in all.")
        XCTAssertEqual(say(.range, 12, 1), "12 photo(s) and video(s) with a location on these days, of 8214 in all; 1 without one aren't shown.")
        XCTAssertTrue(say(.all, 5, 0, limited: true).hasSuffix("Only the photos you've shared with Waytrace are here."))
    }

    func testTheDayToStartOn() {
        let now = date("2026-12-23 11:10")
        let start = { (taken: [Date]) in PhotoPath.startDay(today: now, taken: taken, calendar: self.cal) }
        XCTAssertEqual(start([date("2026-12-20 09:00"), date("2026-12-22 18:00")]), date("2026-12-22 18:00"))
        XCTAssertEqual(start([date("2026-12-22 18:00"), date("2026-12-23 08:00")]), now, "today has one")
        XCTAssertEqual(start([]), now)
        XCTAssertEqual(start([date("2027-01-05 08:00")]), now, "a camera with a wrong clock")
    }

    func testSpans() {
        let day = date("2026-11-20 15:00")
        let d = PhotoPath.interval(.day, day: day, from: day, to: day, calendar: cal)!
        XCTAssertEqual(d.start, date("2026-11-20 00:00"))
        XCTAssertEqual(d.end, date("2026-11-21 00:00"))
        let r = PhotoPath.interval(.range, day: day, from: date("2026-11-22 09:00"), to: date("2026-11-18 23:00"), calendar: cal)!
        XCTAssertEqual(r.start, date("2026-11-18 00:00"), "ends either way round")
        XCTAssertEqual(r.end, date("2026-11-23 00:00"))
        XCTAssertNil(PhotoPath.interval(.all, day: day, from: day, to: day, calendar: cal))
        XCTAssertEqual(PhotoPath.fileName(.day, day: day, from: day, to: day, calendar: cal), "photos_2026-11-20.kml")
        XCTAssertEqual(PhotoPath.fileName(.range, day: day, from: date("2026-11-22 09:00"), to: date("2026-11-18 09:00"), calendar: cal),
                       "photos_2026-11-18_to_2026-11-22.kml")
        XCTAssertEqual(PhotoPath.fileName(.range, day: day, from: day, to: day, calendar: cal), "photos_2026-11-20.kml")
        XCTAssertEqual(PhotoPath.fileName(.all, day: day, from: day, to: day, calendar: cal), "photos_all.kml")
    }

    func testKMLLikeExif2kml() throws {
        let pts = [
            PhotoPath.Point(name: "IMG_0002", time: date("2026-11-20 10:05"), latitude: 38.91, longitude: -77.04, altitude: 30),
            PhotoPath.Point(name: "IMG_0001", time: date("2026-11-20 10:00"), latitude: 38.90, longitude: -77.03, altitude: nil),
            PhotoPath.Point(name: "A&B", time: date("2026-11-20 10:10"), latitude: 38.92, longitude: -77.05, altitude: nil),
        ]
        XCTAssertEqual(PhotoPath.title(pts), "Photo Path - IMG_0001 to A&B")
        let kml = PhotoPath.kml(pts, title: PhotoPath.title(pts), pins: true, calendar: cal)
        XCTAssertNoThrow(try XMLParserCheck.parse(kml))
        XCTAssertTrue(kml.contains("<name>Photo Path - IMG_0001 to A&amp;B</name>"))
        XCTAssertTrue(kml.contains("<name>IMG_0001</name><description>Taken 2026-11-20 10:00:00</description>"))
        XCTAssertTrue(kml.contains("wht-circle-lv.png"))
        // The line goes in the order the photos were taken, with altitude where known.
        XCTAssertTrue(kml.contains("-77.030000,38.900000\n-77.040000,38.910000,30.0\n-77.050000,38.920000\n</coordinates>"))
        let first = try XCTUnwrap(kml.range(of: "<name>IMG_0001</name>")).lowerBound
        let second = try XCTUnwrap(kml.range(of: "<name>IMG_0002</name>")).lowerBound
        XCTAssertTrue(first < second)

        let noPins = PhotoPath.kml(pts, title: "x", pins: false, calendar: cal)
        XCTAssertFalse(noPins.contains("<Point>"))
        XCTAssertTrue(noPins.contains("<name>Route Path</name>"))
        let one = PhotoPath.kml([pts[0]], title: "x", pins: true, calendar: cal)
        XCTAssertFalse(one.contains("LineString"), "one photo: a marker, no line")
    }
}

final class RecordingSummaryTests: XCTestCase {
    func testDurationAndDistance() throws {
        // Three points 0.001° of latitude (about 111 m) apart, an hour and a half end to end.
        let pts = [0.0, 1, 2].map { i in pt(i * 2700, 38.9 + i * 0.001, -77.0) }
        let s = try XCTUnwrap(RecordingSummary(points: pts))
        XCTAssertEqual(s.duration, 5400)
        XCTAssertEqual(s.distance, Geo.length(pts))
        XCTAssertEqual(s.distance, 222, accuracy: 2)
        XCTAssertEqual(s.points, 3)
        XCTAssertNil(RecordingSummary(points: []), "an empty recording has nothing to say")
    }
}
