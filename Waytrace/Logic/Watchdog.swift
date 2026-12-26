import Foundation

/// Tells you when a recording has stopped by itself. While recording, a warning is always
/// waiting with iOS, set some time ahead, and Waytrace puts it off again for as long as it
/// runs. If iOS closes Waytrace, it crashes, or its signing runs out, nothing puts it off any
/// more and the warning appears by itself.
///
/// iOS may also suspend an app for a while without closing it, above all while the GPS rests (it
/// only promises to keep apps going that ask for accurate locations). That isn't stopping, so
/// the warning during a rest is a late one until Waytrace has seen itself run all through an hour
/// of resting on this phone; and if it's ever suspended on the move, later warnings allow for it.
struct Watchdog: Codable, Equatable, Sendable {
    static let whileMoving: TimeInterval = 20 * 60
    /// The GPS is resting, so little is lost meanwhile.
    static let whileResting: TimeInterval = 60 * 60
    static let whileRestingUnsure: TimeInterval = 12 * 3600
    /// How often the warning is put off. A longer silence means the app was suspended.
    static let every: TimeInterval = 5 * 60

    /// It keeps running while the GPS rests.
    private(set) var runsWhileResting = false
    /// The longest it was suspended on the move lately.
    private(set) var pause: TimeInterval = 0
    private(set) var pausedAt: Date?
    static let longestPause: TimeInterval = 3 * 3600
    static let remember: TimeInterval = 14 * 86400

    private var lastTick: Date?
    private var wasResting = false
    private var rested: TimeInterval = 0
    private var setAt: Date?
    private var setResting = false
    private enum CodingKeys: String, CodingKey { case runsWhileResting, pause, pausedAt }

    init() {}

    /// Call every few seconds while recording. Returns how far ahead to set the warning, or nil
    /// if the one that's waiting is fine.
    mutating func tick(now: Date, resting: Bool) -> TimeInterval? {
        if let last = lastTick {
            let gone = now.timeIntervalSince(last)
            if gone > Self.every {
                rested = 0
                if wasResting {
                    runsWhileResting = false
                } else if gone >= pause {
                    (pause, pausedAt) = (min(gone, Self.longestPause), now)
                }
            } else if wasResting && resting {
                rested += gone
                if rested >= Self.whileResting { runsWhileResting = true }
            } else {
                rested = 0
            }
        }
        (lastTick, wasResting) = (now, resting)
        if let at = pausedAt, now.timeIntervalSince(at) > Self.remember { (pause, pausedAt) = (0, nil) }
        if let s = setAt, setResting == resting, now >= s, now.timeIntervalSince(s) < Self.every { return nil }
        (setAt, setResting) = (now, resting)
        if resting { return runsWhileResting ? Self.whileResting : Self.whileRestingUnsure }
        return max(Self.whileMoving, 2 * pause)
    }

    /// The recording stopped: the next one starts afresh.
    mutating func stopped() { (lastTick, setAt, rested) = (nil, nil, 0) }
}

/// Whether to say that backups aren't working. One failed copy is nothing (iCloud may be
/// busy); a day of them, or a folder that can't be reached, is worth a notification.
struct BackupWatch: Codable, Equatable, Sendable {
    static let patience: TimeInterval = 86400
    static let again: TimeInterval = 3 * 86400

    private(set) var failingSince: Date?
    private(set) var told: Date?

    /// Note how a backup went. True if it's time to say so. `urgent`: it won't come right by itself.
    mutating func result(ok: Bool, urgent: Bool = false, now: Date) -> Bool {
        if ok {
            (failingSince, told) = (nil, nil)
            return false
        }
        let since = failingSince ?? now
        failingSince = since
        guard urgent || now.timeIntervalSince(since) >= Self.patience else { return false }
        if let told, now.timeIntervalSince(told) < Self.again { return false }
        told = now
        return true
    }
}
