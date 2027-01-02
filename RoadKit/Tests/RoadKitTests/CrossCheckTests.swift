import Foundation
import XCTest
@testable import RoadKit

/// Runs the jobs road_to_kml/crosscheck.py ran through road_to_kml.py, through the Swift
/// engine, and checks both drew the same road surface: same exit code, same file name, and
/// polygons that cover the same ground (within a sliver, since GEOS versions round a little
/// differently). CI sets ROADKIT_PY_OUT to the folder crosscheck.py wrote; without it the
/// test is skipped.
final class CrossCheckTests: EngineTestCase {
    struct Job: Decodable {
        let name: String
        let argv: [String]
        let input: String?
        let code: Int
        let output: String?
        /// The line KML (--line, --line-only), compared word for word.
        let line: String?
        /// The flight paths saved (--flights, --flight) and the log's lines about them, compared
        /// word for word.
        let flights: [String]?
        let flightLog: [String]?
        /// The log's lines about trips and trains (--track), compared word for word.
        let trackLog: [String]?
    }

    /// crosscheck.py's track_log
    static func trackLog(_ text: String) -> [String] {
        let keep = "^  (Train|Note: the train|\\d+ trip\\(s\\)|\\d{4}-\\d\\d-\\d\\d \\d\\d:\\d\\d  )|^  Downloading OSM roads"
        return text.components(separatedBy: "\n").filter { $0.range(of: keep, options: .regularExpression) != nil }
    }

    /// crosscheck.py's flight_log
    static func flightLog(_ text: String) -> [String] {
        let keep = ["  Flight", "  It was", "  Left out", "  Note: ", "  If it was", "  You were still", "  WARNING: couldn't look", "    ", "  Saved: ", "ERROR: "]
        return text.components(separatedBy: "\n").filter { x in
            keep.contains { x.hasPrefix($0) }
                && (x.lowercased().contains(" fli") || x.range(of: "[A-Z]{3}-[A-Z]{3} |still at [A-Z]{3}", options: .regularExpression) != nil)
        }
    }

    func testSameRoadSurfaceAsPython() throws {
        guard let dir = ProcessInfo.processInfo.environment["ROADKIT_PY_OUT"], !dir.isEmpty else {
            throw XCTSkip("set ROADKIT_PY_OUT to the folder road_to_kml/crosscheck.py wrote")
        }
        let base = URL(fileURLWithPath: dir)
        let jobs = try JSONDecoder().decode([Job].self, from: Data(contentsOf: base.appendingPathComponent("manifest.json")))
        XCTAssertFalse(jobs.isEmpty)
        var report: [String] = []
        for job in jobs {
            // A fresh folder and fresh fakes for every job, like a new run of the script.
            try setUpWithError()
            defer { try? tearDownWithError() }
            for input in (job.input ?? "").split(separator: ";").map(String.init) where !input.isEmpty {
                try FileManager.default.copyItem(at: base.appendingPathComponent("inputs").appendingPathComponent(input),
                                                  to: path(input))
            }
            if job.flights != nil {
                // The answers Python's stand-in for FlightAware gave, by URL.
                let data = try Data(contentsOf: base.appendingPathComponent("flightaware.json"))
                let replies = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [Any]])
                engine.today = { Date(timeIntervalSince1970: 1_793_448_000) }      // 2026-10-31 12:00 UTC
                engine.flightAwareKey = "test-key"
                engine.services.flightAware = { url, _ in
                    guard let r = replies[url], let status = r[0] as? Int, let body = r[1] as? String else {
                        XCTFail("\(job.name): Python never asked for \(url)")
                        return (404, Data())
                    }
                    return (status, Data(body.utf8))
                }
            }
            let (code, log, out) = runMain(job.argv)
            XCTAssertEqual(code, job.code, "\(job.name): exit code\n\(log)")
            XCTAssertEqual(out, job.output, "\(job.name): output file name")
            if let trackLog = job.trackLog {
                XCTAssertEqual(Self.trackLog(log), trackLog, "\(job.name): the log about trips")
            }
            if let flights = job.flights {
                XCTAssertEqual(engine.flightOutputs, flights, "\(job.name): flights saved")
                XCTAssertEqual(Self.flightLog(log), job.flightLog ?? [], "\(job.name): the log about flights")
                var same = true
                for (n, f) in flights.enumerated() where FileManager.default.fileExists(atPath: path(f).path) {
                    let swift = try String(contentsOf: path(f), encoding: .utf8)
                    let python = try String(contentsOf: base.appendingPathComponent("\(job.name)-\(n + 1).kml"), encoding: .utf8)
                    XCTAssertEqual(swift, python, "\(job.name): \(f) differs from Python's")
                    same = same && swift == python
                }
                report.append(job.name.padding(toLength: 16, withPad: " ", startingAt: 0)
                              + " \(flights.count) flight path(s) " + (same ? "identical" : "DIFFER"))
            }
            guard job.code == 0, code == 0, let out, !job.argv.contains("--flight") else { continue }
            if let line = job.line {
                let swiftLine = try String(contentsOf: path(line), encoding: .utf8)
                let pythonLine = try String(contentsOf: base.appendingPathComponent("\(job.name)_line.kml"), encoding: .utf8)
                XCTAssertEqual(swiftLine, pythonLine, "\(job.name): the line KML differs from Python's")
                report.append(job.name.padding(toLength: 16, withPad: " ", startingAt: 0)
                              + " line KML " + (swiftLine == pythonLine ? "identical" : "DIFFERS"))
            }
            if job.argv.contains("--line-only") { continue }

            try FileManager.default.copyItem(at: base.appendingPathComponent("\(job.name).kml"), to: path("python.kml"))
            let swift = try readKML(out)
            let python = try readKML("python.kml")
            // Areas in square degrees; only the ratios matter.
            let a = swift.area, b = python.area
            XCTAssertGreaterThan(b, 0, job.name)
            let sizeDiff = abs(a - b) / max(a, b)
            let apart = try (swift.difference(python).area + python.difference(swift).area) / max(a, b)
            report.append(job.name.padding(toLength: 16, withPad: " ", startingAt: 0)
                          + String(format: " area %+.3f%%  not shared %.3f%%  pieces %ld/%ld", 100 * (a - b) / b, 100 * apart,
                                   swift.partCount, python.partCount))
            XCTAssertLessThan(sizeDiff, 0.005, "\(job.name): Swift area \(a), Python \(b)")
            XCTAssertLessThan(apart, 0.01, "\(job.name): \(100 * apart)% of the surface isn't shared")
        }
        print("Cross-check against road_to_kml.py:\n" + report.joined(separator: "\n"))
    }
}
