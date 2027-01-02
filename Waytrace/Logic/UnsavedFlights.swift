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

    enum Kind: String, Codable, Sendable {
        /// More than one flight fits.
        case pick
        /// Two flights or more with no point on the ground between them, or a very long wait.
        case connection
        /// It took off before the recording began.
        case cut
        /// FlightAware knows no such flight.
        case failed
        /// Nothing for you to answer: there's no FlightAware key, or Waytrace looks again by itself.
        case key, later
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
    /// nil in lists kept by builds before this was added.
    var kind: Kind?

    var id: String { "\(from ?? "")-\(to) \(Int(left.timeIntervalSince1970 / 60))" }
    /// "DCA to ORD"
    var route: String { from.map { "\($0) to \(to)" } ?? "To \(to)" }

    /// `kind`, or what it must have been from what earlier builds kept.
    private var known: Kind {
        if let kind { return kind }
        if reason.contains("connection") { return .connection }
        if !choices.isEmpty { return .pick }
        if reason.hasPrefix("it took off before") { return .cut }
        return canLookUp ? .later : .failed
    }

    /// Nothing more happens to it without you: the Record tab asks.
    var needsAnswer: Bool { known != .key && known != .later }

    /// The Record tab's notice about it.
    func notice(day: String) -> (title: String, detail: String) {
        if known == .failed { return ("A flight couldn't be saved", "\(route), \(day). Tap to see why.") }
        return ("Which flight did you take?", "\(route), \(day). " + (choices.isEmpty ? "Tap to enter its number." : "Tap to choose it."))
    }

    /// Why it asks, with the choices.
    var why: String {
        switch known {
        case .connection where choices.isEmpty:
            return "It looks like you changed planes, and your phone got no position there. Save each flight by its number."
        case .connection:
            return "It took longer than a nonstop flight: a long wait at the airport, or you changed planes. If one of these was your flight, tap it. If you changed planes, save each flight by its number."
        case .pick:
            return choices.count == 1
                ? "Your recording doesn't quite fit this flight. If you took it, tap it."
                : "More than one flight fits your recording. Tap the one you took."
        case .cut:
            return "It took off before the recording began, so save it by its number."
        case .failed, .key, .later:
            return reason.prefix(1).uppercased() + reason.dropFirst() + "."
        }
    }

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
    /// The ones the Record tab asks about.
    var toAnswer: [UnsavedFlight] { all.filter(\.needsAnswer) }

    /// The Record tab's notice, or nil if there's nothing to ask.
    func notice(day: (Date) -> String) -> (title: String, detail: String)? {
        let asks = toAnswer
        guard let f = asks.first else { return nil }
        if asks.count == 1 { return f.notice(day: day(f.left)) }
        return ("\(asks.count) flights need your answer", asks.map(\.route).joined(separator: ", ") + ". Tap to answer.")
    }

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
