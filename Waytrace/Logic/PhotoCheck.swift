import Foundation

/// "Check for photos again" on a recording's page: compares the photos already in its KML with
/// the ones in your library now.
struct PhotoCheck: Equatable, Sendable {
    /// What the library has for this recording now, placed on it.
    var found: [PhotoMarker]
    /// How many of those aren't in the KML yet.
    var new = 0
    /// How many are, but at another place or time (you edited them in Photos).
    var changed = 0
    /// In the KML, but not in the library any more, or not shared with Waytrace.
    var gone: [PhotoMarker] = []
    /// Taken during the recording, but there's no telling where.
    var unplaced = 0

    init(inKML old: [PhotoMarker], found: [PhotoMarker], unplaced: Int = 0) {
        self.found = found
        self.unplaced = unplaced
        var left = old
        /// Takes the first one that fits out of `left`.
        func take(_ fits: (PhotoMarker) -> Bool) -> PhotoMarker? {
            left.firstIndex(where: fits).map { left.remove(at: $0) }
        }
        var rest: [PhotoMarker] = []
        for m in found {
            if let o = take({ Self.sameName($0, m) && Self.sameTime($0, m) }) {
                if Self.moved(o, m) { changed += 1 }
            } else {
                rest.append(m)
            }
        }
        for m in rest {
            if take({ Self.sameName($0, m) }) != nil { changed += 1 } else { new += 1 }
        }
        gone = left
    }

    /// The photos for the new KML.
    func markers(keepingGone keep: Bool) -> [PhotoMarker] {
        (found + (keep ? gone : [])).sorted { $0.photo.taken < $1.photo.taken }
    }

    /// Whether the KML would be any different.
    func changes(keepingGone keep: Bool) -> Bool { new > 0 || changed > 0 || (!keep && !gone.isEmpty) }

    /// The question about photos that are only in the KML.
    var question: String {
        "Waytrace can't find \(gone.count == 1 ? "1 photo" : "\(gone.count) photos") from this recording's KML in your library any more. "
            + "Keep \(gone.count == 1 ? "it" : "them") in the KML?"
    }

    /// What was done, for the page.
    /// `remade`: the file changed even if the photos didn't, as it was from an earlier version.
    func summary(keepingGone keep: Bool, remade: Bool, backedUp: Bool) -> String {
        let total = Self.count(markers(keepingGone: keep).count)
        guard changes(keepingGone: keep) else {
            return (found.isEmpty && gone.isEmpty ? "No photos or videos were taken during this recording." : "Nothing new: the KML already has \(total).")
                + (remade ? " It was remade in the app's newest layout." + (backedUp ? " It's being backed up." : "") : "") + unplacedNote
        }
        var did: [String] = []
        if new > 0 { did.append("\(new) added") }
        if changed > 0 { did.append("\(changed) updated") }
        if !keep, !gone.isEmpty { did.append("\(gone.count) removed") }
        return "The KML now has \(total): " + did.joined(separator: ", ") + "."
            + (backedUp ? " It's being backed up." : "") + unplacedNote
    }

    private var unplacedNote: String {
        unplaced == 0 ? "" : " \(unplaced) without a location couldn't be placed on the recording."
    }

    private static func count(_ n: Int) -> String { n == 1 ? "1 photo or video" : "\(n) photos and videos" }

    private static func name(_ m: PhotoMarker) -> String { (m.photo.fileName as NSString).deletingPathExtension.lowercased() }
    private static func sameName(_ a: PhotoMarker, _ b: PhotoMarker) -> Bool {
        a.photo.isVideo == b.photo.isVideo && name(a) == name(b)
    }
    private static func sameTime(_ a: PhotoMarker, _ b: PhotoMarker) -> Bool {
        abs(a.photo.taken.timeIntervalSince(b.photo.taken)) < 1
    }
    /// Its own location is new, gone or different. Where a photo without one was put doesn't count.
    private static func moved(_ a: PhotoMarker, _ b: PhotoMarker) -> Bool {
        switch (a.source, b.source) {
        case (.track, .track): return false
        case (.photo, .photo): return abs(a.latitude - b.latitude) > 1e-6 || abs(a.longitude - b.longitude) > 1e-6
        default: return true
        }
    }

    // MARK: - Reading a KML's photos

    /// The time zone (as hours from UTC) a KML's local times are in.
    static func zone(ofKML text: String) -> TimeZone? {
        guard let m = text.firstMatch(of: #/<Data name="time_local"><value>[^<]*?(?:Z|([+-])(\d\d):(\d\d))</value>/#) else { return nil }
        guard let sign = m.1, let h = m.2.flatMap({ Int($0) }), let min = m.3.flatMap({ Int($0) }) else { return TimeZone(secondsFromGMT: 0) }
        return TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (h * 3600 + min * 60))
    }

    /// The photo markers in a recording's KML, as Exporter.kml writes them: one to a line.
    static func markers(inKML text: String) -> [PhotoMarker] {
        var out: [PhotoMarker] = []
        for line in text.split(separator: "\n") where line.hasPrefix("<Placemark>") && line.contains("<styleUrl>#wt") {
            guard let style = line.firstMatch(of: #/<styleUrl>#wt(Photo|Video)(ByTime)?</styleUrl>/#),
                  let when = line.firstMatch(of: #/<when>([^<]+)</when>/#),
                  let taken = try? TimeFormats.utc.parse(String(when.1)),
                  let at = line.firstMatch(of: #/<coordinates>(-?[\d.]+),(-?[\d.]+)/#),
                  let lon = Double(at.1), let lat = Double(at.2),
                  let name = line.firstMatch(of: #/<Data name="file_name"><value>([^<]*)</value>/#)?.1
                    ?? line.firstMatch(of: #/<name>([^<]*)</name>/#)?.1 else { continue }
            let own = style.2 == nil
            // Written times are cut to the millisecond, so a hair less would come out as the one before.
            let time = taken.addingTimeInterval(0.0002)
            let file = Exporter.plain(String(name))
            out.append(PhotoMarker(photo: PhotoInfo(id: "kml:\(file):\(when.1)", fileName: file, taken: time,
                                                    latitude: own ? lat : nil, longitude: own ? lon : nil, isVideo: style.1 == "Video"),
                                   latitude: lat, longitude: lon, source: own ? .photo : .track(gap: 0)))
        }
        return out
    }
}
