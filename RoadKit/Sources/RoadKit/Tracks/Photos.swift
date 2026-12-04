import Foundation

/// road_tracks.Photo: a photo or video's time and place, from a photo list.
public struct Photo {
    public var name: String
    public var t: Stamp?
    public var lat: Double?
    public var lon: Double?
    public var acc: Double?
    public var alt: Double?
    public var video: Bool

    public init(_ name: String, _ t: Stamp?, _ lat: Double?, _ lon: Double?, _ acc: Double? = nil,
                _ alt: Double? = nil, video: Bool = false) {
        self.name = name; self.t = t; self.lat = lat; self.lon = lon; self.acc = acc; self.alt = alt; self.video = video
    }
}

extension Tracks {
    // MARK: - Photos: extra points for the trips they were taken on, and markers on a line

    /// The columns of a photo list, as Waytrace writes it.
    public static let photoListColumns = ["name", "time", "latitude", "longitude", "accuracy_m", "altitude_m", "video"]
    /// A photo joins a trip only if getting to it and back on course is possible in the time
    /// between the trip's points either side, at this speed (m/s), give or take photoSlackM plus
    /// the photo's own accuracy each way.
    static let photoVmax: [String: Double] = ["drive": 45.0, "bike": 15.0, "walk": 4.0, "other": 45.0]
    static let photoSlackM = 100.0

    static func num(_ v: String?) -> Double? {
        guard let v, let x = RoadWidths.pyFloat(Py.strip(v)), x.isFinite else { return nil }
        return x
    }

    /// _place: (lat, lon) if it's a real position (not missing, out of range or 0,0).
    static func place(_ lat: Double?, _ lon: Double?) -> (Double?, Double?) {
        guard let lat, let lon, (-90...90).contains(lat), (-180...180).contains(lon), !(lat == 0 && lon == 0) else {
            return (nil, nil)
        }
        return (lat, lon)
    }

    /// read_photo_list: name, time (ISO 8601 with its UTC offset), latitude, longitude,
    /// accuracy_m, altitude_m, video (blank where unknown).
    public static func readPhotoList(_ data: Data) -> [Photo] {
        var d = data
        if d.starts(with: [0xEF, 0xBB, 0xBF]) { d.removeFirst(3) }
        let (_, rows) = CSVReader.dictRows(String(decoding: d, as: UTF8.self))
        return rows.map { row in
            var r: [String: String] = [:]
            for (k, v) in row { r[Py.strip(k).lowercased()] = Py.strip(v ?? "") }
            let (lat, lon) = place(num(r["latitude"]), num(r["longitude"]))
            let name = (r["name"] ?? "").isEmpty ? "photo" : r["name"]!
            return Photo(name, parseTime(r["time"]), lat, lon, num(r["accuracy_m"]), num(r["altitude_m"]),
                         video: ["1", "yes", "true", "y"].contains((r["video"] ?? "").lowercased()))
        }
    }

    /// time_slack: how far off a point's time may be (s). Timeline's path points are stamped
    /// only to the whole minute; other times are taken as exact.
    static func timeSlack(_ p: TrackPoint) -> Double {
        let s = p.t!.date.timeIntervalSince1970
        let whole = s.rounded(.down)
        let micro = ((s - whole) * 1e6).rounded()
        return Int(whole).quotientAndRemainder(dividingBy: 60).remainder == 0 && (micro == 0 || micro == 1e6) ? 60 : 0
    }

    /// photo_slot: the gap (k = between pts[k-1] and pts[k]) a photo with a location goes in:
    /// of the gaps its time allows, the one that adds the least distance to the path.
    static func photoSlot(_ pts: [TrackPoint], _ ph: Photo) -> Int {
        let times = pts.map { $0.t! }
        let t = ph.t!
        let i = bisectRight(times, t)
        func allowed(_ k: Int) -> Bool {
            let lo = k > 0 ? pts[k - 1].t!.adding(seconds: -timeSlack(pts[k - 1])) : nil
            let hi = k < pts.count ? pts[k].t!.adding(seconds: timeSlack(pts[k])) : nil
            return (lo.map { t >= $0 } ?? true) && (hi.map { t <= $0 } ?? true)
        }
        var cands = [i]
        var k = i - 1
        while k >= 0 && allowed(k) { cands.append(k); k -= 1 }
        k = i + 1
        while k <= pts.count && allowed(k) { cands.append(k); k += 1 }
        func added(_ k: Int) -> Double {
            let a = k > 0 ? pts[k - 1] : nil, b = k < pts.count ? pts[k] : nil
            var d = 0.0
            for q in [a, b].compactMap({ $0 }) { d += haversine(q.lat, q.lon, ph.lat!, ph.lon!) }
            if let a, let b { return d - haversine(a.lat, a.lon, b.lat, b.lon) }
            return d
        }
        func key(_ k: Int) -> (Double, Int) { ((added(k) * 1e6).rounded(.toNearestOrEven) / 1e6, abs(k - i)) }
        var best = cands[0]
        for c in cands.dropFirst() where key(c) < key(best) { best = c }
        return best
    }

    /// _backtracks: the photo lies behind a or past b, along the way from a to b, by more
    /// than slack metres.
    static func backtracks(_ a: TrackPoint, _ b: TrackPoint, _ ph: Photo, slack: Double) -> Bool {
        if haversine(a.lat, a.lon, b.lat, b.lon) < 1.0 { return false }
        let kx = cos((a.lat + b.lat) / 2 * .pi / 180) * 111320.0, ky = 111320.0
        let bx = (b.lon - a.lon) * kx, by = (b.lat - a.lat) * ky
        let px = (ph.lon! - a.lon) * kx, py = (ph.lat! - a.lat) * ky
        let len = (bx * bx + by * by).squareRoot()
        let along = (px * bx + py * by) / len
        return along < -slack || along > len + slack
    }

    /// add_photos: each photo with a location, taken during a trip, becomes one more point of
    /// that trip at its time, if it fits: getting there from the trip's point before and on to
    /// the point after must be possible in the time between them. Photos taken while you were
    /// stopped (between trips) or outside the dates aren't used.
    static func addPhotos(_ trips: [Trip], _ photos: [Photo], log: (String) -> Void) -> [Trip] {
        let located = stableSorted(photos.filter { $0.t != nil && $0.lat != nil }) { $0.t! < $1.t! }
        if located.isEmpty { return trips }
        let taken = located.map { $0.t! }
        var done = Set<Int>()
        var used = 0, misfit = 0
        var out: [Trip] = []
        for var trip in trips {
            let pts = trip.points
            if pts.count < 2 || pts.contains(where: { $0.t == nil }) {
                out.append(trip)
                continue
            }
            let times = pts.map { $0.t! }
            let lo = bisectLeft(taken, times[0]), hi = bisectRight(taken, times[times.count - 1])
            var extra: [(Int, TrackPoint)] = []
            let vmax = photoVmax[trip.category] ?? 45.0
            for k in lo..<max(lo, hi) where !done.contains(k) {
                done.insert(k)
                let ph = located[k]
                let i = photoSlot(pts, ph)
                let before = i > 0 ? pts[i - 1] : nil, after = i < pts.count ? pts[i] : nil
                let slack = photoSlackM + (ph.acc ?? 0)
                var reach = 0.0
                for q in [before, after].compactMap({ $0 }) { reach += haversine(q.lat, q.lon, ph.lat!, ph.lon!) }
                let ends = [before, after].compactMap { $0 }
                let span = ends.count == 2
                    ? abs(ends[1].t!.seconds(since: ends[0].t!)) + timeSlack(ends[0]) + timeSlack(ends[1]) : 0
                var fits = reach <= vmax * span + slack * Double(ends.count)
                if fits, let before, let after, backtracks(before, after, ph, slack: slack) { fits = false }
                if fits {
                    extra.append((i, TrackPoint(ph.t, ph.lat!, ph.lon!, ph.acc, nil, "photo")))
                    used += 1
                } else {
                    misfit += 1
                }
            }
            if !extra.isEmpty {
                // each photo goes into its gap; photos in one gap in time order
                let merged = pts.enumerated().map { (pos: Double($0.offset), kind: 0, t: $0.element.t!, n: $0.offset, p: $0.element) }
                    + extra.enumerated().map { (pos: Double($0.element.0) - 0.5, kind: 1, t: $0.element.1.t!, n: $0.offset, p: $0.element.1) }
                trip.points = merged.sorted {
                    $0.pos != $1.pos ? $0.pos < $1.pos : $0.kind != $1.kind ? $0.kind < $1.kind
                        : $0.t != $1.t ? $0.t < $1.t : $0.n < $1.n
                }.map(\.p)
            }
            out.append(trip)
        }
        let rest = located.count - used - misfit
        var parts = ["\(used) added to the trips they were taken on"]
        if rest > 0 { parts.append("\(rest) taken while stopped or outside these trips") }
        if misfit > 0 { parts.append("\(misfit) off the trip's path at the time (left out)") }
        log("  Photos with a location: \(parts.joined(separator: "; ")).")
        return out
    }

    // MARK: - The line: every point in time order, with photos, like a Waytrace recording's KML

    static let lineBreakSeconds = 30.0 * 60
    static let lineBreakM = 1000.0
    static let photoMaxGap = 10.0 * 60
    static let leaveTime = 60.0

    /// line_points: the points for a line, in time order: untimed points and stray jumps out,
    /// each with its travel mode where the file gives one.
    static func linePoints(_ points: [TrackPoint], _ activities: [Activity]) -> [TrackPoint] {
        let timed = assignModes(points, activities).filter { $0.t != nil }
        return dropSpikes(stableSorted(timed) { $0.t! < $1.t! })
    }

    /// line_pieces: indexes where each piece of the line starts (after a long, far gap).
    static func linePieces(_ pts: [TrackPoint]) -> [Int] {
        var starts = [0]
        for i in pts.indices.dropFirst() {
            let a = pts[i - 1], b = pts[i]
            if b.t!.seconds(since: a.t!) > lineBreakSeconds && dist(a, b) > lineBreakM { starts.append(i) }
        }
        return starts
    }

    /// place_photo: where the line puts you at time t (Waytrace's PhotoPlacer.position).
    static func placePhoto(_ t: Stamp, _ pts: [TrackPoint], _ pieceOf: [Int]) -> (Double, Double)? {
        if pts.isEmpty { return nil }
        let i = bisectLeft(pts.map { $0.t! }, t)
        let a = i > 0 ? pts[i - 1] : nil, b = i < pts.count ? pts[i] : nil
        if let a, let b, pieceOf[i - 1] == pieceOf[i] {
            let span = b.t!.seconds(since: a.t!)
            let moved = dist(a, b)
            var f: Double
            if span <= 2 * leaveTime || moved / span > 0.5 {
                f = span > 0 ? t.seconds(since: a.t!) / span : 0
            } else {
                let left = b.t!.adding(seconds: -leaveTime)
                f = t <= left ? 0 : t.seconds(since: left) / leaveTime
            }
            f = min(1, max(0, f))
            return (a.lat + (b.lat - a.lat) * f, a.lon + (b.lon - a.lon) * f)
        }
        let cands = [a, b].compactMap { $0 }
        var near = cands[0]
        for q in cands.dropFirst() where abs(q.t!.seconds(since: t)) < abs(near.t!.seconds(since: t)) { near = q }
        return abs(near.t!.seconds(since: t)) <= photoMaxGap ? (near.lat, near.lon) : nil
    }

    static func xml(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func utc(_ t: Stamp) -> String { Stamp(t.date, offset: 0).format("yyyy-MM-dd'T'HH:mm:ss'Z'") }
    static func isoLocal(_ t: Stamp) -> String { t.localTime.format("yyyy-MM-dd'T'HH:mm:ssxxx") }

    static let lineStyles = [
        #"<Style id="track"><LineStyle><color>ff0000ff</color><width>4</width></LineStyle></Style>"#,
        #"<Style id="fix"><IconStyle><scale>0.6</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/placemark_circle.png</href></Icon></IconStyle><LabelStyle><scale>0</scale></LabelStyle></Style>"#,
    ]
    static let photoStyles = [
        #"<Style id="wtPhoto"><IconStyle><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/camera.png</href></Icon></IconStyle></Style>"#,
        #"<Style id="wtPhotoByTime"><IconStyle><color>ff00ccff</color><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/camera.png</href></Icon></IconStyle></Style>"#,
        #"<Style id="wtVideo"><IconStyle><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/movies.png</href></Icon></IconStyle></Style>"#,
        #"<Style id="wtVideoByTime"><IconStyle><color>ff00ccff</color><scale>1.1</scale><Icon><href>http://maps.google.com/mapfiles/kml/shapes/movies.png</href></Icon></IconStyle></Style>"#,
    ]

    /// line_kml: KML text in the layout of a Waytrace recording's KML: a red line (broken at
    /// long, far gaps) through every point and photo in time order, then a folder of the points
    /// and photos. Returns (text, photos placed, photos without a place).
    static func lineKML(title: String, folder: String, _ pts: [TrackPoint], _ photos: [Photo]) throws
        -> (text: String, placed: Int, unplaced: Int) {
        if pts.isEmpty { throw InputError("No points to draw.") }
        let starts = Set(linePieces(pts))
        var pieceOf: [Int] = [], n = -1
        for i in pts.indices {
            if starts.contains(i) { n += 1 }
            pieceOf.append(n)
        }
        let days = (pts[0].t!.localDate, pts[pts.count - 1].t!.localDate)
        let multiDay = days.0 != days.1
        func clock(_ t: Stamp) -> String { t.localTime.format(multiDay ? "yyyy-MM-dd HH:mm:ss" : "HH:mm:ss") }

        // A photo stamped only in UTC shows in the local time of the point nearest to it.
        let ptimes = pts.map { $0.t! }
        func localized(_ ph: Photo) -> Photo {
            guard let t = ph.t, t.offset == 0 else { return ph }
            let i = bisectLeft(ptimes, t)
            var near: TrackPoint?
            for j in [i - 1, i] where j >= 0 && j < pts.count {
                if near == nil || abs(pts[j].t!.seconds(since: t)) < abs(near!.t!.seconds(since: t)) { near = pts[j] }
            }
            if let near, near.t!.offset != 0, abs(near.t!.seconds(since: t)) <= 12 * 3600 {
                var p = ph
                p.t = Stamp(t.date, offset: near.t!.offset)
                return p
            }
            return ph
        }

        // Each photo's gap in the line: where it fits best for a photo with a location, its
        // place in time for one placed by time. Photos keep their own order.
        let times = ptimes
        var markers: [(ph: Photo, lat: Double, lon: Double, source: String, slot: Int)] = []
        var unplaced = 0, lastSlot = 0
        for ph in stableSorted(photos.filter { $0.t != nil }.map(localized), by: { $0.t! < $1.t! }) {
            let d = ph.t!.localDate
            if !(days.0 <= d && d <= days.1) { continue }
            let slot: Int
            if let lat = ph.lat, let lon = ph.lon {
                slot = max(lastSlot, photoSlot(pts, ph))
                markers.append((ph, lat, lon, "photo", slot))
            } else if let spot = placePhoto(ph.t!, pts, pieceOf) {
                slot = max(lastSlot, bisectRight(times, ph.t!))
                markers.append((ph, spot.0, spot.1, "line", slot))
            } else {
                unplaced += 1
                continue
            }
            lastSlot = slot
        }

        // The line: the points in time order, each photo in its gap.
        var verts = pts.enumerated().map { (pos: Double($0.offset), kind: 0, k: $0.offset, lat: $0.element.lat, lon: $0.element.lon, piece: pieceOf[$0.offset]) }
        for (k, m) in markers.enumerated() {
            verts.append((Double(m.slot) - 0.5, 1, k, m.lat, m.lon, pieceOf[max(0, m.slot - 1)]))
        }
        verts.sort { $0.pos != $1.pos ? $0.pos < $1.pos : $0.kind != $1.kind ? $0.kind < $1.kind : $0.k < $1.k }
        var lines: [Int: [String]] = [:]
        for v in verts { lines[v.piece, default: []].append("\(PyFmt.f(v.lon, 7)),\(PyFmt.f(v.lat, 7))") }

        var x = [#"<?xml version="1.0" encoding="UTF-8"?>"#, #"<kml xmlns="http://www.opengis.net/kml/2.2">"#,
                 "<Document>", "<name>\(xml(title))</name>"] + lineStyles + (markers.isEmpty ? [] : photoStyles)
        x += ["<Folder>", "<name>\(xml(folder))</name>"]
        let drawn = lines.keys.sorted().map { lines[$0]! }.filter { $0.count >= 2 }
        if !drawn.isEmpty {
            x += ["<Placemark>", "<name>Track</name>",
                  "<TimeSpan><begin>\(utc(pts[0].t!))</begin><end>\(utc(pts[pts.count - 1].t!))</end></TimeSpan>",
                  "<styleUrl>#track</styleUrl>", "<MultiGeometry>"]
            for coords in drawn {
                x += ["<LineString><tessellate>1</tessellate><coordinates>", coords.joined(separator: " "),
                      "</coordinates></LineString>"]
            }
            x += ["</MultiGeometry>", "</Placemark>"]
        }

        func dataXML(_ data: [(String, String)]) -> String {
            data.map { "<Data name=\"\($0.0)\"><value>\(xml($0.1))</value></Data>" }.joined()
        }
        var items: [(pos: Double, kind: Int, k: Int, s: String)] = []
        for (k, p) in pts.enumerated() {
            var data = [("time_local", isoLocal(p.t!)), ("time_utc", utc(p.t!)),
                        ("latitude", PyFmt.f(p.lat, 7)), ("longitude", PyFmt.f(p.lon, 7))]
            if let acc = p.acc { data.append(("horizontal_accuracy_m", PyFmt.f(acc, 1))) }
            if let mode = p.mode, !mode.isEmpty { data.append(("activity", mode)) }
            let s = "<Placemark><name>\(clock(p.t!))</name><TimeStamp><when>\(utc(p.t!))</when></TimeStamp>"
                + "<styleUrl>#fix</styleUrl><ExtendedData>" + dataXML(data)
                + "</ExtendedData><Point><coordinates>\(PyFmt.f(p.lon, 7)),\(PyFmt.f(p.lat, 7))</coordinates></Point></Placemark>"
            items.append((Double(k), 0, k, s))
        }
        for (k, m) in markers.enumerated() {
            let ph = m.ph, t = ph.t!
            let before = m.slot > 0 ? pts[m.slot - 1] : nil, after = m.slot < pts.count ? pts[m.slot] : nil
            let kind = ph.video ? "video" : "photo"
            let how = m.source == "photo" ? "location from the \(kind)" : "no location in the \(kind), so placed on the line by time"
            var desc = "Taken \(clock(t)), \(how)."
            if let before, let after {
                desc += " Between the points at \(clock(before.t!)) and \(clock(after.t!))."
            } else if let before {
                desc += " After the last point (\(clock(before.t!)))."
            } else if let after {
                desc += " Before the first point (\(clock(after.t!)))."
            }
            var data = [("file_name", ph.name), ("time_local", isoLocal(t)), ("time_utc", utc(t)),
                        ("location_source", m.source), ("latitude", PyFmt.f(m.lat, 7)), ("longitude", PyFmt.f(m.lon, 7))]
            if let alt = ph.alt { data.append(("altitude_m", PyFmt.f(alt, 1))) }
            if let before { data.append(("point_before_time", isoLocal(before.t!))) }
            if let after { data.append(("point_after_time", isoLocal(after.t!))) }
            let style = "wt" + (ph.video ? "Video" : "Photo") + (m.source == "photo" ? "" : "ByTime")
            let s = "<Placemark><name>\(xml(ph.name))</name><description>\(xml(desc))</description>"
                + "<TimeStamp><when>\(utc(t))</when></TimeStamp><styleUrl>#\(style)</styleUrl><ExtendedData>" + dataXML(data)
                + "</ExtendedData><Point><coordinates>\(PyFmt.f(m.lon, 7)),\(PyFmt.f(m.lat, 7))</coordinates></Point></Placemark>"
            items.append((Double(m.slot) - 0.5, 1, k, s))
        }
        items.sort { $0.pos != $1.pos ? $0.pos < $1.pos : $0.kind != $1.kind ? $0.kind < $1.kind : $0.k < $1.k }
        let nPh = markers.count
        x += ["<Folder>", nPh > 0 ? "<name>Points and photos (\(nPh) photo\(nPh == 1 ? "" : "s"))</name>" : "<name>Points</name>"]
        x += items.map(\.s)
        x += ["</Folder>", "</Folder>", "</Document>", "</kml>"]
        return (x.joined(separator: "\n") + "\n", nPh, unplaced)
    }
}
