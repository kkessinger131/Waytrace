import Foundation

/// What a recording's row in the list says: how long it ran and how far it went.
struct RecordingSummary: Equatable, Sendable {
    let start: Date
    let end: Date
    /// Metres along the recorded line (as on the recording's own screen).
    let distance: Double
    let points: Int

    var duration: TimeInterval { end.timeIntervalSince(start) }

    init?(points: [TrackPoint]) {
        guard let first = points.first, let last = points.last else { return nil }
        start = first.time
        end = last.time
        distance = Geo.length(points)
        self.points = points.count
    }
}
