import Foundation

/// A flight found in a recording that couldn't be saved by itself: there was no FlightAware
/// key, the lookup failed, more than one flight fits, or it looks like a connection. It stays
/// listed until its path is saved, you dismiss it, or FlightAware no longer has it.
struct UnsavedFlight: Codable, Equatable, Identifiable, Sendable {
    struct Choice: Codable, Equatable, Hashable, Sendable {
        var ident: String
        var origin: String
        var dest: String
        var times: String
        /// The command line that saves it.
        var argv: [String]
    }

    /// Airport codes; no `from` when the recording began in the air.
    var from: String?
    var to: String
    /// The last point on the ground before it, and the first one after.
    var left: Date
    var landed: Date
    var reason: String
    /// Looking it up again may work (a missing key, or FlightAware was out of reach).
    var canLookUp = false
    var choices: [Choice] = []

    var id: String { "\(from ?? "")-\(to) \(Int(left.timeIntervalSince1970 / 60))" }
    /// "DCA to ORD"
    var route: String { from.map { "\($0) to \(to)" } ?? "To \(to)" }

    /// FlightAware's Personal plan goes back this far.
    static let kept: TimeInterval = 10 * 86400
    var until: Date { left.addingTimeInterval(Self.kept) }

    /// When to remind you: two days before it's too late, or half a day before if it was found
    /// late. nil if there's no time left for that.
    func reminder(now: Date) -> Date? {
        [2 * 86400.0, 0.5 * 86400.0].map { until.addingTimeInterval(-$0) }.first { $0 > now.addingTimeInterval(3 * 3600) }
    }
}

/// The unsaved flights, kept between launches.
struct UnsavedFlights: Codable, Equatable, Sendable {
    private(set) var all: [UnsavedFlight] = []
    /// Dismissed ones, so mapping the same recording again doesn't bring them back.
    private(set) var dismissed: [String: Date] = [:]

    /// Adds what a run found, and forgets the ones that are saved now (`files`: the names of the
    /// flight paths there are) or too old to get.
    mutating func update(found: [UnsavedFlight], files: some Collection<String>, now: Date) {
        for f in found where dismissed[f.id] == nil {
            all.removeAll { $0.id == f.id || ($0.to == f.to && abs($0.landed.timeIntervalSince(f.landed)) < 3600) }
            all.append(f)
        }
        let saved = files.compactMap(Self.leg)
        all.removeAll { f in f.until <= now || Self.isSaved(f, saved) }
        all.sort { $0.left < $1.left }
        dismissed = dismissed.filter { now.timeIntervalSince($0.value) < 60 * 86400 }
    }

    mutating func dismiss(_ id: String, now: Date) {
        guard let f = all.first(where: { $0.id == id }) else { return }
        dismissed[id] = f.left
        all.removeAll { $0.id == id }
    }

    /// From, to and the day it left, in a flight path's name: "IAH-DCA UAL2311 20250604.kml".
    static func leg(_ file: String) -> (from: String, to: String, day: Int)? {
        guard let m = file.wholeMatch(of: #/([A-Za-z0-9]{3,4})-([A-Za-z0-9]{3,4}) \w+ (\d{4})(\d\d)(\d\d)(_\d+)?\.[kK][mM][lL]/#),
              let y = Int(m.3), let mo = Int(m.4), let d = Int(m.5) else { return nil }
        return (m.1.uppercased(), m.2.uppercased(), days(y, mo, d))
    }

    private static func days(_ y: Int, _ m: Int, _ d: Int) -> Int {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return Int((c.date(from: DateComponents(year: y, month: m, day: d)) ?? .distantPast).timeIntervalSince1970 / 86400)
    }

    /// Saved as it is, or (a connection) as a flight from where it left and one to where it landed.
    private static func isSaved(_ f: UnsavedFlight, _ legs: [(from: String, to: String, day: Int)]) -> Bool {
        let a = Int(f.left.timeIntervalSince1970 / 86400), b = Int(f.landed.timeIntervalSince1970 / 86400)
        let near = legs.filter { $0.day >= a - 1 && $0.day <= b + 1 }      // its own day, in any time zone
        let arrived = near.contains { $0.to == f.to }
        guard let from = f.from else { return arrived }
        return arrived && near.contains { $0.from == from }
    }
}
