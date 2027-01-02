import Foundation

enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case kml, records, gpx, csv

    var id: String { rawValue }

    var title: String {
        switch self {
        case .kml: return "KML: line, points and photos"
        case .records: return "Records.json for road_to_kml.py"
        case .gpx: return "GPX track"
        case .csv: return "CSV: every field"
        }
    }

    var detail: String {
        switch self {
        case .kml: return "Google Earth / My Maps. Each point carries its time, accuracy, speed, direction and altitude. Photos and videos taken during the recording are points too, named by file (IMG_1234), and the line runs through them in time order."
        case .records: return "Google Takeout format with per-point accuracy and travel mode: python road_to_kml.py --track <file> --date …"
        case .gpx: return "Works with almost any GPS tool, and with exiftool -geotag for photos."
        case .csv: return "The raw recording, one row per point."
        }
    }

    var symbol: String {
        switch self {
        case .kml: return "map"
        case .records: return "road.lanes"
        case .gpx: return "point.3.connected.trianglepath.dotted"
        case .csv: return "tablecells"
        }
    }

    func fileName(base: String) -> String {
        switch self {
        case .kml: return "\(base).kml"
        case .records: return "\(base)_Records.json"
        case .gpx: return "\(base).gpx"
        case .csv: return "\(base).csv"
        }
    }
}

struct ExportTrack: Sendable {
    let name: String
    let points: [TrackPoint]
    /// Times Waytrace wasn't running during the recording (from its log).
    var gaps: [RecordingLog.Gap] = []
    /// Where the phone was while the GPS rested, for a Road to KML run to tell flights apart.
    var seen: [RecordingLog.Spot] = []
}

enum Exporter {
    /// `photos` (one list per track) go into the KML only.
    static func write(_ format: ExportFormat, tracks: [ExportTrack], photos: [[PhotoMarker]] = [],
                      baseName: String, title: String, to directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(format.fileName(base: baseName))
        let data: Data
        switch format {
        case .kml: data = Data(kml(tracks, title: title, photos: photos).utf8)
        case .records: data = try records(tracks)
        case .gpx: data = Data(gpx(tracks, title: title).utf8)
        case .csv: data = Data(csv(tracks).utf8)
        }
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - KML (replaces the photo-EXIF → KML workflow)

    /// The recording's line and every point, plus a camera point for each photo or video in
    /// `photos` (one list per track). A photo is also a vertex of the line, slotted in by the
    /// time it was taken, and sits among the points in time order.
    static func kml(_ tracks: [ExportTrack], title: String, photos: [[PhotoMarker]] = [], zone: TimeZone = .current) -> String {
        let local = TimeFormats.local(zone)
        let clock = DateFormatter()
        clock.timeZone = zone
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss"

        var x: [String] = []
        x.append(#"<?xml version="1.0" encoding="UTF-8"?>"#)
        x.append(#"<kml xmlns="http://www.opengis.net/kml/2.2">"#)
        x.append("<Document>")
        x.append("<name>\(xml(title))</name>")
        x.append(#"<Style id="track"><LineStyle><color>ff0000ff</color><width>4</width></LineStyle></Style>"#)
        x.append(#"<Style id="fix"><IconStyle><scale>0.6</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/placemark_circle.png</href></Icon></IconStyle><LabelStyle><scale>0</scale></LabelStyle></Style>"#)
        x.append(#"<Style id="gap"><LineStyle><color>ff00ffff</color><width>2</width></LineStyle></Style>"#)
        if photos.contains(where: { !$0.isEmpty }) { x += photoStyles }

        for (i, track) in tracks.enumerated() where !track.points.isEmpty {
            // Where you stayed put there are no points: the times of the ones before and after
            // say it. If you never moved, the first and last are there, but no line.
            let moving = movingPoints(track.points)
            let shown = moving.isEmpty ? Array(track.points.prefix(1)) + track.points.dropFirst().suffix(1) : moving

            let markers = (i < photos.count ? photos[i] : []).sorted { $0.photo.taken < $1.photo.taken }
            let allPoints = shown.sorted { $0.time < $1.time }

            x.append("<Folder>")
            x.append("<name>\(xml(track.name))</name>")

            x += trackLine(lineWithPhotos(moving, markers))

            // Points and photos together, in time order.
            var items: [(time: Date, text: String)] = shown.map { ($0.time, placemark($0, local: local, clock: clock)) }
            items += markers.map { ($0.photo.taken, photoPlacemark($0, points: allPoints, local: local, clock: clock)) }
            items.sort { $0.time < $1.time }
            x.append("<Folder>")
            x.append(markers.isEmpty ? "<name>Points</name>" : "<name>Points and photos (\(markers.count) photo\(markers.count == 1 ? "" : "s"))</name>")
            x += items.map(\.text)
            x.append("</Folder>")
            let gaps = track.gaps.compactMap { gapPlacemark($0, clock: clock) }
            if !gaps.isEmpty {
                x.append("<Folder>")
                x.append("<name>Gaps (\(gaps.count))</name>")
                x.append("<description>Times Waytrace wasn't running. A yellow line joins the last point before each gap to the first one after.</description>")
                x += gaps
                x.append("</Folder>")
            }
            x.append("</Folder>")
        }
        x.append("</Document>")
        x.append("</kml>")
        return x.joined(separator: "\n") + "\n"
    }

    /// A recording's points without the ones from while you stayed put (usually indoor GPS
    /// drift). A pause mid-walk or at a red light isn't staying (`recordsModes`), and neither is
    /// a point the phone calls stationary while you were plainly moving, as it can on a plane.
    static func movingPoints(_ points: [TrackPoint]) -> [TrackPoint] {
        func moved(_ a: Int, _ b: Int) -> Bool {
            let p = points[a], q = points[b]
            let far = Geo.distance(p, q) - (p.horizontalAccuracy ?? 0) - (q.horizontalAccuracy ?? 0)
            return far > movingSpeed * max(1, q.time.timeIntervalSince(p.time))
        }
        let modes = recordsModes(points)
        return points.indices.filter { i in
            guard modes[i] == "STILL" else { return true }
            let before = i > 0, after = i + 1 < points.count
            // to it, from it, and past it (which a fix that jumps away and back isn't)
            return (before || after) && (!before || moved(i - 1, i)) && (!after || moved(i, i + 1))
                && (!(before && after) || moved(i - 1, i + 1))
        }.map { points[$0] }
    }

    /// Faster than walking (m/s).
    private static let movingSpeed = 2.2

    /// The red line of a recording, broken at interruptions.
    private static func trackLine(_ moving: [TrackPoint]) -> [String] {
        var x: [String] = []
        let lines = Geo.segments(moving).filter { $0.count >= 2 }
        if let first = moving.first, let last = moving.last, !lines.isEmpty {
            x.append("<Placemark>")
            x.append("<name>Track</name>")
            x.append("<TimeSpan><begin>\(TimeFormats.utc.format(first.time))</begin><end>\(TimeFormats.utc.format(last.time))</end></TimeSpan>")
            x.append("<styleUrl>#track</styleUrl>")
            x.append("<MultiGeometry>")
            for line in lines {
                x.append("<LineString><tessellate>1</tessellate><coordinates>")
                x.append(line.map(kmlCoordinate).joined(separator: " "))
                x.append("</coordinates></LineString>")
            }
            x.append("</MultiGeometry>")
            x.append("</Placemark>")
        }
        return x
    }

    /// The line's points with a vertex added at each photo, in time order. The line breaks where
    /// the recording was interrupted. When photos were taken meanwhile (say with another phone),
    /// it breaks at the longest stretch without a point or a photo, so photos taken one after
    /// the other stay on one line.
    static func lineWithPhotos(_ moving: [TrackPoint], _ markers: [PhotoMarker]) -> [TrackPoint] {
        guard !markers.isEmpty else { return moving }
        let sorted = moving.sorted { $0.time < $1.time }
        var out = sorted
        var rest = markers.sorted { $0.photo.taken < $1.photo.taken }[...]
        /// The photos taken before `end`, oldest first (all that are left if nil).
        func next(before end: Date?) -> [PhotoMarker] {
            let n = end.map { e in rest.prefix { $0.photo.taken < e }.count } ?? rest.count
            defer { rest = rest.dropFirst(n) }
            return Array(rest.prefix(n))
        }
        func add(_ photos: some Sequence<PhotoMarker>, _ segment: Int) {
            for m in photos {
                out.append(TrackPoint(segment: segment, time: m.photo.taken, latitude: m.latitude, longitude: m.longitude))
            }
        }
        add(next(before: sorted.first?.time), sorted.first?.segment ?? 0)
        for (a, b) in zip(sorted, sorted.dropFirst()) {
            let photos = next(before: b.time)
            guard a.segment != b.segment, !photos.isEmpty else { add(photos, a.segment); continue }
            let times = [a.time] + photos.map(\.photo.taken) + [b.time]
            let empty = zip(times, times.dropFirst()).map { $1.timeIntervalSince($0) }
            let cut = empty.lastIndex(of: empty.max() ?? 0) ?? 0       // the photos before the longest one
            add(photos.prefix(cut), a.segment)
            add(photos.dropFirst(cut), b.segment)
        }
        add(next(before: nil), sorted.last?.segment ?? 0)
        // Stable: a photo taken at the same second as a point comes after it.
        return out.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }

    private static func gapPlacemark(_ g: RecordingLog.Gap, clock: DateFormatter) -> String? {
        guard let a = g.before, let b = g.after else { return nil }
        let name = "Gap \(clock.string(from: g.from))–\(clock.string(from: g.to))"
        var s = "<Placemark><name>\(xml(name))</name><description>\(xml(Interruption.describe(g)))</description>"
        s += "<TimeSpan><begin>\(TimeFormats.utc.format(g.from))</begin><end>\(TimeFormats.utc.format(g.to))</end></TimeSpan>"
        s += "<styleUrl>#gap</styleUrl><ExtendedData>"
        var data = [("from_utc", TimeFormats.utc.format(g.from)), ("to_utc", TimeFormats.utc.format(g.to)),
                    ("minutes", String(Int((g.duration / 60).rounded()))), ("cause", g.cause)]
        if let d = g.distance { data.append(("moved_m", String(Int(d.rounded())))) }
        for (k, v) in data { s += "<Data name=\"\(k)\"><value>\(xml(v))</value></Data>" }
        s += "</ExtendedData>"
        s += String(format: "<LineString><tessellate>1</tessellate><coordinates>%.7f,%.7f %.7f,%.7f</coordinates></LineString>",
                    a.longitude, a.latitude, b.longitude, b.latitude)
        return s + "</Placemark>"
    }

    // MARK: - Photo markers (in a recording's KML)

    /// Camera (or film) icons; yellow for a photo placed on the recording by time. The ids
    /// start with "wt" so they can't clash with styles in a file the folder is added to.
    private static let photoStyles: [String] = [
        #"<Style id="wtPhoto"><IconStyle><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/camera.png</href></Icon></IconStyle></Style>"#,
        #"<Style id="wtPhotoByTime"><IconStyle><color>ff00ccff</color><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/camera.png</href></Icon></IconStyle></Style>"#,
        #"<Style id="wtVideo"><IconStyle><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/movies.png</href></Icon></IconStyle></Style>"#,
        #"<Style id="wtVideoByTime"><IconStyle><color>ff00ccff</color><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/movies.png</href></Icon></IconStyle></Style>"#,
    ]

    /// One photo or video, named by its file without the extension (IMG_1234), with when it
    /// was taken, where its position came from, and the recorded points just before and after.
    /// `points` must be in time order.
    private static func photoPlacemark(_ m: PhotoMarker, points: [TrackPoint],
                                       local: Date.ISO8601FormatStyle, clock: DateFormatter) -> String {
        let p = m.photo
        let label = (p.fileName as NSString).deletingPathExtension
        let (before, after) = PhotoPlacer.neighbors(at: p.taken, in: points)
        let how: String
        switch m.source {
        case .photo: how = "location from the \(p.isVideo ? "video" : "photo")"
        case .track: how = "no location in the \(p.isVideo ? "video" : "photo"), so placed on the recording by time"
        }
        var desc = "Taken \(clock.string(from: p.taken)), \(how)."
        if let b = before, let a = after {
            desc += " Between the recorded points at \(clock.string(from: b.time)) and \(clock.string(from: a.time))."
        } else if let b = before {
            desc += " After the last recorded point (\(clock.string(from: b.time)))."
        } else if let a = after {
            desc += " Before the first recorded point (\(clock.string(from: a.time)))."
        }
        var data: [(String, String)] = [
            ("file_name", p.fileName),
            ("time_local", local.format(p.taken)),
            ("time_utc", TimeFormats.utc.format(p.taken)),
            ("location_source", m.source == .photo ? "photo" : "recording"),
            ("latitude", String(format: "%.7f", m.latitude)),
            ("longitude", String(format: "%.7f", m.longitude)),
        ]
        if let b = before { data.append(("point_before_time", local.format(b.time))) }
        if let a = after { data.append(("point_after_time", local.format(a.time))) }
        let style = "wt" + (p.isVideo ? "Video" : "Photo") + (m.source == .photo ? "" : "ByTime")
        var s = "<Placemark><name>\(xml(label))</name><description>\(xml(desc))</description>"
        s += "<TimeStamp><when>\(TimeFormats.utc.format(p.taken))</when></TimeStamp>"
        s += "<styleUrl>#\(style)</styleUrl><ExtendedData>"
        for (k, v) in data { s += "<Data name=\"\(k)\"><value>\(xml(v))</value></Data>" }
        s += String(format: "</ExtendedData><Point><coordinates>%.7f,%.7f</coordinates></Point></Placemark>", m.longitude, m.latitude)
        return s
    }

    /// One point marker, with every recorded field as ExtendedData (shown in the balloon).
    private static func placemark(_ p: TrackPoint, local: Date.ISO8601FormatStyle, clock: DateFormatter) -> String {
        var data: [(String, String)] = [
            ("time_local", local.format(p.time)),
            ("time_utc", TimeFormats.utc.format(p.time)),
            ("latitude", String(format: "%.7f", p.latitude)),
            ("longitude", String(format: "%.7f", p.longitude)),
        ]
        if let v = p.horizontalAccuracy { data.append(("horizontal_accuracy_m", String(format: "%.1f", v))) }
        if let v = p.altitude { data.append(("altitude_m", String(format: "%.1f", v))) }
        if let v = p.verticalAccuracy { data.append(("vertical_accuracy_m", String(format: "%.1f", v))) }
        if let v = p.speed { data.append(("speed_mps", String(format: "%.2f", v))) }
        if let v = p.speedAccuracy { data.append(("speed_accuracy_mps", String(format: "%.2f", v))) }
        if let v = p.course { data.append(("course_deg", String(format: "%.1f", v))) }
        if let v = p.courseAccuracy { data.append(("course_accuracy_deg", String(format: "%.1f", v))) }
        if let v = p.activity { data.append(("activity", v)) }
        data.append(("segment", String(p.segment)))

        var s = "<Placemark><name>\(clock.string(from: p.time))</name>"
        s += "<TimeStamp><when>\(TimeFormats.utc.format(p.time))</when></TimeStamp>"
        s += "<styleUrl>#fix</styleUrl><ExtendedData>"
        for (key, value) in data {
            s += "<Data name=\"\(key)\"><value>\(xml(value))</value></Data>"
        }
        s += "</ExtendedData><Point><coordinates>\(kmlCoordinate(p))</coordinates></Point></Placemark>"
        return s
    }

    // MARK: - Google Records.json (read by road_tracks.py with accuracy and mode per point)

    static func records(_ tracks: [ExportTrack]) throws -> Data {
        let local = TimeFormats.local()
        let all = tracks.flatMap { $0.points }.sorted { $0.time < $1.time }
        let modes = recordsModes(all)

        var locations: [[String: Any]] = []
        locations.reserveCapacity(all.count)
        for (p, mode) in zip(all, modes) {
            let stamp = local.format(p.time)
            var r: [String: Any] = [
                "latitudeE7": Int((p.latitude * 1e7).rounded()),
                "longitudeE7": Int((p.longitude * 1e7).rounded()),
                "timestamp": stamp,
            ]
            if let v = p.horizontalAccuracy { r["accuracy"] = rounded(v) }
            if let v = p.altitude { r["altitude"] = rounded(v) }
            if let v = p.verticalAccuracy { r["verticalAccuracy"] = rounded(v) }
            if let v = p.speed { r["velocity"] = rounded(v, 2) }
            if let v = p.course { r["heading"] = rounded(v) }
            if let v = p.speedAccuracy { r["velocityAccuracy"] = rounded(v, 2) }
            if let v = p.courseAccuracy { r["headingAccuracy"] = rounded(v) }
            if let mode {
                let candidate: [String: Any] = ["type": mode, "confidence": 100]
                let reading: [String: Any] = ["timestamp": stamp, "activity": [candidate]]
                r["activity"] = [reading]
            }
            locations.append(r)
        }
        var out: [String: Any] = ["locations": locations]
        let seen = tracks.flatMap(\.seen)
        if !seen.isEmpty {
            out["waytraceSeen"] = seen.map { ["latitude": $0.latitude, "longitude": $0.longitude, "time": $0.time.timeIntervalSince1970] }
        }
        return try JSONSerialization.data(withJSONObject: out,
                                          options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Core Motion label -> Google activity type, as road_tracks.py groups them
    /// (IN_VEHICLE = drive, WALKING/RUNNING = walk, ON_BICYCLE = bike, STILL = dropped).
    /// A "stationary" point between two points of the same moving type (a pause at a
    /// crosswalk or a red light) takes that type, so the trip isn't cut in two there.
    static func recordsModes(_ points: [TrackPoint]) -> [String?] {
        func google(_ label: String?) -> String? {
            switch label ?? "" {
            case "automotive": return "IN_VEHICLE"
            case "cycling": return "ON_BICYCLE"
            case "running": return "RUNNING"
            case "walking": return "WALKING"
            case "stationary": return "STILL"
            default: return nil
            }
        }
        var modes = points.map { google($0.activity) }
        var i = 0
        while i < modes.count {
            guard modes[i] == "STILL" else { i += 1; continue }
            var j = i
            while j < modes.count, modes[j] == "STILL" { j += 1 }
            // run of STILL is i..<j
            if i > 0, j < modes.count, let before = modes[i - 1], before == modes[j], before != "STILL" {
                for k in i..<j { modes[k] = before }
            }
            i = j
        }
        return modes
    }

    // MARK: - GPX 1.1

    static func gpx(_ tracks: [ExportTrack], title: String) -> String {
        var x: [String] = []
        x.append(#"<?xml version="1.0" encoding="UTF-8"?>"#)
        x.append(#"<gpx version="1.1" creator="Waytrace" xmlns="http://www.topografix.com/GPX/1/1" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:wt="urn:waytrace:gpx:1" xsi:schemaLocation="http://www.topografix.com/GPX/1/1 http://www.topografix.com/GPX/1/1/gpx.xsd">"#)
        x.append("<metadata><name>\(xml(title))</name><time>\(TimeFormats.utc.format(Date()))</time></metadata>")
        for track in tracks where !track.points.isEmpty {
            x.append("<trk><name>\(xml(track.name))</name>")
            for seg in Geo.segments(track.points) {
                x.append("<trkseg>")
                for p in seg {
                    var s = String(format: #"<trkpt lat="%.7f" lon="%.7f">"#, p.latitude, p.longitude)
                    if let v = p.altitude { s += String(format: "<ele>%.1f</ele>", v) }
                    s += "<time>\(TimeFormats.utc.format(p.time))</time>"
                    var ext = ""
                    if let v = p.horizontalAccuracy { ext += String(format: "<wt:hacc>%.1f</wt:hacc>", v) }
                    if let v = p.verticalAccuracy { ext += String(format: "<wt:vacc>%.1f</wt:vacc>", v) }
                    if let v = p.speed { ext += String(format: "<wt:speed>%.2f</wt:speed>", v) }
                    if let v = p.speedAccuracy { ext += String(format: "<wt:speedacc>%.2f</wt:speedacc>", v) }
                    if let v = p.course { ext += String(format: "<wt:course>%.1f</wt:course>", v) }
                    if let v = p.courseAccuracy { ext += String(format: "<wt:courseacc>%.1f</wt:courseacc>", v) }
                    if let v = p.activity { ext += "<wt:activity>\(xml(v))</wt:activity>" }
                    if !ext.isEmpty { s += "<extensions>\(ext)</extensions>" }
                    s += "</trkpt>"
                    x.append(s)
                }
                x.append("</trkseg>")
            }
            x.append("</trk>")
        }
        x.append("</gpx>")
        return x.joined(separator: "\n") + "\n"
    }

    // MARK: - CSV

    static func csv(_ tracks: [ExportTrack]) -> String {
        var text = "session," + TrackPoint.csvHeader + "\n"
        for track in tracks {
            for p in track.points { text += "\(track.name),\(p.csvLine)\n" }
        }
        return text
    }

    // MARK: - Helpers

    private static func kmlCoordinate(_ p: TrackPoint) -> String {
        String(format: "%.7f,%.7f", p.longitude, p.latitude)
    }

    private static func rounded(_ v: Double, _ places: Int = 1) -> Double {
        let f = pow(10, Double(places))
        return (v * f).rounded() / f
    }

    static func xml(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// The other way around.
    static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
