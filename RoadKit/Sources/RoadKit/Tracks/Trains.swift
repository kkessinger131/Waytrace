import Foundation

/// A stretch that wasn't on foot: road_trains.Ride.
struct Ride {
    var points: [TrackPoint]
    /// Is there anything before it, after it?
    var first: Bool, last: Bool
    /// From a file with a fix every few seconds.
    var dense: Bool
    /// The file itself says it was a train.
    var known = false
}

/// A ride that was on a train: road_trains.TrainRide.
struct TrainRide {
    /// The ride's own points, on foot at the ends...
    var points: [TrackPoint]
    /// ...and the same from station to station.
    var trip: Trip
    var result: MatchResult
    var name: String, start: String, end: String
}

/// road_trains.py: tells train rides from drives and walks in GPS history, so a ride is drawn
/// on the tracks it used and not on the roads beside or above it.
///
/// A phone's own guess isn't enough: on a train it says "automotive", or "walking" when the
/// last steps were yours, and underground there's hardly a fix at all. So each stretch that
/// wasn't on foot, from where you stopped walking to where you walked again, is tried on
/// OpenStreetMap's railway tracks. It was a train if one connected run of track fits its
/// points, it starts and ends at stations on that track, and the track fits clearly better
/// than any road: closer to the points out in the open, and in a tunnel wherever the fixes stop.
enum Trains {
    static let stations = ["station", "halt", "stop", "tram_stop"]

    // Not on foot
    static let walkSpeed = 2.2          // m/s: faster than this over legM isn't walking...
    static let runSpeed = 6.0           // ...or running, when that's what the phone said
    static let legM = 200.0
    static let bikeSpeed = 13.0, bikeM = 400.0  // faster than this (29 mph) for this far isn't cycling
    static let briefS = 60.0            // a guess for less than this, amid another one, is a wrong one
    static let walkM = 150.0            // walking this far ends a ride
    static let waitS = 20.0 * 60        // so does waiting this long
    static let waitM = 60.0             // within this is waiting

    // Train or not
    static let stationM = 400.0         // a ride starts and ends this close to a station
    static let fitM = 30.0              // a point fits the track within this, or twice its accuracy if that's more
    static let fitShare = 0.8           // this share of the points has to fit
    static let minRideM = 400.0
    static let clear = 3.0              // how much better than the road the track has to do (log-odds)
    static let platformM = 150.0        // underground, a fix this close to a station can be from its platform
    /// From stopM before a station to stopM after it, a train that stops takes at least stopS;
    /// at most passS is driving by.
    static let stopM = 80.0, stopS = 25.0, passS = 14.0
    static let gapS = 60.0, gapM = 300.0        // no fixes for this long while moving this far
    static let denseS = 30.0            // in files that have a fix this often while moving, a gap means something

    // MARK: - Stretches that weren't on foot

    static func upper(_ p: TrackPoint) -> String { (p.mode ?? "").uppercased() }

    /// On foot or standing still, as far as the phone knows.
    static func foot(_ p: TrackPoint) -> Bool {
        let c = TrackRules.category(p.mode)
        return c == "walk" || c == nil || upper(p) == "STILL"
    }

    /// On a plane, a boat or a train, says the file.
    static func away(_ p: TrackPoint) -> Bool {
        let c = TrackRules.category(p.mode)
        return (c == "skip" || c == "train") && upper(p) != "STILL"
    }

    /// The most time there can have been between two points (Timeline's, the ones that don't say
    /// how accurate they are, are stamped to the minute).
    static func seconds(_ a: TrackPoint, _ b: TrackPoint) -> Double {
        max(0, b.t!.seconds(since: a.t!)) + max(a.acc == nil ? Tracks.timeSlack(a) : 0, b.acc == nil ? Tracks.timeSlack(b) : 0)
    }

    static func acc(_ p: TrackPoint) -> Double { p.acc ?? TrackRules.noAccSigma }

    static func onFootSpeed(_ a: TrackPoint, _ b: TrackPoint) -> Double {
        upper(a) == "RUNNING" || upper(b) == "RUNNING" ? runSpeed : walkSpeed
    }

    /// For each leg (pts[i] to pts[i + 1]): was it faster than you go on foot? Judged over
    /// legM at least, less the accuracy of the fixes at its ends.
    static func tooFast(_ pts: [TrackPoint]) -> [Bool] {
        let n = pts.count - 1
        let step = zip(pts, pts.dropFirst()).map { Tracks.dist($0, $1) }
        var fast = [Bool](repeating: false, count: n)
        for i in 0..<n {
            var j = i + 1
            if step[i] < legM {
                while j <= n && j - i <= 40 && Tracks.dist(pts[i], pts[j]) < legM {
                    if j == n || step[j] >= legM {
                        j = n + 1
                        break
                    }
                    j += 1
                }
                if j > n || j - i > 40 { continue }
            }
            let a = pts[i], b = pts[j]
            if Tracks.dist(a, b) - acc(a) - acc(b) > onFootSpeed(a, b) * seconds(a, b) {
                for k in i..<j { fast[k] = true }
            }
        }
        // legM can reach into the walk before or after: not the legs that were slow themselves
        // (but without fixes for a while, a slow one may have been a wait and then a ride)
        let slow = (0..<n).map { step[$0] <= onFootSpeed(pts[$0], pts[$0 + 1]) * seconds(pts[$0], pts[$0 + 1]) && !gap(pts[$0], pts[$0 + 1]) }
        for order in [Array(0..<n), Array((0..<n).reversed())] {
            var inside = false
            for i in order {
                if fast[i] && slow[i] && !inside { fast[i] = false }
                inside = fast[i]
            }
        }
        return fast
    }

    /// The points with times, by file segment, in time order.
    static func segments(_ points: [TrackPoint]) -> [[TrackPoint]] {
        var order: [String] = [], groups: [String: [TrackPoint]] = [:]
        for p in points {
            if groups[p.seg] == nil { order.append(p.seg) }
            groups[p.seg, default: []].append(p)
        }
        return order.map { groups[$0]! }.filter { $0.count >= 2 && $0.allSatisfy { $0.t != nil } }
            .map { Tracks.dropSpikes(Tracks.stableSorted($0) { $0.t! < $1.t! }) }
    }

    /// No fixes for a while, in which you moved.
    static func gap(_ a: TrackPoint, _ b: TrackPoint) -> Bool {
        let s = b.t!.seconds(since: a.t!)
        return gapS <= s && s <= 2 * waitS && Tracks.dist(a, b) - acc(a) - acc(b) >= gapM
    }

    /// Does this file have a fix every few seconds while moving?
    static func isDense(_ pts: [TrackPoint]) -> Bool {
        let steps = zip(pts, pts.dropFirst()).filter { $1.t! > $0.t! && Tracks.dist($0, $1) >= 10 }
            .map { $1.t!.seconds(since: $0.t!) }.sorted()
        return steps.count >= 10 && steps[steps.count / 2] <= denseS
    }

    /// Every stretch that wasn't on foot, from the last point on foot to the first again. Where
    /// a file has a fix every few seconds, one with none at all (gap) may be a ride underground.
    static func findRides(_ points: [TrackPoint]) -> [Ride] {
        var rides: [Ride] = []
        for pts in segments(points) {
            let dense = isDense(pts)
            let fast = tooFast(pts)
            let moving = fast.indices.map { i -> Bool in
                let a = pts[i], b = pts[i + 1]
                if away(a) || away(b) { return false }
                return fast[i] || (dense && gap(a, b)) || !(foot(a) || foot(b))
            }
            var i = 0
            while i < moving.count {
                if !moving[i] { i += 1; continue }
                var last = i, walk = i + 1             // the last leg riding; where a walk may have begun
                for j in stride(from: i + 1, to: moving.count, by: 1) {
                    let a = pts[walk], b = pts[j + 1]
                    if away(b) || (!moving[j] && b.t!.seconds(since: pts[last + 1].t!) > waitS) { break }
                    if moving[j] || !foot(b) {
                        last = j
                        walk = j + 1
                    } else if upper(b) == "STILL" {
                        walk = j + 1
                    } else if Tracks.dist(a, b) >= walkM {
                        break
                    }
                }
                rides.append(Ride(points: Array(pts[i..<(last + 2)]), first: i > 0, last: last + 2 < pts.count, dense: dense))
                i = last + 1
            }
        }
        return rides
    }

    /// The points with the phone's guesses taken back where they can't be right, as a wrong one
    /// would cut a trip in two and leave out the way across the cut:
    ///   * "cycling" too fast for a bike was driving;
    ///   * "walking" too fast for that was whatever came before or after it, or else driving if
    ///     it was fast enough, else unknown. The points where you got on and off count for both;
    ///   * a guess that lasts only a moment, with the same thing before and after it, was that too.
    static func notOnFoot(_ points: [TrackPoint]) -> [TrackPoint] {
        var out: [TrackPoint] = []
        var changed = false
        var done = Set<String>()
        for pts in segments(points) {
            done.insert(pts[0].seg)
            var new = pts
            for fix in [tooFastToCycle, tooFastOnFoot, brief] {
                if let fixed = fix(new) {
                    new = fixed
                    changed = true
                }
            }
            out += new
        }
        return changed ? out + points.filter { !done.contains($0.seg) } : points
    }

    /// A stretch with no walking in it that was mostly too fast for a bike was driving
    /// throughout; otherwise only the parts that were. Nil if there's nothing to change.
    private static func tooFastToCycle(_ pts: [TrackPoint]) -> [TrackPoint]? {
        let step = zip(pts, pts.dropFirst()).map { Tracks.dist($0, $1) }
        let fast = step.indices.map { step[$0] > bikeSpeed * seconds(pts[$0], pts[$0 + 1]) }
        let bike = pts.map { TrackRules.category($0.mode) == "bike" }
        var out = pts
        var changed = false
        var i = 0
        while i < pts.count {
            if foot(pts[i]) || away(pts[i]) { i += 1; continue }
            var j = i                                                    // the stretch is pts[i...j]
            while j + 1 < pts.count && !(foot(pts[j + 1]) || away(pts[j + 1])) { j += 1 }
            defer { i = j + 1 }
            if !bike[i...j].contains(true) { continue }
            let first = max(i - 1, 0), end = min(j + 1, pts.count - 1)   // with the legs into it and out of it
            var quick: [(Int, Int)] = [], far = 0.0
            var k = first
            while k < end {
                var n = k
                while n < end && fast[n] { n += 1 }
                let m = step[k..<n].reduce(0, +)
                if m >= bikeM {
                    quick.append((k, n))                                 // pts[k...n]
                    far += m
                }
                k = n + 1
            }
            if !quick.isEmpty && 2 * far >= step[first..<end].reduce(0, +) { quick = [(i, j)] }
            for (k, n) in quick {
                for q in stride(from: max(i, k), through: min(j, n), by: 1) where bike[q] {
                    out[q].mode = "IN_VEHICLE"
                    changed = true
                }
            }
        }
        return changed ? out : nil
    }

    /// Nil if there's nothing to change.
    private static func tooFastOnFoot(_ pts: [TrackPoint]) -> [TrackPoint]? {
        let fast = tooFast(pts)
        let wrong = fast.indices.map { i -> Bool in
            let a = pts[i], b = pts[i + 1]
            return fast[i] && (foot(a) || foot(b)) && !((a.mode ?? "").isEmpty && (b.mode ?? "").isEmpty) && !(away(a) || away(b))
        }
        if !wrong.contains(true) { return nil }
        var out: [TrackPoint] = []
        var i = 0
        while i < pts.count {
            if i == wrong.count || !wrong[i] {
                out.append(pts[i])
                i += 1
                continue
            }
            var j = i
            while j < wrong.count && wrong[j] { j += 1 }
            let a = pts[i], b = pts[j]                                   // the stretch is pts[i...j]
            let near = (Array(pts[i...j]) + [i > 0 ? pts[i - 1] : a, j + 1 < pts.count ? pts[j + 1] : b])
                .filter { !foot($0) && !away($0) }.map(\.mode)
            let speed = Tracks.length(Array(pts[i...j])) / max(1, seconds(a, b))
            let mode = near.first ?? (speed >= 8 ? "IN_VEHICLE" : "UNKNOWN_TRAVEL")
            if foot(a) { out.append(a) }
            for var p in foot(b) ? pts[i...j] : pts[i..<j] {
                if foot(p) {
                    p.mode = mode
                    p.act = nil
                }
                out.append(p)
            }
            i = j                                                        // pts[j] is on foot again, next round
        }
        return out
    }

    /// Nil if there's nothing to change.
    private static func brief(_ pts: [TrackPoint]) -> [TrackPoint]? {
        let kind = pts.map { upper($0) == "STILL" ? nil : TrackRules.category($0.mode) }
        let known = kind.indices.filter { ["drive", "bike", "walk", "other"].contains(kind[$0] ?? "") }
        var out = pts
        var changed = false
        var k = 0
        while k < known.count {
            let before = known[k]
            var n = k + 1
            while n < known.count && kind[known[n]] != kind[before] { n += 1 }
            k += 1
            if n == k || n == known.count { continue }                   // the same again at once, or never
            let inside = Array(pts[before...known[n]])
            if inside.last!.t!.seconds(since: inside[0].t!) > briefS || inside.contains(where: away)
                || (kind[before] == "walk" && tooFast(inside).contains(true)) { continue }
            for q in (before + 1)..<known[n] where kind[q] != nil {
                out[q].mode = pts[before].mode
                out[q].act = nil
                changed = true
            }
            k = n
        }
        return changed ? out : nil
    }

    /// Map cells to look for stations in, around where a ride starts or ends.
    static func endCells(_ p: TrackPoint) -> Set<Tracks.Cell> { Tracks.corridorCells(p, p, stationM) }

    /// Map cells to look for tracks in where a ride may have been underground: wide, as they
    /// needn't run anywhere near straight from one fix to the next.
    static func gapCells(_ ride: Ride) -> Set<Tracks.Cell> {
        var cells = Set<Tracks.Cell>()
        for (a, b) in zip(ride.points, ride.points.dropFirst()) {
            let d = Tracks.dist(a, b)
            if gapM <= d && d <= 40_000 && (ride.known || (ride.dense && gap(a, b))) {
                cells.formUnion(Tracks.corridorCells(a, b, min(4000, max(1500, 0.5 * d))))
            }
        }
        return cells
    }

    // MARK: - Was it a train?

    static func inTunnel(_ t: Tags) -> Bool {
        (t["tunnel"] ?? "no") != "no" || t["covered"] == "yes" || t["location"] == "underground"
    }

    static func railType(_ t: Tags) -> String { "railway:" + (t["railway"] ?? "") }

    /// Where the map doesn't say which way trains use a track, but there's another right beside
    /// it, on one side only: trains keep right, so that side is their left. Returns the ways,
    /// with a railway:preferred_direction of "forward?" or "backward?" where that says something.
    static func keepRight(_ ways: [NetWay], _ nodes: [Int64: LatLon], _ utm: UTM) -> [NetWay] {
        let types = Set(TrackRules.networkTypes["train"]!)
        var lines: [(p: XY, q: XY)] = [], owner: [Int64] = []
        for w in ways where types.contains(railType(w.tags)) {
            let xy = w.nodes.compactMap { nodes[$0] }.map { utm.forward(lon: $0.lon, lat: $0.lat) }
            for (p, q) in zip(xy, xy.dropFirst()) where p != q {
                lines.append((p, q))
                owner.append(w.id)
            }
        }
        if lines.isEmpty { return ways }
        let tree = STRTree(lines.map { BBox(points: [$0.p, $0.q]) })
        var side: [Int64: (Double, Double)] = [:]      // way -> samples with a track only left, only right
        for (line, wid) in zip(lines, owner) {
            let len = line.p.distance(to: line.q)
            if len < 5 { continue }
            let ux = (line.q.x - line.p.x) / len, uy = (line.q.y - line.p.y) / len
            let mid = XY((line.p.x + line.q.x) / 2, (line.p.y + line.q.y) / 2)
            var left = false, right = false
            for k in tree.query(BBox(points: [mid]).expanded(by: 9)) where owner[k] != wid {
                let o = lines[k]
                let n = o.p.distance(to: o.q)
                let away = LineMath.pointSegment(mid, o.p, o.q).distance
                if abs(((o.q.x - o.p.x) * ux + (o.q.y - o.p.y) * uy) / n) < 0.97 || away < 2 || away > 9 { continue }
                let across = ux * ((o.p.y + o.q.y) / 2 - mid.y) - uy * ((o.p.x + o.q.x) / 2 - mid.x)
                left = left || across > 0
                right = right || across < 0
            }
            if left != right {
                var s = side[wid] ?? (0, 0)
                if left { s.0 += len } else { s.1 += len }
                side[wid] = s
            }
        }
        return ways.map { way in
            let (a, b) = side[way.id] ?? (0, 0)
            guard ["both", nil].contains(way.tags["railway:preferred_direction"]), way.tags["oneway"] == nil,
                  max(a, b) > 2 * min(a, b) else { return way }
            var w = way
            w.tags["railway:preferred_direction"] = a > b ? "forward?" : "backward?"
            return w
        }
    }

    /// The tracks and stations around a ride.
    final class Rails {
        let net: RoadNetwork
        let utm: UTM
        let stations: [(at: LatLon, name: String)]

        init(_ ways: [NetWay], _ nodes: [Int64: LatLon], _ utm: UTM) {
            net = RoadNetwork(Trains.keepRight(ways, nodes, utm), nodes, category: "train", utm: utm)
            self.utm = utm
            stations = ways.compactMap { w in
                guard Trains.stations.contains(w.tags["railway"] ?? ""), w.nodes.count == 1, let p = nodes[w.nodes[0]] else { return nil }
                return (p, w.tags["name"] ?? "")
            }
        }

        func xy(_ p: TrackPoint) -> XY { utm.forward(lon: p.lon, lat: p.lat) }

        /// The stations this close to a point: the nearest one of each name, nearest first.
        func near(_ p: TrackPoint, within: Double = Trains.stationM) -> [(lat: Double, lon: Double, name: String)] {
            var found: [String: (Double, LatLon)] = [:]
            for s in stations {
                let d = Tracks.haversine(p.lat, p.lon, s.at.lat, s.at.lon)
                if d <= within && d < (found[s.name]?.0 ?? .infinity) { found[s.name] = (d, s.at) }
            }
            return found.sorted { $0.value.0 != $1.value.0 ? $0.value.0 < $1.value.0 : $0.key < $1.key }
                .map { ($0.value.1.lat, $0.value.1.lon, $0.key) }
        }
    }

    /// A matched way as plain coordinates, to measure along.
    struct Way {
        let lines: [(xy: [XY], tags: Tags, length: Double)]
        init(_ res: MatchResult) { lines = res.lines.map { ($0.line.coords, $0.tags, $0.line.length) } }
        var length: Double { lines.reduce(0) { $0 + $1.length } }

        /// How far a point is from it, which piece is nearest and how far along that is.
        func nearest(_ q: XY) -> Spot {
            var best = Spot(off: .infinity, line: 0, along: 0)
            for (k, l) in lines.enumerated() {
                let d = Way.distance(l.xy, q)
                if d < best.off { best = Spot(off: d, line: k, along: 0) }
            }
            best.along = LineMath.project(lines[best.line].xy, q)
            return best
        }

        static func distance(_ line: [XY], _ q: XY) -> Double {
            zip(line, line.dropFirst()).reduce(.infinity) { min($0, LineMath.pointSegment(q, $1.0, $1.1).distance) }
        }
    }

    struct Spot { var off: Double, line: Int, along: Double }

    static func match(_ net: RoadNetwork, _ category: String, _ points: [TrackPoint]) throws -> MatchResult {
        try Tracks.matchTrip(net, Trip(category, Tracks.downsample(points, category)))
    }

    /// Is this one run of track from the first point to the last?
    static func connected(_ res: MatchResult, _ rails: Rails, _ points: [TrackPoint]) -> Bool {
        guard let a = res.lines.first?.line.coords.first, let b = res.lines.last?.line.coords.last,
              res.breaks == 0, res.skipped <= max(1, points.count / 5) else { return false }
        return rails.xy(points[0]).distance(to: a) <= stationM && rails.xy(points[points.count - 1]).distance(to: b) <= stationM
    }

    /// The TrainRide if a ride was on a train, else nil. `roads` matches it to the roads, to
    /// compare with (called only if the tracks fit).
    static func asTrain(_ ride: Ride, _ rails: Rails, _ roads: (Ride) throws -> MatchResult, clear: Double = Trains.clear) throws -> TrainRide? {
        let pts = ride.points, n = pts.count
        if rails.net.segments.isEmpty || n < 2 { return nil }
        // where it could have started and ended
        let starts = rails.near(pts[0]), ends = rails.near(pts[n - 1])
        if (ride.first && starts.isEmpty) || (ride.last && ends.isEmpty) { return nil }
        var loose = pts
        for k in [0, n - 1] { loose[k].acc = max(50, acc(pts[k])) }
        var res = try match(rails.net, "train", loose)
        if !connected(res, rails, loose) { return nil }

        // from the station you got on at to the one you got off at
        func moved(_ k: Int, _ options: [(lat: Double, lon: Double, name: String)]) throws -> String? {
            for s in options.prefix(4) {
                var trial = loose
                trial[k].lat = s.lat
                trial[k].lon = s.lon
                trial[k].acc = 30
                let r = try match(rails.net, "train", trial)
                if connected(r, rails, trial) {
                    loose = trial
                    res = r
                    return s.name
                }
            }
            return nil
        }
        guard let start = try starts.isEmpty ? "" : moved(0, starts), let end = try ends.isEmpty ? "" : moved(n - 1, ends) else { return nil }
        let way = Way(res)
        if way.length < minRideM { return nil }

        let inner = Array(pts[1..<(n - 1)])
        let rail = inner.map { way.nearest(rails.xy($0)) }
        let near = zip(inner, rail).filter { $1.off <= max(fitM, 2 * acc($0)) }.count
        if Double(near) < fitShare * Double(inner.count) { return nil }
        if !ride.known, try evidence(ride, res, way, rail, rails, roads) < clear { return nil }
        return TrainRide(points: pts, trip: Trip("train", loose), result: res, name: lineName(way), start: start, end: end)
    }

    /// The TrainRides in a ride: the whole of it, or parts of it between waits at a station (a
    /// lift to the station, or a bus from it, with only a few steps between). What looks like a
    /// wait may be a car without GPS for a minute, so a part has to be twice as clear.
    static func findTrains(_ ride: Ride, _ rails: Rails, _ roads: (Ride) throws -> MatchResult) throws -> [TrainRide] {
        if let whole = try asTrain(ride, rails, roads) { return [whole] }
        if ride.known { return [] }
        let pts = ride.points, n = pts.count
        var waits: [(s: Double, k: Int)] = []              // (seconds within waitM of here, index)
        var k = 1
        while k < n - 1 {
            var j = k + 1
            while j < n - 1 && Tracks.dist(pts[k], pts[j]) < waitM { j += 1 }
            let s = pts[j].t!.seconds(since: pts[k].t!)
            if s >= gapS && !rails.near(pts[k]).isEmpty { waits.append((s, k)) }
            k = j
        }
        let cuts = [0] + waits.sorted { $0.s != $1.s ? $0.s > $1.s : $0.k < $1.k }.prefix(4).map(\.k).sorted() + [n - 1]
        var spans: [(x: Int, y: Int, s: Double)] = []
        for (a, x) in cuts.enumerated() {
            for y in cuts[(a + 1)...] where !(x == 0 && y == n - 1) { spans.append((x, y, pts[y].t!.seconds(since: pts[x].t!))) }
        }
        spans.sort { $0.s != $1.s ? $0.s > $1.s : $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
        var found: [(x: Int, y: Int, train: TrainRide)] = []
        for (x, y, _) in spans where !found.contains(where: { x < $0.y && $0.x < y }) {
            let part = Ride(points: Array(pts[x...y]), first: x > 0 || ride.first, last: y < n - 1 || ride.last, dense: ride.dense)
            if let t = try asTrain(part, rails, roads, clear: 2 * clear) { found.append((x, y, t)) }
        }
        return found.sorted { $0.x < $1.x }.map(\.train)
    }

    /// How much better the track explains the points than the road does (log-odds).
    static func evidence(_ ride: Ride, _ res: MatchResult, _ way: Way, _ rail: [Spot], _ rails: Rails,
                         _ roads: (Ride) throws -> MatchResult) throws -> Double {
        let inner = Array(ride.points.dropFirst().dropLast())
        var score = 0.0
        var road: Way?
        if !inner.isEmpty {
            let r = Way(try roads(ride))
            if !r.lines.isEmpty { road = r }
        }
        for (p, s) in zip(inner, rail) {
            let sigma = min(50, max(8, acc(p)))
            if inTunnel(way.lines[s.line].tags) {
                // Underground there's no fix but at a station.
                if sigma <= 25 && rails.near(p, within: platformM).isEmpty { score -= 3 }
                continue
            }
            let off = min(road?.nearest(rails.xy(p)).off ?? .infinity, 1e4)
            score += max(-4, min(4, 0.5 * pow(off / sigma, 2) - 0.5 * pow(s.off / sigma, 2)))
        }
        if ride.dense {
            let at = chainage(way, rail)
            score += stops(ride, way, rails, at)
            for i in 0..<(at.count - 1) where at[i + 1] > at[i] && gap(ride.points[i], ride.points[i + 1]) {
                score += 0.5 + 3 * tunnelShare(way, at[i], at[i + 1])
            }
        }
        return score
    }

    /// Subways, light rail and trams stop at every station on the way; cars beside them don't.
    static func stops(_ ride: Ride, _ way: Way, _ rails: Rails, _ at: [Double]) -> Double {
        var longest = way.lines[0]
        for l in way.lines where l.length > longest.length { longest = l }
        let each = longest.tags["railway"] != "rail"
        var score = 0.0
        for c in stationsOn(way, rails) {
            guard let i = at.lastIndex(where: { $0 <= c - stopM }), let j = at.firstIndex(where: { $0 >= c + stopM }),
                  at[j] - at[i] <= 6 * stopM else { continue }
            // the time it took, less what the way beyond stopM either side would take at its pace
            let far = at[j] - at[i]
            let s = ride.points[j].t!.seconds(since: ride.points[i].t!) * (far <= 3 * stopM ? 1 : 2 * stopM / far)
            if s >= stopS { score += 1.5 } else if each && s <= passS { score -= 1.5 }
        }
        return score
    }

    /// Where along the matched track the stations on the way are, one for each name.
    static func stationsOn(_ way: Way, _ rails: Rails) -> [Double] {
        var found: [String: (Double, Double)] = [:]
        let length = way.length
        for s in rails.stations {
            let q = rails.utm.forward(lon: s.at.lon, lat: s.at.lat)
            var total = 0.0
            for l in way.lines {
                let d = Way.distance(l.xy, q)
                if d <= fitM && d < (found[s.name]?.0 ?? .infinity) { found[s.name] = (d, total + LineMath.project(l.xy, q)) }
                total += l.length
            }
        }
        return found.sorted { $0.key < $1.key }.map(\.value.1).filter { stationM / 2 <= $0 && $0 <= length - stationM / 2 }
    }

    /// Distances along the matched track: its start, each inner point's, its end.
    static func chainage(_ way: Way, _ spots: [Spot]) -> [Double] {
        var begins: [Double] = [], total = 0.0
        for l in way.lines {
            begins.append(total)
            total += l.length
        }
        return [0] + spots.map { begins[$0.line] + $0.along } + [total]
    }

    static func tunnelShare(_ way: Way, _ x: Double, _ y: Double) -> Double {
        var under = 0.0, total = 0.0
        for l in way.lines {
            let part = min(y, total + l.length) - max(x, total)
            if part > 0 && inTunnel(l.tags) { under += part }
            total += l.length
        }
        return under / (y - x)
    }

    /// The name most of the track goes by.
    static func lineName(_ way: Way) -> String {
        var names: [String: Double] = [:]
        for l in way.lines {
            let name = [l.tags["name"], l.tags["ref"]].compactMap { $0 }.first { !$0.isEmpty } ?? ""
            names[name, default: 0] += l.length
        }
        return names.max { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }?.key ?? ""
    }

    /// The points with those on the trains marked as such. The points at a ride's ends count
    /// for both, so the walks before and after keep theirs.
    static func label(_ points: [TrackPoint], _ trains: [TrainRide]) -> [TrackPoint] {
        var points = points
        for train in trains {
            let seg = train.points[0].seg, a = train.points[0].t!, b = train.points[train.points.count - 1].t!
            let same = Tracks.stableSorted(points.filter { $0.seg == seg }) { $0.t! < $1.t! }
            var on = same.filter { a <= $0.t! && $0.t! <= b }
            for i in on.indices {
                on[i].mode = "IN_TRAIN"
                on[i].act = nil
            }
            points = points.filter { $0.seg != seg } + same.filter { $0.t! <= a } + on + same.filter { $0.t! >= b }
        }
        return points
    }
}
