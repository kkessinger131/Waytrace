import Foundation
import XCTest
@testable import RoadKit

/// Flights (--flight, --flights). CrossCheckTests compares whole runs with road_flights.py's;
/// these cover the pieces and what happens when a lookup doesn't work.
final class FlightTests: EngineTestCase {
    private let dca = (lat: 38.8521, lon: -77.0377), ord = (lat: 41.9786, lon: -87.9048)
    private let takeoff = Date(timeIntervalSince1970: 1_793_372_400)      // 2026-10-30 15:00 UTC

    private func at(_ minutes: Double) -> Stamp { Stamp(takeoff.addingTimeInterval(minutes * 60), offset: 0) }

    private func way(_ k: Double) -> LatLon { (dca.lat + (ord.lat - dca.lat) * k, dca.lon + (ord.lon - dca.lon) * k) }

    /// Waiting at DCA, a 110-minute flight (with a point a minute if `air`), walking around ORD.
    private func day(air: Bool = true) -> [TrackPoint] {
        var pts = (0..<8).map { TrackPoint(at(-20 + Double($0)), dca.lat + 0.0003 * Double($0), dca.lon, 10, "WALKING") }
        if air { pts += (0...110).map { let p = way(Double($0) / 110); return TrackPoint(at(Double($0)), p.lat, p.lon, 20) } }
        return pts + (0..<8).map { TrackPoint(at(125 + Double($0)), ord.lat - 0.0003 * Double($0), ord.lon, 10, "WALKING") }
    }

    private func flight(_ ident: String, _ off: Double, _ on: Double?) -> [String: Any] {
        func place(_ iata: String, _ zone: String) -> [String: Any] { ["code": "K" + iata, "code_icao": "K" + iata, "code_iata": iata, "timezone": zone] }
        return ["ident": ident, "ident_icao": ident, "fa_flight_id": "\(ident)-1", "cancelled": false,
                "origin": place("DCA", "America/New_York"), "destination": place("ORD", "America/Chicago"),
                "actual_off": Flights.iso(at(off).date), "actual_on": on.map { Flights.iso(at($0).date) } ?? NSNull()]
    }

    private func answer(_ d: [String: Any]) -> (Int, Data) { (200, try! JSONSerialization.data(withJSONObject: d)) }

    private func track(_ off: Double, _ on: Double) -> [String: Any] {
        ["positions": (0...Int(on - off)).map { i -> [String: Any] in
            let p = way(Double(i) / (on - off))
            return ["latitude": p.lat, "longitude": p.lon, "altitude": 350, "groundspeed": 440, "update_type": "A",
                    "timestamp": Flights.iso(at(off + Double(i)).date)]
        }]
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        engine.today = { [takeoff] in takeoff.addingTimeInterval(86400) }
        engine.flightAwareKey = "secret-key"
    }

    func testAirportTable() {
        XCTAssertGreaterThan(Airport.all.count, 3900)
        XCTAssertEqual(Flights.nearAirports(41.97, -87.9).map(\.icao), ["KORD"])
        XCTAssertEqual(Flights.nearAirports(38.93, -77.07).map(\.iata), [])
        XCTAssertEqual(Flights.nearAirports(38.93, -77.07, far: true).map(\.iata), ["DCA", "IAD"])
    }

    func testFlightNumbers() {
        XCTAssertEqual(["UA 2311", "ua2311", "UAL2311", "WN0528", "9e4001", "B6 12", "N12345"].map(Flights.normalIdent),
                       ["UAL2311", "UAL2311", "UAL2311", "SWA528", "EDV4001", "JBU12", "N12345"])
    }

    func testFindingAFlight() {
        for air in [true, false] {
            let hops = Flights.findHops(day(air: air))
            XCTAssertEqual(hops.map { "\($0.origins[0].iata)-\($0.dests[0].iata)" }, ["DCA-ORD"], "points in the air: \(air)")
        }
        // A ten-hour drive between the same airports
        XCTAssertTrue(Flights.findHops((0...600).map { let p = way(Double($0) / 600); return TrackPoint(at(Double($0)), p.lat, p.lon) }).isEmpty)
        // One wild fix
        var wild = (0..<10).map { TrackPoint(at(Double($0)), dca.lat + 0.001 * Double($0), dca.lon) }
        wild[4].lat = ord.lat
        XCTAssertTrue(Flights.findHops(wild).isEmpty)
    }

    /// The phone rests at the gate, so the first point in the air comes long after the last one on
    /// the ground; the same after landing. (test_a_long_wait_at_the_gate)
    func testALongWaitAtTheGate() throws {
        func waiting(_ wait: Double, _ signal: ClosedRange<Double>) -> [TrackPoint] {
            day().compactMap { p in
                let m = p.t!.seconds(since: at(0)) / 60
                if m >= 0 && m <= 110 { return signal.contains(m) ? p : nil }
                return TrackPoint(p.t!.adding(seconds: (m < 0 ? -wait : wait) * 60), p.lat, p.lon, 10, "WALKING")
            }
        }
        for wait in [10.0, 45, 120, 240] {
            for signal in [3.0...7, 6...9, 10...13, 15...15, 97...100, 101...104, 50...50] {
                let hops = Flights.findHops(waiting(wait, signal))
                XCTAssertEqual(hops.map { "\($0.origins[0].iata)-\($0.dests[0].iata)" }, ["DCA-ORD"], "\(wait) \(signal)")
                XCTAssertTrue(hops.allSatisfy { $0.start.t! < at(0) && $0.end.t! > at(110) && !$0.air.isEmpty }, "\(wait) \(signal)")
            }
        }
        // And it's the right flight of several, by those few points.
        engine.services.flightAware = { [unowned self] url, _ in
            if url.contains("/track") { return self.answer(url.contains("UAL2-1") ? self.track(0, 110) : self.track(-60, 50)) }
            return self.answer(["flights": [["segments": [self.flight("AAL9", -60, 50)]], ["segments": [self.flight("UAL2", 0, 110)]]]])
        }
        XCTAssertEqual(try engine.findFlights(Flights.findHops(waiting(120, 10...13))), ["DCA-ORD UAL2 20261030.kml"])
    }

    /// What was still seen at the gate rules out the flight before. (test_still_seen_at_the_gate)
    func testStillSeenAtTheGate() throws {
        // On the ground until three hours before the take-off, and the phone off in the air.
        let pts = day(air: false).map { $0.t! < at(0) ? TrackPoint($0.t!.adding(seconds: -3 * 3600), $0.lat, $0.lon, 10, "WALKING") : $0 }
        var landed = true
        engine.services.flightAware = { [unowned self] url, _ in
            if url.contains("/track") { return self.answer(url.contains("UAL2-1") ? self.track(0, 110) : self.track(-90, 20)) }
            return self.answer(["flights": [["segments": [self.flight("AAL9", -90, 20)]], ["segments": [self.flight("UAL2", 0, landed ? 110 : nil)]]]])
        }
        func run(_ seen: (Double, Double)...) throws -> [String] {
            engine.flightChoices = []
            engine.flightTroubles = []
            return try engine.findFlights(Flights.stillThere(Flights.findHops(pts), seen.map { (t: at($0.0).date, lat: dca.lat + $0.1, lon: dca.lon) }))
        }
        XCTAssertEqual(try run(), [])
        XCTAssertEqual(engine.flightChoices.map(\.ident), ["AAL9", "UAL2"])
        XCTAssertEqual(try run((-25, 0.2), (-400, 0), (115, 3)), [], "somewhere else, or before the last point")
        XCTAssertEqual(engine.flightChoices.count, 2)
        XCTAssertEqual(try run((30, 0)), [], "after both took off: not settled by that")
        XCTAssertEqual(engine.flightChoices.count, 2)
        landed = false
        XCTAssertEqual(try run((-25, 0)), [])
        XCTAssertEqual(engine.flightTroubles.map(\.kind), [.again], "the one it was hasn't landed yet, for FlightAware")
        landed = true
        XCTAssertEqual(try run((-100, 0), (-25, 0.003)), ["DCA-ORD UAL2 20261030.kml"])
        XCTAssertEqual(engine.flightTroubles, [])
        XCTAssertTrue(engine.log.text.contains("  You were still at DCA at "))
    }

    func testAShortLayover() {
        let there = day(air: false)
        let on = there.map { TrackPoint($0.t!.adding(seconds: 5 * 3600), 37.6188 - 0.0002, -122.3754, 10, "WALKING") }.suffix(8)
        XCTAssertEqual(Flights.findHops(there + on).map { "\($0.origins[0].iata)-\($0.dests[0].iata)" }, ["DCA-ORD", "ORD-SFO"])
    }

    func testLandingAfterMidnight() {
        let all = day(), cut = at(60)
        let before = all.filter { $0.t! < cut }, after = all.filter { $0.t! >= cut }
        XCTAssertEqual(Flights.findHops(after, eve: before).map { $0.origins[0].iata }, ["DCA"], "found on the day it landed")
        // Alone, each part knows its own airport, and that the rest is missing.
        XCTAssertEqual(Flights.findHops(after).map { $0.origins.map(\.iata) + ["-"] + $0.dests.map(\.iata) }, [["-", "ORD"]])
        XCTAssertEqual(Flights.findHops(before).map { $0.origins.map(\.iata) + ["-"] + $0.dests.map(\.iata) }, [["DCA", "-"]])
        let ground = Flights.withoutAir(before, Flights.findHops(before))
        XCTAssertTrue(!ground.isEmpty && ground.allSatisfy { Tracks.haversine($0.lat, $0.lon, dca.lat, dca.lon) < 10_000 }, "none left in the air")
        XCTAssertTrue(Flights.findHops([TrackPoint(at(200), ord.lat, ord.lon), TrackPoint(at(201), ord.lat, ord.lon)], eve: all).isEmpty,
                      "one that landed the day before belongs to that day")
    }

    func testPointsInTheAirPickTheFlight() throws {
        var asked: [String] = []
        engine.services.flightAware = { [unowned self] url, key in
            XCTAssertEqual(key, "secret-key")
            asked.append(url)
            if url.contains("/flights/to/") {
                return self.answer(["flights": [["segments": [self.flight("UAL1", 3, 118)]], ["segments": [self.flight("UAL2", 0, 110)]],
                                                ["segments": [self.flight("UAL3", 60, 175)]]]])
            }
            return self.answer(url.contains("UAL1-1") ? ["positions": [["latitude": 30.0, "longitude": -90.0, "timestamp": Flights.iso(self.takeoff)],
                                                                       ["latitude": 35.0, "longitude": -90.0, "timestamp": Flights.iso(self.at(5).date)]]]
                               : self.track(0, 110))
        }
        let saved = try engine.findFlights(Flights.findHops(day()))
        XCTAssertEqual(saved, ["DCA-ORD UAL2 20261030.kml"])
        XCTAssertEqual(engine.flightTroubles, [])
        XCTAssertTrue(text(saved[0]).contains("<name>DCA-ORD UAL2 20261030</name>"))
        XCTAssertFalse(text(saved[0]).contains("when"))
        XCTAssertFalse(engine.log.text.contains("secret-key"))
    }

    func testTaxiingIsLeftOutAndADriveNever() {
        func pt(_ s: Double, _ north: Double, _ mode: String) -> TrackPoint { TrackPoint(at(s / 60), 40 + north / 111_320, -80, 8, mode) }
        let plane = (0..<10).map { pt(10 * Double($0), 60 * Double($0), "IN_VEHICLE") }
        let walk = (0..<10).map { pt(300 + 20 * Double($0), 540 + 25 * Double($0), "WALKING") }
        let car = (0..<80).map { pt(700 + 10 * Double($0), 800 + 150 * Double($0), "IN_VEHICLE") }
        XCTAssertEqual(Flights.taxi(plane + walk + car).t, plane[9].t)
        XCTAssertEqual(Flights.taxi(plane + car).t, plane[0].t, "straight into a car: can't tell, so nothing goes")
        XCTAssertEqual(Flights.taxi(plane).t, plane[9].t, "the recording was stopped at the gate")
    }

    func testAFlightAMinuteBehind() throws {
        for (offset, saved) in [(1.0, ["DCA-ORD UAL2 20261030.kml"]), (0.02, [])] {
            engine.services.flightAware = { [unowned self] url, _ in
                if url.contains("/flights/to/") {
                    return self.answer(["flights": [["segments": [self.flight("AAL1", offset, 111 + offset)]], ["segments": [self.flight("UAL2", 0, 110)]]]])
                }
                return self.answer(url.contains("AAL1-1") ? self.track(offset, 110 + offset) : self.track(0, 110))
            }
            XCTAssertEqual(try engine.findFlights(Flights.findHops(day())), saved, "\(offset) min behind")
        }
        XCTAssertEqual(engine.flightChoices.map(\.ident), ["UAL2", "AAL1"], "too close to call")
    }

    func testSeveralFitAndAChoiceIsOffered() throws {
        engine.services.flightAware = { [unowned self] _, _ in
            self.answer(["flights": [["segments": [self.flight("UAL2", 0, 110)]], ["segments": [self.flight("AAL9", 5, 112)]]]])
        }
        XCTAssertEqual(try engine.findFlights(Flights.findHops(day(air: false))), [])
        XCTAssertEqual(engine.flightChoices.map(\.ident), ["UAL2", "AAL9"])
        XCTAssertEqual(engine.flightChoices[0].argv, ["--flight", "UAL2", "--date", "2026-10-30", "--from", "DCA", "--to", "ORD"])
        XCTAssertEqual(FlightTrouble.words(engine.flightTroubles),
                       "Flight not saved. DCA to ORD: it could be UAL2 or AAL9, so save the right one with Flight in the Roads tab.")
        XCTAssertTrue(engine.flightTroubles[0].choose)
        XCTAssertEqual(Set(engine.flightChoices.map(\.group)), [engine.flightTroubles[0].group])
    }

    /// Two flights with several that fit each: both are named, and picking one keeps the other's.
    func testTwoFlightsToPick() throws {
        let there = day(air: false)
        let back = there.map { TrackPoint($0.t!.adding(seconds: 6 * 3600), $0.lat > 40 ? dca.lat : ord.lat, $0.lat > 40 ? dca.lon : ord.lon, 10, "WALKING") }
        engine.services.flightAware = { [unowned self] url, _ in
            let k = url.contains("KDCA/flights/to") ? 0.0 : 360.0
            return self.answer(["flights": [["segments": [self.flight(k == 0 ? "UAL2" : "UAL4", k, k + 110)]],
                                            ["segments": [self.flight(k == 0 ? "AAL9" : "AAL8", k + 5, k + 112)]]]])
        }
        XCTAssertEqual(try engine.findFlights(Flights.findHops(there + back)), [])
        let all = engine.flightChoices
        XCTAssertEqual(all.map(\.ident), ["UAL2", "AAL9", "UAL4", "AAL8"])
        XCTAssertEqual(all[1].others(in: all).map(\.ident), ["UAL4", "AAL8"])
        XCTAssertEqual(all[2].others(in: all[1].others(in: all)), [])
        let words = FlightTrouble.words(engine.flightTroubles)
        XCTAssertTrue(words.hasPrefix("2 flights not saved. DCA to ORD: it could be UAL2 or AAL9, "), words)
        XCTAssertTrue(words.contains(" ORD to DCA: it could be UAL4 or AAL8, "), words)
        engine.flightAwareKey = ""
        engine.flightTroubles = []
        XCTAssertEqual(try engine.findFlights(Flights.findHops(there + back)), [])
        XCTAssertEqual(FlightTrouble.words(engine.flightTroubles), "2 flights not saved. DCA to ORD and ORD to DCA: "
                       + "add a FlightAware key in the Roads tab's Settings to save the path.")
        XCTAssertEqual(FlightTrouble.words([]), "")
    }

    /// Far longer than a nonstop, or points that no nonstop fits: never saved as one.
    func testAConnection() throws {
        func late(_ pts: [TrackPoint], _ minutes: Double) -> [TrackPoint] {
            pts.map { p in p.t! < at(120) ? p : TrackPoint(p.t!.adding(seconds: minutes * 60), p.lat, p.lon, 10, "WALKING") }
        }
        engine.services.flightAware = { [unowned self] url, _ in
            url.contains("/flights/to/") ? self.answer(["flights": [["segments": [self.flight("UAL2", 0, 110)]]]]) : self.answer(self.track(0, 110))
        }
        XCTAssertEqual(try engine.findFlights(Flights.findHops(late(day(air: false), 60))), [])
        XCTAssertEqual(engine.flightChoices.map(\.ident), ["UAL2"])
        XCTAssertTrue(engine.log.text.contains("so it may have been a connection"), engine.log.text)
        XCTAssertFalse(engine.flightTroubles[0].choose)
        // Points in the air, going another way
        let away = late(day(), 60).map { p in p.t! > at(1) && p.t! < at(111) ? TrackPoint(p.t!, p.lat - 3, p.lon, 20) : p }
        engine.flightChoices = []
        XCTAssertEqual(try engine.findFlights(Flights.findHops(away)), [])
        XCTAssertEqual(engine.flightChoices, [])
        XCTAssertTrue(engine.log.text.contains("fits these points, so it was probably a connection"), engine.log.text)
        // A long wait at the airport, but the points in the air follow it
        XCTAssertEqual(try engine.findFlights(Flights.findHops(late(day(), 60))), ["DCA-ORD UAL2 20261030.kml"])
    }

    func testTroubleNeverStopsARun() throws {
        let hops = Flights.findHops(day())
        engine.services.flightAware = { _, _ in (401, Data("{\"title\": \"Invalid API key\"}".utf8)) }
        XCTAssertEqual(try engine.findFlights(hops), [])
        XCTAssertTrue(engine.log.text.contains("didn't accept the AeroAPI key"))
        engine.services.flightAware = { _, _ in throw NetError.timeout }
        XCTAssertEqual(try engine.findFlights(hops), [])
        XCTAssertTrue(engine.log.text.contains("couldn't reach FlightAware (timed out)"))
        engine.services.flightAware = { [unowned self] _, _ in self.answer(["flights": [["segments": [self.flight("UAL2", 0, nil)]]]]) }
        XCTAssertEqual(try engine.findFlights(hops), [])
        XCTAssertTrue(engine.log.text.contains("doesn't have its landing yet"))
        engine.flightAwareKey = ""
        engine.services.flightAware = { _, _ in XCTFail("no key, no lookup"); return (500, Data()) }
        XCTAssertEqual(try engine.findFlights(hops), [])
        engine.flightAwareKey = "k"
        engine.today = { [takeoff] in takeoff.addingTimeInterval(20 * 86400) }
        XCTAssertEqual(try engine.findFlights(hops), [])
        XCTAssertTrue(engine.log.text.contains("goes back 10 days"))
        // What the app does with each: ask for help, or try again later
        XCTAssertEqual(engine.flightTroubles.map(\.kind), [.failed, .again, .again, .noKey, .tooOld])
        XCTAssertEqual(engine.missing, MissingData(flights: 2))
        let t = engine.flightTroubles[0]
        XCTAssertEqual([t.from, t.to, t.flight], ["DCA", "ORD", "DCA to ORD"])
        XCTAssertEqual(t.left, hops[0].start.t!.date)
        XCTAssertEqual(t.landed, hops[0].end.t!.date)
    }

    func testCommandLines() {
        XCTAssertNil(RoadToKML.validate(["--flight", "UA 1", "--date", "2026-10-30"]))
        XCTAssertNil(RoadToKML.validate(["--track", "a.csv", "--flights"]))
        XCTAssertNotNil(RoadToKML.validate(["--flight", "UA 1"]))
        XCTAssertNotNil(RoadToKML.validate(["--flight", "UA 1", "--date", "2026-10"]))
        XCTAssertNotNil(RoadToKML.validate(["--flight", "UA 1", "--date", "2026-10-30", "--track", "a.csv"]))
        XCTAssertNotNil(RoadToKML.validate(["--road", "Main St", "--state", "DC", "--flights"]))
        XCTAssertEqual(RoadToKML.batchRowArgs([("flight", "UA 1"), ("date", "2026-10-30"), ("flights", "")]), ["--flight", "UA 1", "--date", "2026-10-30"])
    }
}
