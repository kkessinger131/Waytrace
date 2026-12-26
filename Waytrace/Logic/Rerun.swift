import Foundation

/// Rerunning the road maps of earlier recordings, after an update.
enum Rerun {
    /// The recordings (by name) that have a road map, newest first: one made automatically
    /// (roads_<recording>.kml; roads_<day>.kml in the first versions) or with Map roads traveled
    /// (track_<recording>…kml). `maps`: the road maps' file names, lowercased.
    static func mapped(recordings: some Sequence<String>, maps: Set<String>, active: String?) -> [String] {
        let stems = Set(maps.filter { $0.hasSuffix(".kml") }.map { m in
            String(m.dropLast(4)).replacing(#/_\d+$/#, with: "")
        })
        let byHand = maps.filter { $0.hasPrefix("track_") }
        return Set(recordings).filter { r in
            guard r != active, r.wholeMatch(of: #/\d{4}-\d\d-\d\d_\d\d-\d\d-\d\d(-\d+)?/#) != nil else { return false }
            let name = r.lowercased()
            return stems.contains("roads_\(name)") || stems.contains("roads_\(name.prefix(10))")
                || byHand.contains { $0.hasPrefix("track_\(name)_") }
        }
        .sorted(by: >)
    }

    /// The times of the first and last point in a recording's KML.
    static func span(ofKML text: String) -> ClosedRange<Date>? {
        var first: Date?, last: Date?
        for m in text.matches(of: #/<when>([^<]+)<\/when>/#) {
            guard let t = try? TimeFormats.utc.parse(String(m.1)) else { continue }
            first = min(first ?? t, t)
            last = max(last ?? t, t)
        }
        guard let first, let last else { return nil }
        return first...last
    }

    /// The question after an update.
    static func question(_ n: Int, build: String) -> String {
        "Waytrace was updated to build \(build). \(n == 1 ? "1 recording has a road map" : "\(n) recordings have road maps") from before the update. "
            + how
    }

    static let how = "Each recording is mapped again, with its map saved beside the old one (its name ends in _2). "
        + "They're done one at a time, on Wi-Fi, while Waytrace is open or the phone is charging and lying still."
}
