import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import XCTest
#if canImport(FormsCheck)
@testable import FormsCheck
#endif

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private func pt(_ s: TimeInterval, _ lat: Double, _ lon: Double, seg: Int = 0) -> TrackPoint {
    TrackPoint(segment: seg, time: t0.addingTimeInterval(s), latitude: lat, longitude: lon, horizontalAccuracy: 5,
               altitude: nil, verticalAccuracy: nil, speed: nil, speedAccuracy: nil, course: nil, courseAccuracy: nil,
               activity: nil)
}

final class RecordingLogTests: XCTestCase {
    let boot = t0.addingTimeInterval(-86400)
    let expiry = t0.addingTimeInterval(5 * 86400)

    func beat(_ s: TimeInterval, boot: Date? = nil, expiry: Date?? = nil, build: String = "1.0 (1)") -> Interruption.Heartbeat {
        Interruption.Heartbeat(time: t0.addingTimeInterval(s), boot: boot ?? self.boot,
                               expiry: expiry ?? self.expiry, build: build)
    }

    func cause(_ last: Interruption.Heartbeat?, bootNow: Date? = nil, expiryNow: Date?? = nil, build: String = "1.0 (1)",
               access: Bool = false, now: TimeInterval = 3600) -> String {
        Interruption.cause(last: last, bootNow: bootNow ?? boot, expiryNow: expiryNow ?? expiry, buildNow: build,
                           waitedForLocationAccess: access, now: t0.addingTimeInterval(now))
    }

    func testCauses() {
        XCTAssertTrue(cause(beat(0)).hasPrefix("iOS closed Waytrace"))
        XCTAssertTrue(cause(beat(0), bootNow: t0.addingTimeInterval(1800)).hasPrefix("The phone was off or restarted"))
        XCTAssertTrue(cause(beat(0), bootNow: boot.addingTimeInterval(2)).hasPrefix("iOS closed"), "boot time read twice wobbles a little")
        XCTAssertTrue(cause(beat(0), expiryNow: expiry.addingTimeInterval(7 * 86400)).hasPrefix("Waytrace was re-signed"))
        let expired = beat(0, expiry: t0.addingTimeInterval(600))
        XCTAssertTrue(cause(expired, expiryNow: t0.addingTimeInterval(7 * 86400)).hasPrefix("Waytrace's signing ran out"))
        XCTAssertEqual(cause(beat(0), access: true), "Location access was off")
        XCTAssertEqual(cause(beat(0), build: "1.0 (2)"), "Waytrace was updated")
        XCTAssertEqual(cause(nil), "Waytrace was reinstalled or updated")
    }

    func testGapDescription() {
        var g = RecordingLog.Gap(from: t0, to: t0.addingTimeInterval(17 * 60), cause: "The phone was off or restarted")
        XCTAssertEqual(Interruption.describe(g), "17-minute gap: the phone was off or restarted.")
        g.before = .init(latitude: 38.90, longitude: -77.0, time: t0)
        g.after = .init(latitude: 38.94, longitude: -77.0, time: g.to)
        XCTAssertEqual(g.distance ?? 0, 4448, accuracy: 2)
        XCTAssertEqual(Interruption.describe(g), "17-minute gap: the phone was off or restarted; moved 4.4 km meanwhile.")
        g.to = t0.addingTimeInterval(2 * 3600 + 5 * 60)
        XCTAssertTrue(Interruption.describe(g).hasPrefix("2 h 5 min gap"))
    }

    func testRests() {
        var log = RecordingLog()
        log.restStarted(at: t0)
        log.restEnded(at: t0.addingTimeInterval(600), wokeBy: "12 steps")
        log.restStarted(at: t0.addingTimeInterval(900))
        log.restEnded(at: t0.addingTimeInterval(1500), wokeBy: "the GPS check found you 300 m away")
        log.restStarted(at: t0.addingTimeInterval(2000))
        log.restEnded(at: t0.addingTimeInterval(2100), wokeBy: "15 steps")
        log.restEnded(at: t0.addingTimeInterval(2200), wokeBy: "motion: driving")    // nothing open: ignored
        XCTAssertEqual(log.restedTime, 1300)
        XCTAssertEqual(log.wakeCounts.map(\.reason), ["steps", "5-minute GPS check"])
        XCTAssertEqual(log.wakeCounts.map(\.count), [2, 1])
        XCTAssertEqual(log.lateWakes.count, 1)
    }

    func testLostSignals() throws {
        var log = RecordingLog()
        log.signalFound(at: t0)                     // nothing open: ignored
        log.signalLost(at: t0)
        log.signalFound(at: t0.addingTimeInterval(600))
        log.signalLost(at: t0.addingTimeInterval(1000))
        XCTAssertEqual(log.lostTime, 600)
        XCTAssertTrue(log.isResting(at: t0.addingTimeInterval(300)), "the GPS is off but for its looks")
        XCTAssertFalse(log.isResting(at: t0.addingTimeInterval(700)))
        XCTAssertTrue(log.isResting(at: t0.addingTimeInterval(1100)))
        XCTAssertEqual(try JSONDecoder().decode(RecordingLog.self, from: JSONEncoder().encode(log)), log)
        XCTAssertEqual(try JSONDecoder().decode(RecordingLog.self, from: Data(#"{"gaps":[],"rests":[]}"#.utf8)).lost, [], "an older log")
    }

    func testSaveAndLoad() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rec = dir.appendingPathComponent("2026-11-16_08-00-00.csv")
        XCTAssertEqual(RecordingLog.url(for: rec).lastPathComponent, "2026-11-16_08-00-00.log.json")
        XCTAssertEqual(RecordingLog.load(for: rec), RecordingLog(), "no file yet")
        var log = RecordingLog()
        log.gaps.append(.init(from: t0, to: t0.addingTimeInterval(900), cause: "x"))
        log.restStarted(at: t0)
        log.save(for: rec)
        XCTAssertEqual(RecordingLog.load(for: rec), log)
    }

    func testGapsInKML() throws {
        var g = RecordingLog.Gap(from: t0.addingTimeInterval(60), to: t0.addingTimeInterval(1200), cause: "iOS closed Waytrace")
        g.before = .init(latitude: 38.90, longitude: -77.0, time: g.from)
        g.after = .init(latitude: 38.91, longitude: -77.01, time: g.to)
        let pts = [pt(0, 38.9, -77.0), pt(60, 38.9, -77.0), pt(1200, 38.91, -77.01, seg: 1)]
        let kml = Exporter.kml([ExportTrack(name: "t", points: pts, gaps: [g])], title: "t")
        XCTAssertTrue(kml.contains("<name>Gaps (1)</name>"))
        XCTAssertTrue(kml.contains("<coordinates>-77.0000000,38.9000000 -77.0100000,38.9100000</coordinates>"))
        XCTAssertTrue(kml.contains("<Data name=\"minutes\"><value>19</value></Data>"))
        XCTAssertNoThrow(try XMLParserCheck.parse(kml))
        XCTAssertFalse(Exporter.kml([ExportTrack(name: "t", points: pts)], title: "t").contains("Gaps"))
        // Lines only: a gap without a point on both sides isn't in the KML.
        var h = g
        h.after = nil
        let two = Exporter.kml([ExportTrack(name: "t", points: pts, gaps: [h, g])], title: "t")
        XCTAssertEqual(two, kml)
        XCTAssertFalse(Exporter.kml([ExportTrack(name: "t", points: pts, gaps: [h])], title: "t").contains("Gaps"))
        XCTAssertFalse(kml[kml.range(of: "<name>Gaps")!.lowerBound...].contains("<Point>"))
    }
}

final class ExpiryReminderTests: XCTestCase {
    let expiry = t0.addingTimeInterval(5 * 86400)

    func testBothRemindersAhead() {
        let r = SigningInfo.reminders(expiry: expiry, now: t0, alreadyWarnedNow: false)
        XCTAssertEqual(r, [.init(kind: .day, at: expiry.addingTimeInterval(-86400)),
                           .init(kind: .lastCall, at: expiry.addingTimeInterval(-3 * 3600))])
    }

    func testOpenedInTheLastDay() {
        let now = expiry.addingTimeInterval(-10 * 3600)
        XCTAssertEqual(SigningInfo.reminders(expiry: expiry, now: now, alreadyWarnedNow: false),
                       [.init(kind: .day, at: now.addingTimeInterval(5)), .init(kind: .lastCall, at: expiry.addingTimeInterval(-3 * 3600))])
        XCTAssertEqual(SigningInfo.reminders(expiry: expiry, now: now, alreadyWarnedNow: true),
                       [.init(kind: .lastCall, at: expiry.addingTimeInterval(-3 * 3600))], "the right-away warning only once")
        let late = expiry.addingTimeInterval(-3600)
        XCTAssertEqual(SigningInfo.reminders(expiry: expiry, now: late, alreadyWarnedNow: true), [])
        XCTAssertEqual(SigningInfo.reminders(expiry: expiry, now: expiry.addingTimeInterval(1), alreadyWarnedNow: false), [])
    }

    func testBannerAndResign() {
        XCTAssertFalse(SigningInfo.isExpiringSoon(expiry: expiry, now: t0))
        XCTAssertTrue(SigningInfo.isExpiringSoon(expiry: expiry, now: expiry.addingTimeInterval(-3600)))
        XCTAssertFalse(SigningInfo.isExpiringSoon(expiry: expiry, now: expiry.addingTimeInterval(60)))
        XCTAssertTrue(SigningInfo.wasResigned(previous: expiry, current: expiry.addingTimeInterval(5 * 86400)))
        XCTAssertFalse(SigningInfo.wasResigned(previous: expiry, current: expiry))
        XCTAssertFalse(SigningInfo.wasResigned(previous: nil, current: expiry), "first launch of this version")
    }
}

final class DailyPhotoTests: XCTestCase {
    // Two recordings that day: 0–10 min walking north, and 60–70 min.
    let morning = (0...10).map { pt(Double($0) * 60, 38.900 + Double($0) * 0.001, -77.0) }
    let later = (60...70).map { pt(Double($0) * 60, 39.000 + Double($0 - 60) * 0.001, -77.0) }

    func photo(_ s: TimeInterval, _ name: String, lat: Double? = nil, lon: Double? = nil) -> PhotoInfo {
        PhotoInfo(id: name, fileName: name, taken: t0.addingTimeInterval(s), latitude: lat, longitude: lon)
    }

    func testOnlyPhotosTakenDuringARecording() {
        let photos = [photo(90, "IMG_0001.HEIC", lat: 38.95, lon: -77.02), photo(30 * 60, "IMG_0002.HEIC", lat: 38.97, lon: -77.0),
                      photo(65 * 60 + 30, "IMG_0003.HEIC"), photo(90, "IMG_0001.HEIC", lat: 38.95, lon: -77.02)]
        let (m, u) = PhotoPlacer.place(photos, onEach: [morning, later])
        XCTAssertEqual(m.map(\.photo.fileName), ["IMG_0001.HEIC", "IMG_0003.HEIC"], "the one between recordings is left out")
        XCTAssertEqual(m[1].latitude, 39.0055, accuracy: 1e-9, "placed between the points either side")
        XCTAssertEqual(u, [])
    }

    func testNeighbors() {
        let (b, a) = PhotoPlacer.neighbors(at: t0.addingTimeInterval(90), in: morning)
        XCTAssertEqual(b?.time, t0.addingTimeInterval(60))
        XCTAssertEqual(a?.time, t0.addingTimeInterval(120))
        XCTAssertNil(PhotoPlacer.neighbors(at: t0.addingTimeInterval(-10), in: morning).before)
    }
}

final class BatteryLogTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func s(_ minutes: Double, _ level: Double, charging: Bool = false, low: Bool = false) -> RecordingLog.BatterySample {
        RecordingLog.BatterySample(time: t0.addingTimeInterval(minutes * 60), level: level, charging: charging, lowPower: low)
    }

    func testOnlyChangesAreNoted() {
        var log = RecordingLog()
        XCTAssertTrue(log.noteBattery(s(0, 0.9)))
        XCTAssertFalse(log.noteBattery(s(1, 0.9)), "nothing changed")
        XCTAssertTrue(log.noteBattery(s(2, 0.9), force: true), "start, stop and rests always count")
        XCTAssertTrue(log.noteBattery(s(3, 0.85)))
        XCTAssertTrue(log.noteBattery(s(4, 0.85, low: true)), "Low Power Mode turned on")
        XCTAssertFalse(log.noteBattery(s(5, -1)), "level unknown")
        XCTAssertEqual(log.battery.count, 4)
    }

    func testOldLogsStillLoad() throws {
        let old = #"{"gaps":[],"rests":[{"from":1800000000,"to":1800000600,"wokeBy":"12 steps"}]}"#
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        let log = try d.decode(RecordingLog.self, from: Data(old.utf8))
        XCTAssertEqual(log.rests.count, 1)
        XCTAssertEqual(log.battery, [])
        XCTAssertNil(log.batteryReport, "no samples, no report")
    }

    func testReport() throws {
        var log = RecordingLog()
        // 0–60 min GPS on: 100% -> 95%. 60–120 resting: 95% -> 94%. 120–150 on the charger.
        // 150–210 on: 99% -> 95%.
        log.rests = [RecordingLog.Rest(from: t0.addingTimeInterval(3600), to: t0.addingTimeInterval(7200), wokeBy: "motion: walking")]
        for x in [s(0, 1.0), s(60, 0.95), s(120, 0.94), s(121, 0.94, charging: true), s(150, 0.99, charging: true),
                  s(151, 0.99), s(210, 0.95, low: true)] {
            log.noteBattery(x, force: true)
        }
        let r = try XCTUnwrap(log.batteryReport)
        XCTAssertEqual(r.used, 0.05 + 0.01 + 0.04, accuracy: 1e-9)
        // The minutes plugging in and unplugging count as charger time.
        XCTAssertEqual(r.onBattery, (60 + 60 + 59) * 60, accuracy: 1e-6)
        XCTAssertEqual(r.charging, (1 + 29 + 1) * 60, accuracy: 1e-6)
        XCTAssertEqual(r.perHour!, 0.10 / (179.0 / 60), accuracy: 1e-9)
        XCTAssertEqual(r.perHourResting!, 0.01, accuracy: 1e-9)
        XCTAssertEqual(r.perHourActive!, 0.09 / (119.0 / 60), accuracy: 1e-9)
        XCTAssertTrue(r.lowPower)
        XCTAssertEqual(r.first, 1.0)
        XCTAssertEqual(r.last, 0.95)
    }

    func testShortRecordingsGiveNoRates() throws {
        var log = RecordingLog()
        log.noteBattery(s(0, 0.8))
        log.noteBattery(s(20, 0.75))
        let r = try XCTUnwrap(log.batteryReport)
        XCTAssertEqual(r.used, 0.05, accuracy: 1e-9)
        XCTAssertNil(r.perHour, "under half an hour")
        XCTAssertNil(r.perHourResting)
    }
}

final class WatchTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_798_000_000)
    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

    func testTheStoppedWarningIsPutOffWhileRunning() {
        var w = Watchdog()
        XCTAssertEqual(w.tick(now: at(0), resting: false), 20 * 60)
        XCTAssertNil(w.tick(now: at(0.25), resting: false))
        XCTAssertNil(w.tick(now: at(4.9), resting: false))
        XCTAssertEqual(w.tick(now: at(5), resting: false), 20 * 60)
        XCTAssertEqual(w.tick(now: at(5.25), resting: true), 12 * 3600, "resting: set again straight away")
        XCTAssertEqual(w.tick(now: at(5.5), resting: false), 20 * 60)
    }

    func testARestIsWatchedCloserOnceItRunsThroughOne() throws {
        var w = Watchdog()
        var set: [TimeInterval] = []
        for i in 0...280 { if let t = w.tick(now: at(Double(i) / 4), resting: true) { set.append(t / 3600) } }     // 70 minutes
        XCTAssertEqual(set, Array(repeating: 12, count: 12) + [1, 1, 1])
        w = try JSONDecoder().decode(Watchdog.self, from: JSONEncoder().encode(w))
        XCTAssertEqual(w.tick(now: at(1000), resting: true), 3600, "remembered")
        XCTAssertEqual(w.tick(now: at(1500), resting: true), 12 * 3600, "suspended for hours this time: not sure any more")
        XCTAssertEqual(w.tick(now: at(1501), resting: false), 20 * 60, "on the move that changes nothing")
    }

    func testBeingSuspendedOnTheMoveIsntStopping() {
        var w = Watchdog()
        _ = w.tick(now: at(0), resting: false)
        XCTAssertEqual(w.tick(now: at(50), resting: false), 100 * 60, "iOS held it for 50 minutes: allow twice that")
        w.stopped()
        XCTAssertEqual(w.tick(now: at(5000), resting: false), 100 * 60, "time between recordings doesn't count")
        XCTAssertEqual(w.tick(now: at(6000), resting: false), 6 * 3600, "at most")
        w.stopped()
        XCTAssertEqual(w.tick(now: at(6000 + 15 * 1440), resting: false), 20 * 60, "forgotten after two weeks")
    }

    func testBackupTrouble() {
        var b = BackupWatch()
        XCTAssertFalse(b.result(ok: false, now: at(0)))
        XCTAssertFalse(b.result(ok: false, now: at(60)))
        XCTAssertFalse(b.result(ok: true, now: at(120)))
        XCTAssertFalse(b.result(ok: false, now: at(180)), "starts over")
        XCTAssertTrue(b.result(ok: false, now: at(180 + 1440)), "a day")
        XCTAssertFalse(b.result(ok: false, now: at(180 + 2880)), "said so already")
        XCTAssertTrue(b.result(ok: false, now: at(180 + 5 * 1440)))
        var lost = BackupWatch()
        XCTAssertTrue(lost.result(ok: false, urgent: true, now: at(0)), "won't come right by itself")
        XCTAssertFalse(lost.result(ok: false, urgent: true, now: at(5)))
    }
}

final class SightingTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_798_000_000)
    private func spot(_ minutes: Double, _ north: Double = 0) -> RecordingLog.Spot {
        .init(latitude: 38.85 + north, longitude: -77.04, time: t0.addingTimeInterval(minutes * 60))
    }

    func testOneForEachPlaceWithTheLastTimeThere() throws {
        var log = RecordingLog()
        log.sighted(spot(0))
        XCTAssertEqual(log, RecordingLog(), "the GPS is on")
        log.restStarted(at: t0)
        log.sighted(spot(5))
        log.sighted(spot(10, 0.0005))
        XCTAssertEqual(log.rests[0].seen, [spot(10, 0.0005)])
        log.restEnded(at: t0.addingTimeInterval(700), wokeBy: "12 steps")
        log.sighted(spot(12))
        XCTAssertEqual(log.allSeen.count, 1)
        log.signalLost(at: t0.addingTimeInterval(800))
        log.sighted(spot(20))
        log.sighted(spot(200, 3))
        log.signalFound(at: t0.addingTimeInterval(13000))
        XCTAssertEqual(log.lost[0].seen, [spot(20), spot(200, 3)])
        XCTAssertEqual(log.allSeen, [spot(10, 0.0005), spot(20), spot(200, 3)])
        XCTAssertEqual(try JSONDecoder().decode(RecordingLog.self, from: JSONEncoder().encode(log)), log)
        log.signalLost(at: t0.addingTimeInterval(14000))
        for i in 0..<80 { log.sighted(spot(300 + Double(i), Double(i) * 0.1)) }
        XCTAssertEqual(log.lost[1].seen?.count, 50)
    }

    func testHandedToARun() throws {
        let p = TrackPoint(segment: 0, time: t0, latitude: 38.85, longitude: -77.04, horizontalAccuracy: 5)
        func json(_ t: ExportTrack) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Exporter.records([t])) as? [String: Any])
        }
        XCTAssertNil(try json(ExportTrack(name: "a", points: [p]))["waytraceSeen"], "not in a Records.json you export")
        let seen = try XCTUnwrap(json(ExportTrack(name: "a", points: [p], seen: [spot(5)]))["waytraceSeen"] as? [[String: Any]])
        XCTAssertEqual((seen[0]["time"] as? NSNumber)?.doubleValue, 1_798_000_300)
        XCTAssertEqual((seen[0]["latitude"] as? NSNumber)?.doubleValue, 38.85)
    }
}

final class UnsavedFlightTests: XCTestCase {
    private let left = ISO8601DateFormatter().date(from: "2026-10-30T22:40:00Z")!
    private func flight(_ from: String?, _ to: String, _ reason: String = "it may have been a connection") -> UnsavedFlight {
        UnsavedFlight(from: from, to: to, left: left, landed: left.addingTimeInterval(7 * 3600), reason: reason)
    }

    func testListedUntilItsPathIsThere() {
        var u = UnsavedFlights()
        u.update(found: [flight("DCA", "SFO")], files: ["DCA-SFO UAL1 20261020.kml", "roads_2026-10-30_00-00-00.kml"], now: left)
        XCTAssertEqual(u.all.map(\.route), ["DCA to SFO"], "that one was another day")
        u.update(found: [flight("DCA", "SFO", "again")], files: [], now: left)
        XCTAssertEqual(u.all.map(\.reason), ["again"], "once, with the latest reason")
        u.update(found: [], files: ["DCA-ORD UAL512 20261030.kml"], now: left)
        XCTAssertEqual(u.all.count, 1, "half a connection")
        u.update(found: [], files: ["DCA-ORD UAL512 20261030.kml", "ORD-SFO UAL9 20261030_2.kml"], now: left)
        XCTAssertEqual(u.all, [])
        u.update(found: [flight(nil, "SFO")], files: [], now: left)
        u.update(found: [flight("DCA", "SFO")], files: [], now: left)
        XCTAssertEqual(u.all.map(\.route), ["DCA to SFO"], "the same landing, now with where it began")
        u.update(found: [], files: ["DCA-SFO UAL1 20261030.kml"], now: left)
        XCTAssertEqual(u.all, [], "a nonstop after all")
    }

    func testDismissedAndTooOld() throws {
        var u = UnsavedFlights()
        u.update(found: [flight("DCA", "SFO")], files: [], now: left)
        u.dismiss(u.all[0].id, now: left)
        u.update(found: [flight("DCA", "SFO")], files: [], now: left)
        XCTAssertEqual(u.all, [], "doesn't come back")
        u.update(found: [flight("DCA", "ORD")], files: [], now: left.addingTimeInterval(9 * 86400))
        XCTAssertEqual(try JSONDecoder().decode(UnsavedFlights.self, from: JSONEncoder().encode(u)), u)
        u.update(found: [], files: [], now: left.addingTimeInterval(10 * 86400))
        XCTAssertEqual(u.all, [])
    }

    private func asked(_ from: String?, _ to: String, _ kind: UnsavedFlight.Kind, choices: Int = 0) -> UnsavedFlight {
        var f = flight(from, to)
        f.kind = kind
        f.choices = (0..<choices).map { .init(ident: "UAL\($0 + 1)", origin: from ?? "DCA", dest: to, times: "6:40 PM to 9:10 PM", argv: ["--flight", "UAL\($0 + 1)"]) }
        return f
    }

    func testTheRecordTabAsksOnlyWhatYouCanAnswer() {
        var u = UnsavedFlights()
        XCTAssertNil(u.notice(day: { _ in "Oct 30" }))
        u.update(found: [asked("DCA", "ORD", .later), asked("ORD", "DEN", .key)], files: [], now: left)
        XCTAssertEqual(u.all.count, 2)
        XCTAssertNil(u.notice(day: { _ in "Oct 30" }), "nothing to answer")
        u.update(found: [asked("DEN", "SFO", .pick, choices: 2)], files: [], now: left)
        XCTAssertEqual(u.toAnswer.map(\.route), ["DEN to SFO"])
        XCTAssertEqual(u.notice(day: { _ in "Oct 30" })?.title, "Which flight did you take?")
        XCTAssertEqual(u.notice(day: { _ in "Oct 30" })?.detail, "DEN to SFO, Oct 30. Tap to choose it.")
        u.update(found: [asked(nil, "LAX", .cut)], files: [], now: left)
        XCTAssertEqual(u.notice(day: { _ in "Oct 30" })?.title, "2 flights need your answer")
        XCTAssertTrue(u.notice(day: { _ in "Oct 30" })!.detail.hasSuffix(". Tap to answer."))
        u.update(found: [], files: ["DEN-SFO UAL2 20261030.kml"], now: left)
        XCTAssertEqual(u.notice(day: { _ in "Oct 30" })?.detail, "To LAX, Oct 30. Tap to enter its number.", "the other one is saved")
        u.dismiss(u.toAnswer[0].id, now: left)
        XCTAssertNil(u.notice(day: { _ in "Oct 30" }))
    }

    func testAListKeptByAnEarlierBuild() throws {
        // Without `kind`, as builds up to 28 wrote it.
        let old = """
        {"all":[{"from":"DEN","to":"ORD","left":800000000,"landed":800010000,"reason":"it could be UAL1 or UAL2, so save the right one with Flight in the Roads tab","canLookUp":false,
        "choices":[{"ident":"UAL1","origin":"DEN","dest":"ORD","times":"1 PM to 4 PM","argv":["--flight","UAL1"]}]},
        {"from":"ORD","to":"DCA","left":800020000,"landed":800030000,"reason":"there's no FlightAware key","canLookUp":true,"choices":[]}],"dismissed":{}}
        """
        let u = try JSONDecoder().decode(UnsavedFlights.self, from: Data(old.utf8))
        XCTAssertEqual(u.toAnswer.map(\.route), ["DEN to ORD"])
        XCTAssertEqual(u.toAnswer[0].why, "Your recording doesn't quite fit this flight. If you took it, tap it.")
    }

    func testWhyItAsks() {
        XCTAssertTrue(asked("DCA", "SFO", .connection).why.hasPrefix("It looks like you changed planes"))
        XCTAssertTrue(asked("DCA", "SFO", .connection, choices: 1).why.hasPrefix("It took longer than a nonstop flight"))
        XCTAssertEqual(asked("DCA", "SFO", .pick, choices: 2).why, "More than one flight fits your recording. Tap the one you took.")
        XCTAssertEqual(asked(nil, "SFO", .cut).why, "It took off before the recording began, so save it by its number.")
        var lost = asked("DCA", "SFO", .failed)
        lost.reason = "FlightAware has no flight like that"
        XCTAssertEqual(lost.why, "FlightAware has no flight like that.")
        XCTAssertEqual(lost.notice(day: "Oct 30").title, "A flight couldn't be saved")
        // The same from an earlier build's list.
        lost.kind = nil
        XCTAssertEqual(lost.notice(day: "Oct 30").detail, "DCA to SFO, Oct 30. Tap to see why.")
        var cut = flight(nil, "SFO", "it took off before this recording began, so save it with Flight in the Roads tab")
        cut.canLookUp = true
        XCTAssertTrue(cut.needsAnswer)
        XCTAssertTrue(flight("DCA", "SFO").why.hasPrefix("It looks like you changed planes"))
    }

    func testOneReminderInTime() {
        let f = flight("DCA", "SFO")
        XCTAssertEqual(f.reminder(now: left), left.addingTimeInterval(8 * 86400))
        XCTAssertEqual(f.reminder(now: left.addingTimeInterval(9 * 86400)), left.addingTimeInterval(9.5 * 86400))
        XCTAssertNil(f.reminder(now: left.addingTimeInterval(9.8 * 86400)))
    }
}

final class RunLogFileTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_798_000_000)

    func testRoundTrip() {
        var log = RunLogFile(label: "Roads traveled: Dec 23, 2026 at 12:00 AM", started: start)
        XCTAssertEqual(log.status, RunLogFile.running)
        log.status = "finished"
        let text = log.text(command: "road_to_kml.py --track a.csv", lines: ["", "  Saved: x.kml", "Done."], ended: start.addingTimeInterval(61))
        XCTAssertFalse(log.name.contains(":"))
        XCTAssertEqual(RunLogFile(name: log.name, text: text), log)
        XCTAssertEqual(RunLogFile.lines(of: text), ["", "  Saved: x.kml", "Done."])
        XCTAssertNil(RunLogFile(name: "notes.txt", text: text))
    }

    func testOldOnesGo() {
        let names = (0..<5).map { RunLogFile(label: "GPS history", started: start.addingTimeInterval(3600 * Double($0))).name }
        XCTAssertEqual(RunLogFile.old(names.shuffled() + ["notes.txt"], most: 3), Array(names.prefix(2)))
    }
}
