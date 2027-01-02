import Foundation

/// The OSM roads for a whole --track run, downloaded once: every grid cell any trip passes
/// through is fetched in one pass, then each trip group takes the ways near its own cells.
/// Railway tracks and stations come along for the stretches that may have been on a train.
final class TrackRoads {
    var ways: [Int64: NetWay] = [:]
    var order: [Int64] = []
    var nodes: [Int64: LatLon] = [:]
    var missing = Set<Tracks.Cell>()
    var wayCells: [Int64: Set<Tracks.Cell>] = [:]

    init(_ engine: RoadToKML, _ trips: [Trip], rides: [Ride] = [], wait: Bool) throws {
        var cellTypes: [Tracks.Cell: Set<String>] = [:], cellOrder: [Tracks.Cell] = []
        func add(_ cells: Set<Tracks.Cell>, _ types: Set<String>) {
            for c in cells.sorted() {
                if cellTypes[c] == nil { cellOrder.append(c) }
                cellTypes[c, default: []].formUnion(types)
            }
        }
        let rails = Set(TrackRules.networkTypes["train"]!)
        for t in trips {
            add(Tracks.tripCells(t), Set(TrackRules.networkTypes[t.category] ?? []).union(rides.isEmpty ? [] : rails))
        }
        for r in rides {
            for p in [r.points[0], r.points[r.points.count - 1]] {
                add(Trains.endCells(p), (cellTypes[Tracks.pointCell(p.lat, p.lon)] ?? []).union(rails))
            }
            add(Trains.gapCells(r), rails)
        }
        var byTypes: [Set<String>: Set<Tracks.Cell>] = [:], typeOrder: [Set<String>] = []
        for c in cellOrder {
            let ty = cellTypes[c]!
            if byTypes[ty] == nil { typeOrder.append(ty) }
            byTypes[ty, default: []].insert(c)
        }
        typeOrder = Tracks.stableSorted(typeOrder) { byTypes[$0]!.count > byTypes[$1]!.count }
        var jobs: [(Set<String>, [Box])] = []
        for ty in typeOrder {
            for batch in Tracks.batchBoxes(Tracks.cellsToBoxes(byTypes[ty]!)) { jobs.append((ty, batch)) }
        }
        let km2 = jobs.reduce(0.0) { $0 + $1.1.reduce(0.0) { $0 + Tracks.boxAreaKm2($1) } }
        engine.log("\n  Downloading OSM roads for all trips at once: \(jobs.count) request(s), \(PyFmt.f(km2, 0)) km² in total")
        var down = 0
        for (i, job) in jobs.enumerated() {
            if down >= 2 && !wait {
                for (_, rest) in jobs[i...] { markMissing(rest) }
                engine.log("  The OSM servers aren't answering; skipping the other \(jobs.count - i) request(s). Re-run with --wait to keep retrying.")
                break
            }
            if jobs.count > 1 { engine.log("  OSM request \(i + 1) of \(jobs.count)") }
            var failed: [Box] = []
            var budget = 8
            let (w, n, _) = try engine.fetchTrackNetwork(job.1, job.0, wait: wait, depth: 0, budget: &budget, failed: &failed)
            markMissing(failed)
            for way in w {
                if ways[way.id] == nil { order.append(way.id) }
                ways[way.id] = way
            }
            nodes.merge(n) { $1 }
            down = (!failed.isEmpty && w.isEmpty) ? down + 1 : 0
        }
        engine.missing.cells += missing.count
        for wid in order {
            let pts = ways[wid]!.nodes.compactMap { nodes[$0] }
            wayCells[wid] = pts.isEmpty ? [] : Tracks.lineCells(pts)
        }
        engine.log("  \(TrackRoads.countRoads(ways.values)) OSM road way(s) downloaded" + (missing.isEmpty ? "." : "; \(missing.count) map cell(s) couldn't be downloaded."))
    }

    static func countRoads(_ ways: some Sequence<NetWay>) -> Int { ways.reduce(0) { $0 + ($1.tags["highway"] == nil ? 0 : 1) } }

    func markMissing(_ boxes: [Box]) {
        let d = Tracks.cellDeg
        for b in boxes {
            let r0 = Int((b.s / d).rounded()), r1 = Int((b.n / d).rounded())
            let c0 = Int((b.w / d).rounded()), c1 = Int((b.e / d).rounded())
            for r in stride(from: r0, to: r1, by: 1) { for c in stride(from: c0, to: c1, by: 1) { missing.insert(Tracks.Cell(r: r, c: c)) } }
        }
    }

    /// for_cells: (ways, nodes, complete) for the roads in and next to the cells.
    func forCells(_ cells: Set<Tracks.Cell>) -> ([NetWay], [Int64: LatLon], Bool) {
        let near = Tracks.dilateCells(cells)
        let ws = order.filter { !(wayCells[$0] ?? []).isDisjoint(with: near) }.map { ways[$0]! }
        var ns: [Int64: LatLon] = [:]
        for w in ws { for n in w.nodes { if let p = nodes[n] { ns[n] = p } } }
        return (ws, ns, cells.isDisjoint(with: missing))
    }
}

extension RoadToKML {
    /// build_network_query: all roads of the given types in each (south, west, north, east) box.
    static func buildNetworkQuery(_ boxes: [Box], _ types: Set<String>) -> String {
        let roads = types.filter { !$0.hasPrefix("railway:") }.sorted().joined(separator: "|")
        let rails = types.filter { $0.hasPrefix("railway:") }.map { String($0.dropFirst(8)) }.sorted().joined(separator: "|")
        var lines: [String] = []
        for b in boxes {
            let box = "(\(PyFmt.f(b.s, 6)),\(PyFmt.f(b.w, 6)),\(PyFmt.f(b.n, 6)),\(PyFmt.f(b.e, 6)));"
            if !roads.isEmpty { lines.append("  way[\"highway\"~\"^(\(roads))$\"]\(box)") }
            if !rails.isEmpty {
                lines.append("  way[\"railway\"~\"^(\(rails))$\"]\(box)")
                lines.append("  node[\"railway\"~\"^(\(Trains.stations.joined(separator: "|")))$\"]\(box)")
            }
        }
        return "[out:json][timeout:180];\n(\n" + lines.joined(separator: "\n") + "\n);\nout body;\n>;\nout skel qt;\n"
    }

    /// parse_overpass_network: a station is kept as a way of its one node, with the node's id
    /// made negative.
    static func parseNetwork(_ data: OverpassReply) -> ([NetWay], [Int64: LatLon]) {
        var nodes: [Int64: LatLon] = [:], ways: [NetWay] = []
        for e in data.elements {
            if e.type == "node", let la = e.lat, let lo = e.lon {
                nodes[e.id] = (la, lo)
                if e.tags["railway"] != nil { ways.append(NetWay(id: -e.id, tags: e.tags, nodes: [e.id])) }
            } else if e.type == "way" { ways.append(NetWay(id: e.id, tags: e.tags, nodes: e.nodes)) }
        }
        return (ways, nodes)
    }

    /// fetch_track_network: the roads in the boxes. If Overpass can't finish, split the
    /// request in half and try each half (up to 8 extra requests per call).
    func fetchTrackNetwork(_ boxes: [Box], _ types: Set<String>, wait: Bool, depth: Int, budget: inout Int,
                           failed: inout [Box]) throws -> ([NetWay], [Int64: LatLon], Bool) {
        guard let data = try overpassJSON(RoadToKML.buildNetworkQuery(boxes, types), waitMode: wait, returnErrors: true) else {
            failed += boxes
            return ([], [:], false)
        }
        if !Overpass.error(data).isEmpty {
            budget -= 2
            if boxes.count == 1 || depth >= 6 || budget < 0 {
                log("  WARNING: Overpass couldn't return the roads for one area even after splitting; that stretch will be left out.")
                failed += boxes
                return ([], [:], false)
            }
            log("  Splitting this request into two smaller ones (\(boxes.count) boxes)...")
            let half = boxes.count / 2
            let (w1, n1, ok1) = try fetchTrackNetwork(Array(boxes[..<half]), types, wait: wait, depth: depth + 1, budget: &budget, failed: &failed)
            let (w2, n2, ok2) = try fetchTrackNetwork(Array(boxes[half...]), types, wait: wait, depth: depth + 1, budget: &budget, failed: &failed)
            return (w1 + w2, n1.merging(n2) { $1 }, ok1 && ok2)
        }
        let (w, n) = RoadToKML.parseNetwork(data)
        return (w, n, true)
    }

    /// _find_trains: the train rides among the stretches that weren't on foot.
    func findTrains(_ rides: [Ride], _ osmRoads: TrackRoads) throws -> [TrainRide] {
        var trains: [TrainRide] = []
        for ride in rides {
            try checkCancel()
            let ends = [ride.points[0], ride.points[ride.points.count - 1]]
            let cells = ends.reduce(Trains.gapCells(ride).union(Tracks.tripCells(Trip("train", ride.points)))) { $0.union(Trains.endCells($1)) }
            let (ways, nodes, _) = osmRoads.forCells(cells)
            let utm = UTM(longitudes: ride.points.map(\.lon))
            var net: RoadNetwork?
            let found = try Trains.findTrains(ride, Trains.Rails(ways, nodes, utm)) { part in
                let roads = net ?? RoadNetwork(ways, nodes, category: "other", utm: utm)
                net = roads
                return try Tracks.matchTrip(roads, Trip("other", part.points))
            }
            trains += found
            if ride.known && found.isEmpty {
                let a = ride.points[0].t!.localTime.format("yyyy-MM-dd HH:mm")
                log("  Note: the train ride from \(a) doesn't fit any track on the map; it's left out.")
            }
        }
        trains = Tracks.stableSorted(trains) { $0.points[0].t! < $1.points[0].t! }
        for t in trains {
            let a = t.points[0].t!.localTime.format("yyyy-MM-dd HH:mm"), b = t.points[t.points.count - 1].t!.localTime.format("HH:mm")
            let places = t.start.isEmpty || t.end.isEmpty ? "" : ", \(t.start) to \(t.end)"
            let line = t.name.isEmpty ? "" : " (\(t.name))"
            log("  Train: \(a) to \(b)\(places)\(line), \(PyFmt.f(RoadToKML.km(t.result.lines), 1)) km of track.")
        }
        return trains
    }

    func trackOutputName(_ o: Options, _ sourceTags: [String], tag: String? = nil) -> String {
        var part: String
        if let d = o.date, Py.strip(d).lowercased() != "all" {
            part = Py.strip(d).replacingOccurrences(of: "..", with: "_to_")
        } else {
            let base = o.track![0].replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
            part = Planning.safeName(Re.sub(Re.compile("\\.[^.]+$"), "", base))
        }
        var stem = Planning.safeName("track_\(part)")
        if stem.isEmpty { stem = "track" }
        let suffix = "_" + (tag ?? (sourceTags.isEmpty ? ["osm"] : sourceTags).joined(separator: "_")) + ".kml"
        return String(stem.prefix(Planning.maxFilenameLength - suffix.count)).trimmingTrailing(in: "._-") + suffix
    }

    /// _line_output_name: --line-only: --output as given; --line: --output with _line added;
    /// otherwise track_<dates>_line.kml.
    func lineOutputName(_ o: Options) -> String {
        let out = Py.strip(o.output)
        if !out.isEmpty && o.lineOnly { return out }
        if !out.isEmpty {
            let (stem, ext) = Planning.splitExt(out)
            return "\(stem)_line\(ext.isEmpty ? ".kml" : ext)"
        }
        return trackOutputName(o, [], tag: "line")
    }

    /// read_photos, for the app: photo lists (.csv) only. Photo files and folders are read
    /// by road_to_kml.py on a computer; on iPhone, Waytrace writes the photo library's times
    /// and places as a photo list.
    func readPhotos(_ paths: [String]) throws -> [Photo] {
        var photos: [Photo] = []
        for p in paths {
            let url = resolvePath(p)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                throw InputError("Photos: can't find \(p).")
            }
            guard !isDir.boolValue, p.lowercased().hasSuffix(".csv") else {
                throw InputError("Photos: \(p) isn't a photo list (.csv). Photo files and folders are read by road_to_kml.py on a computer.")
            }
            let got = Tracks.readPhotoList(try Data(contentsOf: url))
            log("  \((p as NSString).lastPathComponent): photo list, \(got.count) photo(s)")
            photos += got
        }
        return photos.filter { $0.t != nil }
    }

    /// The recordings in these folders and files that may hold points on the dates, read.
    func recordingSource(_ paths: [String]) -> Tracks.RecordingSource {
        { [unowned self] first, last in
            let names = try recordingNames(paths)
            let keep = Tracks.recordingFiles(names, first: first, last: last)
            return (try keep.map { (path: $0, data: try Data(contentsOf: self.resolvePath($0))) }, names.count)
        }
    }

    func recordingNames(_ paths: [String]) throws -> [String] {
        var names: [String] = []
        for p in paths {
            let url = resolvePath(p)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                throw InputError("Recordings: can't find \(p).")
            }
            if isDir.boolValue {
                let items = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
                names += Tracks.recordingsInFolder(items).map { (p as NSString).appendingPathComponent($0) }
            } else {
                names.append(p)
            }
        }
        return names
    }

    /// _write_line: save the line KML; returns its file name.
    func writeLine(_ o: Options, _ read: Tracks.Read, _ photos: [Photo]) throws -> String {
        let pts = Tracks.linePoints(read.points, read.activities)
        if pts.count < 2 { throw fail("Not enough timed points on those dates to draw a line.") }
        let when = o.date.map { Py.strip($0).lowercased() != "all" && !$0.isEmpty ? " \($0)" : "" } ?? ""
        let folder = o.track!.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        let (text, placed, unplaced) = try Tracks.lineKML(title: "Line: track\(when)", folder: folder, pts, photos)
        let (output, note) = Planning.uniqueOutput(lineOutputName(o)) { FileManager.default.fileExists(atPath: outputURL($0).path) }
        if let note { log(note) }
        try Data(text.utf8).write(to: outputURL(output), options: .atomic)
        var n = photos.isEmpty ? "" : ", \(placed) photo(s)"
        if unplaced > 0 { n += "; \(unplaced) photo(s) without a location were too far in time from any point to place" }
        log("\n  Line: \(pts.count) point(s)\(n).")
        log("  Saved: \(output)")
        outputs.append(output)
        lastLineOutput = output
        return output
    }

    static func junctionPolys(_ net: RoadNetwork, _ res: MatchResult, _ on: Bool) throws -> [Geometry] {
        guard on else { return [] }
        return try net.junctionNodes(res.nodes, res.wayIDs).compactMap { n, ws in
            try RoadGeom.junctionDisc(net.xy[n]!, ws.map { roadWidth(net.wayTags[$0] ?? [:]) })
        }
    }

    static func km(_ lines: [TaggedLine]) -> Double { lines.reduce(0) { $0 + $1.line.length } / 1000 }

    /// _detoured: matched road far longer than the trip itself (usually a road missing from
    /// the map, so the matcher went around it).
    static func detoured(_ lines: [TaggedLine], _ trip: Trip) -> Bool {
        !lines.isEmpty && km(lines) > 1.5 * Tracks.tripLengthKm(trip) + 0.2
    }

    /// _outside: parts of lines more than gap m from every line in others.
    static func outside(_ lines: [TaggedLine], _ others: [TaggedLine], gap: Double = 20, minLen: Double = 30) throws -> [TaggedLine] {
        if others.isEmpty { return lines }
        let zone = try Geometry.unaryUnion(others.map(\.line)).buffer(gap)
        var out: [TaggedLine] = []
        for (line, tags) in lines {
            for part in RoadGeom.lineParts(try line.difference(zone)) where part.length >= minLen { out.append((part, tags)) }
        }
        return out
    }

    /// run_tracks: map-match GPS history onto OSM and/or TIGER/Line roads.
    func runTracks(_ o: Options) throws -> String? {
        if !o.road.isEmpty { throw UsageError("--track and --road can't be used together") }
        let (modes, _) = try Planning.parseSources(o.source)
        if modes == ["xml"] { throw UsageError("--source xml can't be used with --track") }
        if !o.clipFrom.isEmpty || !o.clipTo.isEmpty {
            throw UsageError("--from/--to apply to --road searches (a track is already clipped to where you went)")
        }
        let travel = Re.split(Re.compile("[,\\s]+"), o.travelModes).map { Py.strip($0).lowercased() }.filter { !$0.isEmpty }
        let bad = travel.filter { !TrackRules.categories.contains($0) }
        if !bad.isEmpty {
            throw UsageError("--travel-modes: unknown \(PyFmt.list(bad)) (choose from \(TrackRules.categories.joined(separator: ", ")))")
        }
        if !o.state.isEmpty || !o.county.isEmpty || !o.city.isEmpty {
            log("  Note: --state/--county/--city are ignored with --track (the track sets the area).")
        }
        let useOSM = modes != ["tiger"]
        let tigerAll = modes.contains("tiger")
        let tigerFill = modes == ["auto"]
        let label = ["auto": "OSM, with TIGER/Line where OSM has nothing", "osm": "OSM", "tiger": "TIGER/Line",
                     "osm,tiger": "OSM + TIGER/Line"][modes.joined(separator: ",")]!
        log("\n\(RoadToKML.rule)")
        log("  Road to KML  —  GPS track\(o.date.map { " " + $0 } ?? "")")
        log(RoadToKML.rule)
        log(o.lineOnly ? "  Output: line only" : "  Source: \(label)")

        var trips: [Trip], flights: [String] = [], rides: [Ride] = []
        let points: [TrackPoint], photos: [Photo], around: [Trip]
        let ground = travel.filter { $0 != "train" }
        do {
            photos = try o.photos.map { try readPhotos($0) } ?? []
            func load(_ paths: [String]) throws -> [(path: String, data: Data)] {
                try paths.map { p in
                    guard let d = try? Data(contentsOf: resolvePath(p)) else {
                        throw InputError("[Errno 2] No such file or directory: \(AliasEngine.pyRepr(p))")
                    }
                    return (p, d)
                }
            }
            var read = try Tracks.readPoints(try load(o.track!), dateSpec: o.date, recordings: o.recordings.map { recordingSource($0) }, eve: o.flights,
                                             log: { [unowned self] in self.log($0) })
            if o.flights, let before = o.before {
                read.eve = try Tracks.pointsBefore(try load(before), read.points, eve: read.eve, log: { [unowned self] in self.log($0) })
            }
            if o.line || o.lineOnly {
                let lineOutput = try writeLine(o, read, photos)
                if o.lineOnly {
                    if o.flights { _ = try findFlights(stillThere(Flights.findHops(read.points, eve: read.eve), o)) }
                    log("\nDone. Open \(lineOutput) in Google Earth or any KML viewer.\n")
                    return lineOutput
                }
            }
            let hops = Flights.findHops(read.points, eve: read.eve)
            if o.flights { flights = try findFlights(stillThere(hops, o)) }
            read.points = Flights.withoutAir(read.points, hops, log: { [unowned self] in self.log($0) })
            // Where the phone's "walking" can't be right it's taken back; what wasn't on foot may
            // have been a train, which the map decides below.
            points = Trains.notOnFoot(Tracks.travelPoints(read.points, read.activities, read.visits,
                                                          log: { [unowned self] in self.log($0) }))
            trips = Tracks.splitTrips(points, travelModes: ground)
            if useOSM {
                rides = Trains.findRides(points)
                if travel.contains("train") {
                    rides += Tracks.splitTrips(points, travelModes: ["train"]).map {
                        Ride(points: $0.points, first: false, last: false, dense: false, known: true)
                    }
                }
            }
            around = trips.isEmpty || photos.isEmpty ? trips : Tracks.addPhotos(trips, photos, log: { _ in })
        } catch let e as InputError {
            throw fail(e.description)
        } catch let e as XMLParseError {
            throw fail(e.description)
        }
        let osmRoads = useOSM && !(trips.isEmpty && rides.isEmpty) ? try TrackRoads(self, around, rides: rides, wait: o.wait) : nil
        var trains = try osmRoads.map { try findTrains(rides, $0) } ?? []
        if !trains.isEmpty {
            trips = Tracks.splitTrips(Trains.label(points, trains), travelModes: ground)
            if !travel.contains("train") {
                log("  Trains aren't among the trips to include, so that's left out.")
                trains = []
            }
        }
        if !trips.isEmpty && !photos.isEmpty {
            trips = Tracks.addPhotos(trips, photos, log: { [unowned self] in self.log($0) })
        }
        trips = Tracks.inOrder(trips + trains.map(\.trip))
        // both are in order of time, so the first train trip is the first train's
        let onTrack = Dictionary(uniqueKeysWithValues: zip(trips.filter { $0.category == "train" }.map(\.uid), trains))
        if trips.isEmpty, let last = flights.last {
            log("\nDone. No trips on the ground to map; \(flights.count) flight(s) saved.\n")
            return last
        }
        if trips.isEmpty { throw fail("No trips found for those dates and travel modes.") }

        var byCat: [String: Double] = [:]
        for t in trips { byCat[t.category, default: 0] += Tracks.tripLengthKm(t) }
        log("  \(trips.count) trip(s): " + byCat.keys.sorted().map { "\($0) \(PyFmt.f(byCat[$0]!, 1)) km" }.joined(separator: ", "))
        lastTrips = trips

        var layers: [Layer] = [], used = Set<String>()
        var totalGaps = 0, unmatched = 0
        let groups = groupTripsOverride?(trips) ?? Tracks.groupTrips(trips)
        for (gi, group) in groups.enumerated() {
            try checkCancel()
            let cells = group.reduce(into: Set<Tracks.Cell>()) { $0.formUnion(Tracks.tripCells($1)) }
            let boxes = Tracks.cellsToBoxes(cells)
            let utm = UTM(longitudes: group.flatMap { $0.points.map(\.lon) })
            let crs = CRS.utm(utm)
            let when = group[0].points[0].t.map { ", from \($0.localTime.format("yyyy-MM-dd HH:mm"))" } ?? ""
            log("\n  --- Trip group \(gi + 1) of \(groups.count) (\(group.count) trip(s)\(when)) ---")

            // OSM, from the one download made for the whole run
            var osmRes: [Int: (RoadNetwork, MatchResult)] = [:], osmNets: [String: RoadNetwork] = [:]
            let onRoads = group.filter { onTrack[$0.uid] == nil }
            if let osmRoads {
                let (ways, nodes, complete) = osmRoads.forCells(cells)
                let roads = TrackRoads.countRoads(ways)
                log("  \(roads) OSM road way(s) around the track.")
                if roads == 0 && !onRoads.isEmpty {
                    if complete {
                        let b = boxes[0]
                        log("  WARNING: Overpass answered but found no roads for these trips (first area: south \(PyFmt.repr(b.s)), west \(PyFmt.repr(b.w)), north \(PyFmt.repr(b.n)), east \(PyFmt.repr(b.e))).")
                    } else {
                        log("  WARNING: no OSM road data for these trips (Overpass didn't answer).")
                    }
                } else {
                    if !complete { log("  WARNING: part of the OSM road data is missing.") }
                    for t in onRoads {
                        let net = osmNets[t.category] ?? RoadNetwork(ways, nodes, category: t.category, utm: utm)
                        osmNets[t.category] = net
                        osmRes[t.uid] = (net, try Tracks.matchTrip(net, t))
                    }
                }
            }

            // TIGER/Line, for every trip or only where OSM came up short
            var needTiger: [Trip] = []
            for t in onRoads {
                let r = osmRes[t.uid]
                let offRoad = r.map { Double($0.1.skipped) >= max(3, 0.1 * Double(t.points.count)) } ?? false
                if tigerAll || (tigerFill && (r == nil || r!.1.lines.isEmpty || r!.1.breaks > 0 || offRoad
                                              || RoadToKML.detoured(r!.1.lines, t))) {
                    needTiger.append(t)
                }
            }
            var tigerRes: [Int: (RoadNetwork, MatchResult)] = [:], tigerNets: [String: RoadNetwork] = [:]
            if !needTiger.isEmpty {
                log("  Using TIGER/Line\(tigerAll ? "" : " to fill what OSM couldn't match")...")
                let tcells = needTiger.reduce(into: Set<Tracks.Cell>()) { $0.formUnion(Tracks.tripCells($1)) }
                let (tways, tnodes, counties, tcomplete) = try tigerTrackNetwork(Tracks.cellsToBoxes(tcells))
                if !counties.isEmpty { log("  Counties: \(counties.joined(separator: "; "))") }
                log("  \(tways.count) TIGER/Line road segment(s) around the track.")
                if !tcomplete { log("  WARNING: some TIGER/Line data couldn't be downloaded.") }
                if !tways.isEmpty {
                    for t in needTiger {
                        let net = tigerNets[t.category] ?? RoadNetwork(tways, tnodes, category: t.category, utm: utm)
                        tigerNets[t.category] = net
                        tigerRes[t.uid] = (net, try Tracks.matchTrip(net, t))
                    }
                }
            }

            // results per trip
            for t in group {
                let stamp = t.points[0].t.map { $0.localTime.format("yyyy-MM-dd HH:mm") } ?? "untimed"
                var parts: [String] = []
                var oRes = osmRes[t.uid]
                let g = tigerRes[t.uid]
                var oLines = oRes?.1.lines ?? []
                if tigerFill, !oLines.isEmpty, let g, !g.1.lines.isEmpty, RoadToKML.detoured(oLines, t), !RoadToKML.detoured(g.1.lines, t) {
                    log("  \(stamp)  OSM went the long way round here (a road missing from OSM?); using TIGER/Line for this trip.")
                    oRes = nil
                    oLines = []
                }
                if let track = onTrack[t.uid]?.result {
                    layers.append(Layer(track.lines, crs, "osm"))
                    used.insert("osm")
                    parts.append("\(PyFmt.f(RoadToKML.km(track.lines), 1)) km of track")
                }
                if let oRes, !oLines.isEmpty {
                    layers.append(Layer(oLines, crs, "osm", wayIDs: oRes.1.wayIDs,
                                        junctions: try RoadToKML.junctionPolys(oRes.0, oRes.1, o.junctions)))
                    used.insert("osm")
                    parts.append("\(PyFmt.f(RoadToKML.km(oLines), 1)) km OSM")
                }
                if let g, !g.1.lines.isEmpty {
                    let tLines = tigerAll || oLines.isEmpty ? g.1.lines : try RoadToKML.outside(g.1.lines, oLines)
                    if !tLines.isEmpty {
                        let keep = try Geometry.unaryUnion(tLines.map(\.line)).buffer(1.0)
                        let polys = try RoadToKML.junctionPolys(g.0, g.1, o.junctions).filter { $0.intersects(keep) }
                        layers.append(Layer(tLines, crs, "tiger", junctions: polys))
                        used.insert("tiger")
                        parts.append("\(PyFmt.f(RoadToKML.km(tLines), 1)) km TIGER/Line" + (tigerAll || oLines.isEmpty ? "" : " filling gaps"))
                    }
                }
                // a stretch only counts as a gap if no source covered it
                let gaps = [oRes, g].compactMap { $0?.1.breaks }.min() ?? 0
                totalGaps += gaps
                if parts.isEmpty { unmatched += 1 }
                let note = gaps > 0 && !parts.isEmpty ? ", \(gaps) gap(s)" : ""
                let cat = t.category.padding(toLength: max(5, t.category.count), withPad: " ", startingAt: 0)
                let km = PyFmt.f(Tracks.tripLengthKm(t), 1)
                let kmPadded = String(repeating: " ", count: max(0, 6 - km.count)) + km
                log("  \(stamp)  \(cat)  \(kmPadded) km tracked -> " + (parts.isEmpty ? "nothing matched" : parts.joined(separator: " + ")) + note)
            }
        }

        if layers.isEmpty {
            throw fail("Nothing could be matched to roads." + (useOSM ? " The map servers may be busy: re-run with --wait." : ""), blankLine: true)
        }
        if unmatched > 0 {
            log("\n  WARNING: \(unmatched) trip(s) couldn't be matched to any road" + (useOSM ? " (re-run with --wait if the map servers were busy)." : "."))
        }
        if totalGaps > 0 {
            log("\n  Note: \(totalGaps) gap(s) where a trip couldn't be followed on the road network (missing road, tunnel, or GPS jump); those stretches are left out.")
        }
        if used.contains("osm") { try useOutlines(layers, o) }
        let sourceTags = ["osm", "tiger"].filter { used.contains($0) }
        let output = Py.strip(o.output).isEmpty ? trackOutputName(o, sourceTags) : Py.strip(o.output)
        let roadLabel = o.date.map { "track \($0)" } ?? "track"
        let place = byCat.keys.sorted().joined(separator: ", ") + " trips"
        let sources = sourceTags.map { RoadToKML.sourceLabels[$0]! }.joined(separator: " + ")
        return try finishOutput(layers, o, road: roadLabel, place: place, source: "\(sources) (map-matched GPS track)", output: output)
    }
}
