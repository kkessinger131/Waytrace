import Foundation

/// When to back up the recording in progress: its KML so far, so a phone that dies or gets
/// lost costs you the last stretch and not the whole day.
///
/// Every 30 minutes while you're on the move, and sooner once you've stopped somewhere (the
/// GPS is resting), as that's when a trip has just ended. Never when nothing has been added
/// since the last copy, so a night at home uploads nothing. A KML is about 1 KB per point and
/// is copied whole each time, which is why it isn't done more often.
struct LiveBackup: Equatable, Sendable {
    static let every: TimeInterval = 30 * 60
    static let everyWhenStopped: TimeInterval = 10 * 60

    private(set) var last: Date
    private(set) var pointsThen = 0

    /// A new recording's first copy is due after `every`. One that has just picked up again
    /// after an interruption is copied straight away (`last` = distantPast).
    init(last: Date) { self.last = last }

    func isDue(now: Date, points: Int, stopped: Bool) -> Bool {
        points > pointsThen && now.timeIntervalSince(last) >= (stopped ? Self.everyWhenStopped : Self.every)
    }

    mutating func started(now: Date, points: Int) {
        last = now
        pointsThen = points
    }
}
