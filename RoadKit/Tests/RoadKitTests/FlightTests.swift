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
        XCTAssertNil(engine.flightTrouble)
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
        XCTAssertEqual(engine.flightTrouble, "DCA to ORD: it could be UAL2 or AAL9, so save the right one with Flight in the Roads tab")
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
