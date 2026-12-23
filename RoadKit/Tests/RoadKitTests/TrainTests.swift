import Foundation
import XCTest
@testable import RoadKit

/// Train rides (Trains.swift). CrossCheckTests compares whole runs with road_trains.py's; these
/// cover the pieces.
final class TrainTests: EngineTestCase {
    private let start = Date(timeIntervalSince1970: 1_793_365_200)       // 2026-10-30 13:00 UTC

    private func pt(_ s: Double, _ at: LatLon, _ acc: Double = 9, _ mode: String = "walking") -> TrackPoint {
        TrackPoint(Stamp(start.addingTimeInterval(s), offset: -4 * 3600), at.lat, at.lon, acc,
                   ["walking": "WALKING", "automotive": "IN_VEHICLE", "running": "RUNNING"][mode])
    }

    /// Points east along the grid's first street, every so many seconds and blocks.
    private func along(_ n: Range<Int>, _ s: Double, _ every: Double, _ col: Double, _ blocks: Double) -> [TrackPoint] {
        n.map { i in pt(s + every * Double(i), World.ll(0, col + blocks * Double(i))) }
    }

    /// Walking away from the last station, west.
    private func leaving(_ s: Double) -> [TrackPoint] {
        (0..<14).map { i in
            let p = World.metro(16, -12 - 18 * Double(i))
            return pt(s + 14 * Double(i), p)
        }
    }

    /// Walking up to the first station.
    private func arriving(_ east: (Int) -> Double) -> [TrackPoint] {
        (0..<13).map { i in
            let p = World.metro(5.2 - 0.09 * Double(12 - i), east(i))
            return pt(14 * Double(i), p)
        }
    }

    /// A walk to the subway, a ride (no fixes in the tunnel but one at the station on the way)
    /// and a walk from it.
    private func subwayDay() -> [TrackPoint] {
        var pts = arriving { $0 % 2 == 0 ? -14 : -17 }
        pts.append(pt(498, World.metro(10, 22), 20))
        for i in 0..<10 {
            let p = World.metro(12.1 + 0.42 * Double(i), i % 2 == 0 ? 7 : -1)
            pts.append(pt(568 + 10 * Double(i), p, 12, i % 3 > 0 ? "automotive" : "walking"))
        }
        return pts + leaving(748)
    }

    /// The same way by car, on the road beside the tracks.
    private func carBeside() -> [TrackPoint] {
        var pts = arriving { _ in 26 }
        for i in 0..<20 {
            let p = World.metro(5.25 + 0.55 * Double(i), i % 2 == 0 ? 27 : 21)
            pts.append(pt(200 + 10 * Double(i), p, 8, "automotive"))
        }
        return pts + leaving(430)
    }

    private func trains(_ pts: [TrackPoint]) throws -> [TrainRide] {
        let utm = UTM(zone: 18)
        let ways = World.RAILS + World.STOPS.map { NetWay(id: -$0.node, tags: $0.tags, nodes: [$0.node]) } + World.WAYS
        let rails = Trains.Rails(ways, World.NODES, utm), net = RoadNetwork(ways, World.NODES, category: "other", utm: utm)
        return try Trains.findRides(pts).flatMap { ride in
            try Trains.findTrains(ride, rails) { try Tracks.matchTrip(net, Trip("other", $0.points)) }
        }
    }

    func testARideLiesBetweenTwoWalks() {
        let rides = Trains.findRides(subwayDay())
        XCTAssertEqual(rides.count, 1)
        XCTAssertEqual(rides[0].points.first!.t!.date.timeIntervalSince(start), 168)
        XCTAssertEqual(rides[0].points.last!.t!.date.timeIntervalSince(start), 658)
        XCTAssertTrue(rides[0].first && rides[0].last && rides[0].dense)
        let walk = along(0..<50, 0, 12, 0, 0.09)
        XCTAssertTrue(Trains.findRides(walk).isEmpty)
        XCTAssertEqual(Trains.notOnFoot(walk).count, walk.count)
    }

    func testTooFastForWalking() {
        var pts = along(0..<20, 0, 12, 0, 0.09)
        pts += along(1..<6, 228, 10, 1.71, 0.55)
        for i in 1...11 { pts.append(pt(278 + 12 * Double(i), World.ll(0.09 * Double(i), 4.46))) }
        XCTAssertEqual(Tracks.splitTrips(Trains.notOnFoot(pts)).map(\.category), ["walk", "drive", "walk"])
    }

    func testASubwayRide() throws {
        let found = try trains(subwayDay())
        XCTAssertEqual(found.map { "\($0.start) to \($0.end), \($0.name)" }, ["Quebec Street to North End, Test Metro - Red Line"])
        XCTAssertEqual(try XCTUnwrap(found.first).result.lines.reduce(0) { $0 + $1.line.length }, 2160, accuracy: 30)
        XCTAssertTrue(try XCTUnwrap(found.first).result.wayIDs.isSubset(of: [920, 921, 922, 923]), "the northbound track")
    }

    func testACarBesideTheTracks() throws {
        XCTAssertTrue(try trains(carBeside()).isEmpty)
        let gone = 250.0...300.0                                // without a signal for a minute
        XCTAssertTrue(try trains(carBeside().filter { !gone.contains($0.t!.date.timeIntervalSince(start)) }).isEmpty)
    }

    func testKeepRightWhereTheMapSaysNothing() {
        let bare = World.RAILS.map { NetWay(id: $0.id, tags: $0.tags.filter { !$0.key.contains("direction") }, nodes: $0.nodes) }
        func sides(_ ways: [NetWay]) -> Set<String?> {
            Set(Trains.keepRight(ways, World.NODES, UTM(zone: 18)).map { $0.tags["railway:preferred_direction"] })
        }
        XCTAssertEqual(sides(bare), ["forward?"])
        XCTAssertEqual(sides(bare.map { NetWay(id: $0.id, tags: $0.tags, nodes: $0.nodes.reversed()) }), ["backward?"])
        XCTAssertEqual(sides([bare[0]]), [nil])
    }

    func testTrainModes() {
        XCTAssertEqual(["IN_SUBWAY", "IN_TRAIN", "IN_TRAM", "FLYING", "IN_FERRY"].map(TrackRules.category), ["train", "train", "train", "skip", "skip"])
        XCTAssertEqual(roadWidth(["railway": "subway", "width": "3"]), 7.5)
        XCTAssertEqual(roadWidth(["railway": "abandoned", "highway": "cycleway"]), 2.5)
    }
}
