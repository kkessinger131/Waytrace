import Foundation

/// The bookkeeping behind the automatic road map: which maps are waiting, when to try again
/// after a failure or an incomplete map, which points belong to a day, and what each file is called. Every
/// recording gets its own file for each day it covers, named after the recording
/// (roads_2026-11-08_09-12-44.kml), and a name that's already used is never used again, so
/// a later run can never overwrite an earlier map. There is no running "everywhere" map.
struct DailyPlan: Codable, Equatable, Sendable {
    /// One map to make: the points one recording saved on one day.
    struct Entry: Codable, Equatable, Sendable {
        /// "2026-11-08", in the phone's time zone.
        var day: String
        /// The recording's name (its file name without .csv). nil only for days queued by
        /// an earlier version, which meant every recording that day; those are split into
        /// one entry per recording before they run.
        var recording: String?
        /// The file it writes, chosen when it first runs and kept for retries.
        var output: String?
        var attempts = 0
        var notBefore: Date?
        /// The map was saved with parts missing (how much: MissingData.map), as the map servers
        /// were busy. It's tried again, and a more complete one replaces it.
        var partial: Int?
        /// An earlier recording's map made again after an update: all of the recording at once.
        var rerun: Bool?

        var isRerun: Bool { rerun == true }
        var id: String { day + "|" + (recording ?? "*") + (isRerun ? "|rerun" : "") }
    }

    /// How a round of reruns is going, for the message when it's done.
    struct Reruns: Codable, Equatable, Sendable {
        var saved = 0, empty = 0, failed = 0

        var summary: String {
            var s = "Reran \(saved) road map\(saved == 1 ? "" : "s")."
            if empty > 0 { s += " \(empty) had no roads to map." }
            if failed > 0 { s += " \(failed) couldn't be mapped: see Earlier runs in the Roads tab." }
            return s
        }
    }

    /// Stored under "days", the key earlier versions used, so a waiting queue survives updates.
    private(set) var entries: [Entry] = []
    private(set) var round: Reruns?
    private enum CodingKeys: String, CodingKey { case entries = "days", round }

    /// After this many runs that failed for a reason of their own, a map is dropped (it can
    /// still be made by hand). When it's the map servers, it's tried until it works, about a
    /// month: longer than that, something else must be wrong.
    static let maxAttempts = 3, maxServerAttempts = 30
    /// How long to wait after each try that the map servers let down; the last one repeats.
    static let waits: [TimeInterval] = [30 * 60, 2 * 3600, 6 * 3600, 24 * 3600]

    var isEmpty: Bool { entries.isEmpty }

    /// For Settings: "2026-11-08 (2 recordings), 2026-11-09".
    var pendingSummary: String {
        var order: [String] = [], count: [String: Int] = [:]
        for e in entries where !e.isRerun {
            if count[e.day] == nil { order.append(e.day) }
            count[e.day, default: 0] += 1
        }
        return order.map { count[$0]! > 1 ? "\($0) (\(count[$0]!) recordings)" : $0 }.joined(separator: ", ")
    }

    /// Queue `recording`'s days. One already waiting starts over with a fresh count and
    /// keeps the name it was given.
    mutating func add(recording: String?, days new: [String]) {
        for d in Set(new).sorted() {
            if let i = entries.firstIndex(where: { $0.day == d && $0.recording == recording && !$0.isRerun }) {
                entries[i].attempts = 0
                entries[i].notBefore = nil
            } else {
                entries.append(Entry(day: d, recording: recording))
            }
        }
        sort()
    }

    /// The day's own maps first, oldest first; then the reruns, newest first.
    private mutating func sort() {
        entries.sort { a, b in
            if a.isRerun != b.isRerun { return b.isRerun }
            let x = (a.day, a.recording ?? ""), y = (b.day, b.recording ?? "")
            return a.isRerun ? x > y : x < y
        }
    }

    // MARK: - Reruns

    /// Queue these recordings' maps to be made again.
    mutating func rerun(_ recordings: [String]) {
        for r in recordings where !entries.contains(where: { $0.isRerun && $0.recording == r }) {
            entries.append(Entry(day: String(r.prefix(10)), recording: r, rerun: true))
        }
        if round == nil, rerunsLeft > 0 { round = Reruns() }
        sort()
    }

    var rerunsLeft: Int { entries.reduce(0) { $0 + ($1.isRerun ? 1 : 0) } }

    mutating func stopReruns() {
        entries.removeAll(where: \.isRerun)
        round = nil
    }

    enum RerunResult { case saved, empty, failed }
    /// Counts one. Returns what to say if that was the last.
    mutating func reran(_ result: RerunResult) -> String? {
        switch result {
        case .saved: round?.saved += 1
        case .empty: round?.empty += 1
        case .failed: round?.failed += 1
        }
        guard rerunsLeft == 0, let r = round else { return nil }
        round = nil
        return r.summary
    }

    /// The map servers are down: no use asking them for the next one straight away.
    private mutating func holdReruns(until: Date) {
        for i in entries.indices where entries[i].isRerun && (entries[i].notBefore ?? .distantPast) < until {
            entries[i].notBefore = until
        }
    }

    /// Replaces an entry from an earlier version (a whole day) with one per recording.
    mutating func split(_ id: String, into recordings: [String]) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        let day = entries[i].day
        entries.remove(at: i)
        for r in recordings { add(recording: r, days: [day]) }
    }

    /// The next map to make now, if any: one of the days' own, or a rerun, as allowed.
    func next(now: Date, daily: Bool = true, reruns: Bool = true) -> Entry? {
        entries.first { ($0.isRerun ? reruns : daily) && ($0.notBefore ?? .distantPast) <= now }
    }

    /// When the earliest waiting retry is due (for a timer).
    func nextRetry(after now: Date) -> Date? {
        entries.compactMap(\.notBefore).filter { $0 > now }.min()
    }

    mutating func setOutput(_ name: String, for id: String) {
        if let i = entries.firstIndex(where: { $0.id == id }) { entries[i].output = name }
    }

    /// Names held by other waiting maps (lowercased), so two never pick the same one.
    func reservedOutputs(except id: String) -> Set<String> {
        Set(entries.filter { $0.id != id }.compactMap { $0.output?.lowercased() })
    }

    mutating func finished(_ id: String) {
        entries.removeAll { $0.id == id }
    }

    /// A run that failed, or (`partial`) made a map with that much missing: when to try again
    /// (see `waits`), or nil if it's given up. `servers`: it was the map servers, so it's worth trying for far longer.
    @discardableResult
    mutating func failed(_ id: String, servers: Bool = false, partial: Int? = nil, now: Date) -> Date? {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return nil }
        entries[i].attempts += 1
        if let partial { entries[i].partial = min(partial, entries[i].partial ?? partial) }
        if entries[i].attempts >= (servers ? Self.maxServerAttempts : Self.maxAttempts) {
            entries.remove(at: i)
            return nil
        }
        let at = now.addingTimeInterval(Self.waits[min(entries[i].attempts, Self.waits.count) - 1])
        entries[i].notBefore = at
        if servers && entries[i].isRerun { holdReruns(until: now.addingTimeInterval(Self.waits[0])) }
        return at
    }

    // MARK: - File names

    /// The name a recording's map of `day` would like: the recording's own name for the day
    /// it started (roads_2026-11-08_09-12-44), and for a later day it ran into, that day
    /// from midnight (roads_2026-11-09_00-00-00), which is also how "Start a new file each
    /// day" names the recording it starts at midnight.
    static func preferredStem(day: String, recording: String) -> String {
        recording.hasPrefix(day) ? "roads_\(recording)" : "roads_\(day)_00-00-00"
    }

    /// `stem`.kml, or `stem`_2.kml, _3… if that's taken: in `taken` (lowercased file names)
    /// or, asked one by one, by `exists`.
    static func uniqueName(_ stem: String, taken: Set<String>, exists: (String) -> Bool = { _ in false }) -> String {
        var name = stem + ".kml"
        var n = 2
        while taken.contains(name.lowercased()) || exists(name) {
            name = "\(stem)_\(n).kml"
            n += 1
        }
        return name
    }

    /// The file names in a folder listing, lowercased. A file iCloud has moved off the phone
    /// shows up as ".name.kml.icloud"; it still counts as name.kml.
    static func takenNames(_ listing: [String]) -> Set<String> {
        Set(listing.map { name in
            let lower = name.lowercased()
            if lower.hasPrefix("."), lower.hasSuffix(".icloud"), lower.count > 8 {
                return String(lower.dropFirst().dropLast(7))
            }
            return lower
        })
    }

    // MARK: - Days and points

    static func dayString(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func days(of points: [TrackPoint], calendar: Calendar = .current) -> [String] {
        Array(Set(points.map { dayString($0.time, calendar: calendar) })).sorted()
    }

    /// The points recorded on `day`, from the given recordings, in time order. Segment
    /// numbers are kept apart per recording so two recordings are never joined by a straight line.
    static func points(on day: String, from recordings: [[TrackPoint]], calendar: Calendar = .current) -> [TrackPoint] {
        points(from: recordings) { dayString($0.time, calendar: calendar) == day }
    }

    /// The points from the 24 hours before `first`, likewise. A flight that took off in one
    /// recording and landed in the next (cut at midnight, or by STOP) is found with them.
    static func points(before first: Date, from recordings: [[TrackPoint]]) -> [TrackPoint] {
        points(from: recordings) { $0.time < first && $0.time >= first.addingTimeInterval(-86400) }
    }

    static func points(in span: ClosedRange<Date>, from recordings: [[TrackPoint]]) -> [TrackPoint] {
        points(from: recordings) { span.contains($0.time) }
    }

    /// With "Start a new file each day" on: does a point at `date` belong in a new file, and not
    /// in the recording named `session`? Goes by the day in its name, so after flying west (when
    /// the same midnight comes twice) a day isn't cut in two.
    static func needsNewFile(at date: Date, session: String, calendar: Calendar = .current) -> Bool {
        dayString(date, calendar: calendar) > session.prefix(10)
    }

    private static func points(from recordings: [[TrackPoint]], where wanted: (TrackPoint) -> Bool) -> [TrackPoint] {
        var out: [TrackPoint] = []
        var nextSegment = 0
        for rec in recordings {
            let some = rec.filter(wanted)
            guard !some.isEmpty else { continue }
            var map: [Int: Int] = [:]
            for var p in some {
                if map[p.segment] == nil { map[p.segment] = nextSegment; nextSegment += 1 }
                p.segment = map[p.segment]!
                out.append(p)
            }
        }
        return out.sorted { $0.time < $1.time }
    }
}
