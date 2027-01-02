import Foundation

// road_flights.py: flights, from FlightAware's AeroAPI, by number (--flight) or found in GPS
// history (--flights). See that file for how it works.

/// A lookup that didn't work, in words for the log.
struct FlightError: Error, CustomStringConvertible {
    let description: String
    /// Asking again later may work.
    let again: Bool
    init(_ d: String, again: Bool = false) { (description, self.again) = (d, again) }
}

/// A flight that could be the one, for the app to offer.
public struct FlightChoice: Equatable, Hashable, Sendable {
    public let ident: String
    /// The day it left, YYYY-MM-DD.
    public let day: String
    public let origin: String
    public let dest: String
    /// "11:00 to 11:50"
    public let times: String
    /// The flight you took that this could be: one choice of each group is right.
    public internal(set) var group = ""

    /// The command line that saves it.
    public var argv: [String] { ["--flight", ident, "--date", day, "--from", origin, "--to", dest] }

    /// The choices still to make once this one is made: those for the other flights you took.
    public func others(in all: [FlightChoice]) -> [FlightChoice] { all.filter { $0.group != group } }
}

/// A flight in GPS history: the last and first points on the ground, and those in the air.
///
/// A flight that the points only have a part of (they begin or end in the air) has no origins or
/// no dests, and its start or end is in the air then.
struct Hop {
    let start: TrackPoint, end: TrackPoint
    let air: [TrackPoint]
    let origins: [Airport], dests: [Airport]
    /// When a position too rough to be a point last had you at the airport, after `start`.
    var still: Date?
}

/// Flights in GPS history that weren't saved, and why, for the app's notes.
public struct FlightTrouble: Equatable, Sendable {
    /// "DCA to ORD"
    public let flight: String
    public let reason: String
    /// It only takes picking one of the run's `flightChoices`.
    public let choose: Bool
    public let kind: Kind
    /// Airport codes; no `from` when the points begin in the air.
    public let from: String?, to: String
    /// The last point before it and the first one after.
    public let left: Date, landed: Date
    /// Its choices' FlightChoice.group.
    public let group: String

    public enum Kind: String, Codable, Sendable {
        /// The points begin in the air.
        case cut
        case noKey
        case choose
        case connection
        /// Couldn't be looked up; `again`: it may work later. `tooOld`: FlightAware's 10 days are over.
        case failed, again, tooOld
    }

    init(_ hop: Hop, _ reason: String, _ kind: Kind) {
        from = hop.origins.first?.iata
        to = hop.dests[0].iata
        flight = from.map { "\($0) to \(hop.dests[0].iata)" } ?? "To \(hop.dests[0].iata)"
        (self.reason, self.kind) = (reason, kind)
        choose = kind == .choose
        (left, landed) = (hop.start.t!.date, hop.end.t!.date)
        group = FlightTrouble.group(hop)
    }

    static func group(_ hop: Hop) -> String {
        "\(hop.origins.first?.iata ?? "") to \(hop.dests[0].iata) \(hop.start.t!.localTime.format("yyyy-MM-dd HH:mm"))"
    }

    /// "Flight not saved. DCA to ORD: ...", with every flight, and those with the same reason together.
    public static func words(_ all: [FlightTrouble]) -> String {
        if all.isEmpty { return "" }
        var reasons: [String] = []
        for t in all where !reasons.contains(t.reason) { reasons.append(t.reason) }
        return (all.count == 1 ? "Flight not saved." : "\(all.count) flights not saved.") + reasons.map { r in
            " " + all.filter { $0.reason == r }.map(\.flight).joined(separator: " and ") + ": \(r)."
        }.joined()
    }
}

/// What a hop was (road_flights.py's Found): the flight and its positions (nil if it's saved already)
/// when it's certain, else the flights it could have been. `connection` says why it may have been two
/// flights or more, with no point on the ground between them.
struct Found {
    var flight: Flight?
    var positions: [FlightPosition]?
    var choices: [FlightChoice] = []
    var connection = ""
}

/// One flight of an AeroAPI answer.
struct Flight {
    let raw: [String: Any]
    subscript(_ k: String) -> String? { (raw[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    var id: String { self["fa_flight_id"] ?? "" }
    var ident: String { self["ident_icao"] ?? self["ident"] ?? "flight" }
    var cancelled: Bool { raw["cancelled"] as? Bool ?? false }
    func time(_ k: String) -> Date? { Flights.time(self[k]) }
    var off: Date? { time("actual_off") }
    var on: Date? { time("actual_on") }
    var landed: Bool { off != nil && on != nil && !cancelled }

    struct Place {
        let raw: [String: Any]
        func s(_ k: String) -> String? { (raw[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        var codes: Set<String> { Set(["code", "code_icao", "code_iata", "code_lid"].compactMap { s($0)?.uppercased() }) }
        var label: String { s("code_iata") ?? s("code_lid") ?? s("code") ?? "unknown" }
        var zone: TimeZone { s("timezone").flatMap { TimeZone(identifier: $0) } ?? .current }
        func clock(_ t: Date) -> String { Stamp(t, offset: zone.secondsFromGMT(for: t)).clock }
    }
    var origin: Place { Place(raw: raw["origin"] as? [String: Any] ?? [:]) }
    var dest: Place { Place(raw: raw["destination"] as? [String: Any] ?? [:]) }

    static let leaving = ["actual_out", "actual_off", "scheduled_out", "scheduled_off"]
    /// The date it left, where it left from.
    var day: DayDate? { Flight.leaving.lazy.compactMap { time($0) }.first.map { DayDate($0, in: origin.zone) } }
    /// Every date it could be said to have left on (it may have been late past midnight).
    var days: Set<DayDate> { Set(Flight.leaving.compactMap { time($0) }.map { DayDate($0, in: origin.zone) }) }
    /// "IAH-DCA UAL2311 20250604"
    var name: String {
        "\(origin.label)-\(dest.label) \(ident) \(day.map { String(format: "%04d%02d%02d", $0.year, $0.month, $0.day) } ?? "")"
    }
    var times: String {
        guard let off, let on else { return "" }
        return "\(origin.clock(off)) to \(dest.clock(on))"
    }
    var choice: FlightChoice {
        FlightChoice(ident: ident, day: day?.description ?? "", origin: origin.label, dest: dest.label, times: times)
    }
}

struct FlightPosition {
    let lat: Double, lon: Double
    /// Hundreds of feet.
    let altitude: Double
    let time: Date?
    let taxiing: Bool
}

private extension Stamp {
    /// HH:mm in this stamp's own offset.
    var clock: String { format("HH:mm") }
}

enum Flights {
    static let api = "https://aeroapi.flightaware.com/aeroapi"
    static let maxAge: TimeInterval = 10 * 86400
    static let airSpeed = 75.0, keepSpeed = 30.0
    static let hopMinM = 80_000.0, gapMinS = 20.0 * 60, lullS = 10.0 * 60
    /// Part of a flight, where the points begin or end in the air, is at least this long.
    static let partMinM = 20_000.0
    /// No points at the airport for this long before or after a flight.
    static let waitMinS = 5.0 * 60, waitMaxS = 6.0 * 3600
    static let airportM = 8_000.0, airportFarM = 40_000.0
    static let timeSlop: TimeInterval = 5 * 60
    /// Longer than a nonstop by this much may have been a connection.
    static let connectS = 60.0 * 60
    /// A slow nonstop: this fast (m/s), plus this long to climb and land.
    static let nonstopMS = 180.0, nonstopExtraS = 30.0 * 60
    /// This soon after take-off or before landing, flights to elsewhere look alike.
    static let soonS = 20.0 * 60
    static let fitM = 15_000.0
    /// ...and another flight's more than twice as far off, plus this.
    static let clearM = 500.0
    /// This close all along, it's the same plane: others keep a minute (miles) apart.
    static let sameM = 1000.0
    /// Faster than this (m/s) at the airport is the plane taxiing; walking this far (m) says you're
    /// off the plane, or not on it yet.
    static let walkSpeed = 2.5, walkM = 150.0
    static let tooOld = "too long ago: FlightAware's Personal plan goes back 10 days. For an older flight, "
        + "save its KML from flightaware.com (View track log > Google Earth)"

    static let airlines: [String: String] = [
        "UA": "UAL", "AA": "AAL", "DL": "DAL", "WN": "SWA", "NK": "NKS", "AS": "ASA", "B6": "JBU", "F9": "FFT",
        "G4": "AAY", "HA": "HAL", "SY": "SCX", "MX": "MXY", "XP": "VXP", "OO": "SKW", "YX": "RPA", "MQ": "ENY",
        "OH": "JIA", "9E": "EDV", "YV": "ASH", "ZW": "AWI", "G7": "GJS", "QX": "QXE", "PT": "PDT", "C5": "UCA",
        "AC": "ACA", "WS": "WJA", "TS": "TSC", "PD": "POE", "Y4": "VOI", "AM": "AMX", "VB": "VIV", "CM": "CMP",
        "AV": "AVA", "LA": "LAN", "BA": "BAW", "VS": "VIR", "AF": "AFR", "KL": "KLM", "LH": "DLH", "LX": "SWR",
        "OS": "AUA", "SN": "BEL", "IB": "IBE", "TP": "TAP", "EI": "EIN", "FI": "ICE", "SK": "SAS", "AY": "FIN",
        "AZ": "ITY", "TK": "THY", "U2": "EZY", "FR": "RYR", "W6": "WZZ", "EK": "UAE", "QR": "QTR", "EY": "ETD",
        "SV": "SVA", "ET": "ETH", "SQ": "SIA", "CX": "CPA", "NH": "ANA", "JL": "JAL", "KE": "KAL", "OZ": "AAR",
        "BR": "EVA", "CI": "CAL", "CA": "CCA", "MU": "CES", "CZ": "CSN", "QF": "QFA", "NZ": "ANZ", "AI": "AIC",
    ]

    /// normal_ident: "UA 2311", "ua2311" -> "UAL2311"; anything else in capitals, without spaces.
    static func normalIdent(_ text: String) -> String {
        let s = Re.sub(Re.compile("[\\s-]+"), "", text).uppercased()
        if let g = Re.groups(Re.compile("^([A-Z]{3}|[A-Z][A-Z0-9]|[0-9][A-Z])0*([1-9][0-9]{0,3}[A-Z]?)$"), s),
           let line = g[1], let number = g[2] {
            return (airlines[line] ?? line) + number
        }
        return s
    }

    /// AeroAPI's times: 2026-10-30T15:00:00Z
    static func time(_ s: String?) -> Date? { s.flatMap { Tracks.parseTime($0)?.date } }

    static func iso(_ t: Date) -> String { Stamp(t, offset: 0).format("yyyy-MM-dd'T'HH:mm:ss'Z'") }

    static func quote(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-~")) ?? s
    }

    // MARK: KML, laid out like AIR.kmz

    private static func xml(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func deg(_ v: Double) -> String {
        var s = String(format: "%.5f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" || s.isEmpty ? "0" : s
    }

    private static func style(_ id: String) -> [String] {
        ["\t<Style id=\"\(id)\">", "\t\t<IconStyle>", "\t\t\t<color>00ffffff</color>", "\t\t\t<Icon>",
         "\t\t\t</Icon>", "\t\t</IconStyle>", "\t\t<LabelStyle>", "\t\t\t<color>00ffffff</color>",
         "\t\t</LabelStyle>", "\t\t<LineStyle>", "\t\t\t<color>99ffffff</color>", "\t\t</LineStyle>", "\t</Style>"]
    }

    /// flight_kml: one flight as a gx:Track of longitude, latitude, altitude (m), with no times.
    static func kml(_ name: String, _ positions: [FlightPosition]) -> String {
        var x = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
                 "<kml xmlns=\"http://www.opengis.net/kml/2.2\" xmlns:gx=\"http://www.google.com/kml/ext/2.2\" "
                 + "xmlns:kml=\"http://www.opengis.net/kml/2.2\" xmlns:atom=\"http://www.w3.org/2005/Atom\">",
                 "<Document>", "\t<name>\(xml(name)).kml</name>"]
        x += style("default0")
        x += ["\t<StyleMap id=\"default00\">", "\t\t<Pair>", "\t\t\t<key>normal</key>", "\t\t\t<styleUrl>#default0</styleUrl>",
              "\t\t</Pair>", "\t\t<Pair>", "\t\t\t<key>highlight</key>", "\t\t\t<styleUrl>#hl</styleUrl>", "\t\t</Pair>",
              "\t</StyleMap>"]
        x += style("hl")
        x += ["\t<Folder>", "\t\t<name>air</name>", "\t\t<open>1</open>", "\t\t<snippet></snippet>",
              "\t\t<description>get from flightaware</description>", "\t\t<Placemark>", "\t\t\t<name>\(xml(name))</name>",
              "\t\t\t<styleUrl>#default00</styleUrl>", "\t\t\t<gx:Track>", "\t\t\t\t<tessellate>1</tessellate>",
              "\t\t\t\t<altitudeMode>absolute</altitudeMode>"]
        for p in positions {
            let alt = Int((p.altitude * 30.48 + 0.5).rounded(.down))      // hundreds of feet -> m
            x.append("\t\t\t\t<gx:coord>\(deg(p.lon)) \(deg(p.lat)) \(alt)</gx:coord>")
        }
        x += ["\t\t\t</gx:Track>", "\t\t</Placemark>", "\t</Folder>", "</Document>", "</kml>"]
        return x.joined(separator: "\n") + "\n"
    }

    // MARK: finding flights in GPS history

    /// near_airports: the airports you were at: every one within airportM, else (`far`) the
    /// nearest two within airportFarM. Nearest first.
    static func nearAirports(_ lat: Double, _ lon: Double, far: Bool = false) -> [Airport] {
        var near: [(Double, Airport)] = []
        for a in Airport.all where abs(a.lat - lat) <= 0.5 {
            let d = Tracks.haversine(lat, lon, a.lat, a.lon)
            if d <= airportFarM { near.append((d, a)) }
        }
        near.sort { ($0.0, $0.1.iata) < ($1.0, $1.1.iata) }
        let at = near.filter { $0.0 <= airportM }
        return (at.isEmpty ? (far ? Array(near.prefix(2)) : []) : at).map(\.1)
    }

    /// find_hops: the flights in these points, each from the last point on the ground at one
    /// airport to the first at another. `eve` is the points from before these: a flight that took
    /// off then counts if it landed among `points`. Points that begin or end in the air (a
    /// recording cut at midnight) give the part of the flight they have.
    static func findHops(_ points: [TrackPoint], eve: [TrackPoint] = []) -> [Hop] {
        let pts = Tracks.stableSorted((eve + points).filter { $0.t != nil }) { $0.t! < $1.t! }
        guard pts.count >= 2, let since = points.compactMap(\.t).min() else { return [] }
        let legs: [(m: Double, s: Double, v: Double)] = zip(pts, pts.dropFirst()).map { a, b in
            let m = Tracks.haversine(a.lat, a.lon, b.lat, b.lon), s = b.t!.seconds(since: a.t!)
            return (m, s, s > 0 ? m / s : 0)
        }
        func air(_ i: Int) -> Bool { legs[i].v >= airSpeed || (legs[i].m >= hopMinM && legs[i].s >= gapMinS) }
        // Slow fixes between fast ones are the phone repeating itself in the air if the next
        // fast leg makes up for them.
        func stillGoing(_ from: Int, _ to: Int) -> Bool {
            let m = legs[from..<to].reduce(0) { $0 + $1.m } + legs[to].m
            let s = legs[from..<to].reduce(0) { $0 + $1.s } + legs[to].s
            return m >= airSpeed * s * 0.5
        }
        // _changing_planes: a few minutes of moving about at an airport between two fast legs is
        // a layover, not the phone repeating itself in the air.
        func changingPlanes(_ from: Int, _ to: Int) -> Bool {
            let about = (from..<to).filter { legs[$0].m > 0 && legs[$0].v < keepSpeed }
            return about.count >= 2 && about.allSatisfy { !nearAirports(pts[$0].lat, pts[$0].lon).isEmpty }
        }
        // One end of this leg is in the air for sure.
        func climbing(_ i: Int) -> Bool { legs[i].v >= airSpeed && legs[i].s < gapMinS }
        var hops: [Hop] = [], i = 0, done = 0
        while i < legs.count {
            guard air(i) else { i += 1; continue }
            var first = i, last = i
            while first > 0 && legs[first - 1].v >= keepSpeed && first - 1 >= done { first -= 1 }
            while true {
                var j = last + 1, lull = 0.0
                while j < legs.count && !air(j) && lull + legs[j].s <= lullS { lull += legs[j].s; j += 1 }
                guard j < legs.count, air(j), lull == 0 || (stillGoing(last + 1, j) && !changingPlanes(last + 1, j)) else { break }
                last = j
            }
            let end = last
            while last + 1 < legs.count && legs[last + 1].v >= keepSpeed { last += 1 }
            let fast = last > first
            (first, last) = (ground(pts, first, -1, done, sure: fast && climbing(i)),
                             ground(pts, last + 1, 1, pts.count - 1, sure: fast && climbing(end)) - 1)
            i = last + 1
            done = i
            let a = pts[first], b = pts[last + 1]
            // Still in the air where the points begin or end? Only near the very start or end of
            // them (`left` seconds from it), as you'd otherwise be on the ground there.
            func aloft(_ p: TrackPoint, _ leg: Int, _ left: Double, _ edge: Bool) -> Bool {
                if edge && legs[leg].v >= airSpeed && legs[leg].s < gapMinS { return true }
                return left <= lullS && nearAirports(p.lat, p.lon).isEmpty
            }
            let flown = last > first
            let up = flown && aloft(a, first, a.t!.seconds(since: pts[0].t!), first == 0)
            let down = flown && aloft(b, last, pts[pts.count - 1].t!.seconds(since: b.t!), last + 1 == legs.count)
            let far = up == down ? hopMinM : partMinM
            if Tracks.haversine(a.lat, a.lon, b.lat, b.lon) < far || b.t! < since { continue }
            // With the phone off all the way, only being right at both airports says it was a flight.
            let origins = up ? [] : nearAirports(a.lat, a.lon, far: flown), dests = down ? [] : nearAirports(b.lat, b.lon, far: flown)
            guard up || !origins.isEmpty, down || !dests.isEmpty else { continue }
            if let o = origins.first, let d = dests.first, o == d { continue }
            hops.append(Hop(start: a, end: b, air: Array(pts[(first + 1)..<(last + 1)]), origins: origins, dests: dests))
        }
        return hops
    }

    /// seen_at_rest: the rough positions (from wifi, mostly) that a Waytrace recording got while its
    /// GPS rested or had no signal: from the log beside a recording's CSV, or kept in the
    /// Records.json the app makes of it. They're too rough for the roads, but say where you still were.
    static func seenAtRest(_ path: String, read: (String) -> Data?) -> [(t: Date, lat: Double, lon: Double)] {
        func json(_ d: Data?) -> [String: Any] { d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:] }
        var spots: [[String: Any]] = []
        switch (path as NSString).pathExtension.lowercased() {
        case "csv":
            let log = json(read((path as NSString).deletingPathExtension + ".log.json"))
            for k in ["rests", "lost"] {
                for r in log[k] as? [[String: Any]] ?? [] { spots += r["seen"] as? [[String: Any]] ?? [] }
            }
        case "json":
            guard let d = read(path), d.range(of: Data("\"waytraceSeen\"".utf8)) != nil else { return [] }
            spots = json(d)["waytraceSeen"] as? [[String: Any]] ?? []
        default:
            return []
        }
        return spots.compactMap { s in
            func number(_ k: String) -> Double? { (s[k] as? NSNumber)?.doubleValue }
            guard let t = number("time"), let la = number("latitude"), let lo = number("longitude") else { return nil }
            return (Date(timeIntervalSince1970: t), la, lo)
        }
    }

    /// still_there: the hops, with the last time you were seen at the airport before each.
    static func stillThere(_ hops: [Hop], _ seen: [(t: Date, lat: Double, lon: Double)]) -> [Hop] {
        hops.map { h in
            guard !h.origins.isEmpty, !h.dests.isEmpty else { return h }
            let from = h.start.t!.date, until = (h.air.first ?? h.end).t!.date
            var out = h
            out.still = seen.filter {
                from < $0.t && $0.t < until && Tracks.haversine($0.lat, $0.lon, h.start.lat, h.start.lon) <= airportM
            }.map(\.t).max()
            return out
        }
    }

    /// _ground: the first point in the air can come long after the last one on the ground (the
    /// phone rested at the gate), which makes the way between them look too slow for a flight; the
    /// same after landing. If pts[i] is in the air, gives the next point that way (`step`) at an
    /// airport, or near one if pts[i] is near none, past any slow fixes in the air. Else i itself.
    /// If it isn't `sure` that pts[i] is in the air, only the point beside it will do, at an
    /// airport and after a wait.
    private static func ground(_ pts: [TrackPoint], _ i: Int, _ step: Int, _ end: Int, sure: Bool) -> Int {
        guard nearAirports(pts[i].lat, pts[i].lon).isEmpty else { return i }
        if !sure {
            guard i != end else { return i }
            let k = i + step, s = abs(pts[k].t!.seconds(since: pts[i].t!))
            return s >= waitMinS && s <= waitMaxS && !nearAirports(pts[k].lat, pts[k].lon).isEmpty ? k : i
        }
        let far = nearAirports(pts[i].lat, pts[i].lon, far: true).isEmpty
        var k = i
        while k != end {
            k += step
            if abs(pts[k].t!.seconds(since: pts[k - step].t!)) > waitMaxS { return i }
            if !nearAirports(pts[k].lat, pts[k].lon, far: far).isEmpty { return k }
            if abs(pts[k].t!.seconds(since: pts[i].t!)) > lullS { return i }
        }
        return i
    }

    /// without_air: the points, less those on the plane, in the air and taxiing (they could
    /// otherwise match the roads below, or the airport's own).
    static func withoutAir(_ points: [TrackPoint], _ hops: [Hop], log: (String) -> Void = { _ in }) -> [TrackPoint] {
        guard hops.contains(where: { !$0.air.isEmpty }) else { return points }
        let timed = points.filter { $0.t != nil }.enumerated()
            .sorted { ($0.element.t!, $0.offset) < ($1.element.t!, $1.offset) }.map(\.element)
        // Points that begin or end in the air: all of them up to there, or from there on (nil).
        let spans = hops.map { h -> (Stamp?, Stamp?) in
            if h.air.isEmpty { return (h.start.t!, h.end.t!) }
            return (h.origins.isEmpty ? nil : taxi([h.start] + timed.reversed().filter { $0.t! < h.start.t! }).t!,
                    h.dests.isEmpty ? nil : taxi([h.end] + timed.filter { $0.t! > h.end.t! }).t!)
        }
        let kept = points.filter { p in
            guard let t = p.t else { return true }
            return !spans.contains { a, b in (a.map { $0 < t } ?? true) && (b.map { t < $0 } ?? true) }
        }
        log("  Left out of the roads: \(points.count - kept.count) point(s) from the flight, in the air and taxiing.")
        return kept
    }

    /// The last of these points that was still on the plane. They lead away from the runway:
    /// run[0] is the last point before the take-off (then back in time) or the first after the
    /// landing. The plane is anything fast, or that the phone took for driving or cycling, up to
    /// the first walkM on foot. Going far from the airport first means we can't tell: run[0].
    static func taxi(_ run: [TrackPoint]) -> TrackPoint {
        var last = 0, since = 0
        func vehicle(_ p: TrackPoint) -> Bool { ["drive", "bike"].contains(TrackRules.category(p.mode)) }
        for i in run.indices.dropFirst() {
            let a = run[i - 1], b = run[i]
            if Tracks.haversine(run[0].lat, run[0].lon, b.lat, b.lon) > airportM { return run[0] }
            let m = Tracks.haversine(a.lat, a.lon, b.lat, b.lon), s = abs(b.t!.date.timeIntervalSince(a.t!.date))
            if m > walkSpeed * s || vehicle(b) {
                last = i
                since = i
            } else if vehicle(a) {
                since = i
            } else if Tracks.haversine(run[since].lat, run[since].lon, b.lat, b.lon) >= walkM {
                break
            }
        }
        return run[last]
    }

    /// How far the points recorded in the air are from this flight's track, in metres (the median),
    /// and whether they all fit it: every stretch of them, not only most. The distance is nil if
    /// there's nothing to go on.
    static func distanceOff(_ hop: Hop, _ flight: Flight, _ track: [FlightPosition]) -> (off: Double?, whole: Bool) {
        let line = track.filter { $0.time != nil }
        func off(_ points: [TrackPoint], _ most: Int) -> Double? {
            var away: [Double] = []
            for k in stride(from: 0, to: points.count, by: max(1, points.count / most)) {
                let p = points[k], t = p.t!.date
                if !wasUp(flight, t) {                   // flying, and this flight wasn't
                    away.append(.infinity)
                    continue
                }
                for (a, b) in zip(line, line.dropFirst()) where a.time! <= t && t <= b.time! && b.time!.timeIntervalSince(a.time!) <= 300 {
                    let span = b.time!.timeIntervalSince(a.time!)
                    let f = span > 0 ? t.timeIntervalSince(a.time!) / span : 0
                    away.append(Tracks.haversine(p.lat, p.lon, a.lat + (b.lat - a.lat) * f, a.lon + (b.lon - a.lon) * f))
                    break
                }
            }
            return away.isEmpty ? nil : away.sorted()[away.count / 2]
        }
        var stretches: [[TrackPoint]] = hop.air.isEmpty ? [] : [[hop.air[0]]]
        for (a, b) in zip(hop.air, hop.air.dropFirst()) {
            if b.t!.date.timeIntervalSince(a.t!.date) > lullS { stretches.append([]) }
            stretches[stretches.count - 1].append(b)
        }
        return (off(hop.air, 50), stretches.allSatisfy { (off($0, 15) ?? 0) <= fitM })
    }

    /// Was this flight in the air then, give or take?
    static func wasUp(_ f: Flight, _ t: Date) -> Bool {
        f.off!.addingTimeInterval(-timeSlop) <= t && t <= f.on!.addingTimeInterval(timeSlop)
    }

    /// About how long a nonstop flight takes, on the slow side.
    static func nonstopS(_ hop: Hop) -> TimeInterval {
        nonstopExtraS + Tracks.haversine(hop.start.lat, hop.start.lon, hop.end.lat, hop.end.lon) / nonstopMS
    }

    /// Were all the points in the air recorded just after take-off, or all just before landing? A
    /// flight to somewhere else that left (or landed) about then would fit them too.
    static func oneEnd(_ hop: Hop, _ f: Flight) -> Bool {
        hop.air.allSatisfy { $0.t!.date.timeIntervalSince(f.off!) < soonS }
            != hop.air.allSatisfy { f.on!.timeIntervalSince($0.t!.date) < soonS }
    }
}

// MARK: - Lookups and runs

extension RoadToKML {
    static let noFlightKey = "Flights need a FlightAware AeroAPI key (flightaware.com/aeroapi, the free Personal plan): "
        + "add it in the Roads tab's Settings."

    private func flightAware(_ path: String, _ params: [(String, String)]) throws -> [String: Any] {
        let url = Flights.api + path + (params.isEmpty ? "" : "?" + params.map { "\($0.0)=\(Flights.quote($0.1))" }.joined(separator: "&"))
        var status = 0, body = Data()
        for attempt in 0..<3 {
            do {
                (status, body) = try services.flightAware(url, flightAwareKey)
            } catch let e as CancelledError {
                throw e
            } catch {
                throw FlightError("couldn't reach FlightAware (\(error))", again: true)
            }
            if status != 429 { break }
            if attempt < 2 {                    // a Personal key allows 10 lookups a minute
                log("  FlightAware asks to slow down; waiting 30 s...")
                try pause(30)
            }
        }
        let data = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        if status == 200, let data { return data }
        let detail = Py.strip(data?["detail"] as? String ?? "")
        if status == 401 { throw FlightError("FlightAware didn't accept the AeroAPI key (or the key's plan doesn't include this)") }
        if status == 429 { throw FlightError("FlightAware's limit on lookups was reached; try again in a few minutes", again: true) }
        throw FlightError("FlightAware answered HTTP \(status)" + (detail.isEmpty ? "" : ": \(detail)"), again: status >= 500)
    }

    /// get_track: the flight's positions, without taxiing.
    private func flightTrack(_ f: Flight) throws -> [FlightPosition] {
        let data = try flightAware("/flights/\(Flights.quote(f.id))/track", [])
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        var pos = (data["positions"] as? [[String: Any]] ?? []).compactMap { p -> FlightPosition? in
            guard let lat = num(p["latitude"]), let lon = num(p["longitude"]) else { return nil }
            return FlightPosition(lat: lat, lon: lon, altitude: num(p["altitude"]) ?? 0, time: Flights.time(p["timestamp"] as? String),
                                  taxiing: p["update_type"] as? String == "X" && (num(p["groundspeed"]) ?? 0) < 50)
        }
        while pos.first?.taxiing == true { pos.removeFirst() }
        while pos.last?.taxiing == true { pos.removeLast() }
        if pos.count < 2 { throw FlightError("FlightAware has no track for \(f.ident)") }
        return pos
    }

    private func logChoices(_ choices: [FlightChoice], group: String) {
        for c in choices {
            log("    \(c.origin)-\(c.dest) \(c.ident)  \(c.times)  (--flight \(c.ident) --date \(c.day) --from \(c.origin) --to \(c.dest))")
        }
        flightChoices += choices.map { c in
            var c = c
            c.group = group
            return c
        }
    }

    /// _save_flight
    private func saveFlight(_ f: Flight, _ positions: [FlightPosition], output: String = "") throws -> String {
        let (name, note) = Planning.uniqueOutput(output.isEmpty ? "\(f.name).kml" : output) {
            FileManager.default.fileExists(atPath: outputURL($0).path)
        }
        if let note { log(note) }
        try Data(Flights.kml(f.name, positions).utf8).write(to: outputURL(name), options: .atomic)
        log("  Flight path: \(positions.count) position(s).")
        log("  Saved: \(name)")
        outputs.append(name)
        flightOutputs.append(name)
        return name
    }

    /// find_by_number: the one flight with this number that left on `day`, or the legs it flew.
    private func flightByNumber(_ ident: String, _ day: DayDate, from: String, to: String) throws -> (Flight?, [FlightChoice]) {
        let now = today()
        let first = Date(timeIntervalSince1970: Double(day.ordinal) * 86400)
        if first.addingTimeInterval(36 * 3600) <= now.addingTimeInterval(-Flights.maxAge) { throw FlightError("\(day) is \(Flights.tooOld)") }
        if first > now.addingTimeInterval(14 * 3600) { throw FlightError("\(day) hasn't happened yet") }
        let start = max(first.addingTimeInterval(-38 * 3600), now.addingTimeInterval(-Flights.maxAge + 300))
        let end = min(first.addingTimeInterval(60 * 3600), now.addingTimeInterval(2 * 86400 - 300))
        let data = try flightAware("/flights/\(Flights.quote(ident))", [("start", Flights.iso(start)), ("end", Flights.iso(end)), ("max_pages", "1")])
        let flights = (data["flights"] as? [[String: Any]] ?? []).map { Flight(raw: $0) }.filter { !$0.cancelled }
        if flights.isEmpty { throw FlightError("FlightAware has no flight \(ident) around \(day)") }
        let hits = flights.filter {
            $0.days.contains(day) && (from.isEmpty || $0.origin.codes.contains(from.uppercased()))
                && (to.isEmpty || $0.dest.codes.contains(to.uppercased()))
        }
        if hits.isEmpty {
            let seen = Set(flights.compactMap { f in f.day.map { "\(f.origin.label)-\(f.dest.label) on \($0)" } }).sorted()
            throw FlightError("FlightAware has no \(ident) leaving on \(day)" + (from.isEmpty ? "" : " from \(from.uppercased())")
                              + (to.isEmpty ? "" : " to \(to.uppercased())") + " (it has \(seen.joined(separator: ", ")))")
        }
        let done = hits.filter(\.landed)
        if done.isEmpty { throw FlightError("\(ident) hasn't landed yet, as far as FlightAware knows; try again later") }
        if done.count > 1 { return (nil, Tracks.stableSorted(done) { $0.off! < $1.off! }.map(\.choice)) }
        return (done[0], [])
    }

    /// run_flight: --flight, one flight's path by its number and date.
    func runFlight(_ o: Options) throws -> String? {
        if o.track != nil || !o.road.isEmpty { throw UsageError("--flight can't be used with --track or --road") }
        guard let day = DayDate(iso: Py.strip(o.date ?? "")) else { throw UsageError("--flight needs --date YYYY-MM-DD, the day it left") }
        let ident = Flights.normalIdent(o.flight)
        log("\n\(RoadToKML.rule)")
        log("  Road to KML  —  Flight \(ident) \(day)")
        log(RoadToKML.rule)
        if flightAwareKey.isEmpty { throw fail(RoadToKML.noFlightKey) }
        let output: String
        do {
            let (flight, choices) = try flightByNumber(ident, day, from: Py.strip(o.clipFrom), to: Py.strip(o.clipTo))
            guard let flight else {
                log("  \(ident) flew \(choices.count) legs on \(day). Say which with --from and --to:")
                logChoices(choices, group: "\(ident) \(day)")
                throw fail("More than one flight fits.")
            }
            log("  \(flight.name), \(flight.times)")
            output = try saveFlight(flight, try flightTrack(flight), output: Py.strip(o.output))
        } catch let e as FlightError {
            throw fail(e.description.prefix(1).uppercased() + e.description.dropFirst() + ".")
        }
        log("\nDone. Open \(output) in Google Earth or any KML viewer.\n")
        return output
    }

    /// identify: which flight a hop was.
    private func identify(_ hop: Hop) throws -> Found {
        let now = today()
        let t0 = hop.start.t!.date, t1 = hop.end.t!.date
        if t1 <= now.addingTimeInterval(-Flights.maxAge) { throw FlightError("it was \(Flights.tooOld)") }
        let start = max(t0.addingTimeInterval(-6 * 3600), now.addingTimeInterval(-Flights.maxAge + 300))
        let end = min(t1, now.addingTimeInterval(86400))
        var seen: [String: Flight] = [:], flying: [Date] = []
        for a in hop.origins.prefix(2) {
            for b in hop.dests.prefix(2) {
                try checkCancel()
                let data = try flightAware("/airports/\(a.icao)/flights/to/\(b.icao)", [
                    ("connection", "nonstop"), ("start", Flights.iso(start)), ("end", Flights.iso(end)), ("max_pages", "2")])
                for item in data["flights"] as? [[String: Any]] ?? [] {
                    guard let segs = item["segments"] as? [[String: Any]], segs.count == 1 else { continue }
                    let f = Flight(raw: segs[0])
                    guard !f.cancelled, let off = f.off, off >= t0.addingTimeInterval(-Flights.timeSlop) else { continue }
                    guard let on = f.on else { flying.append(off); continue }
                    if on <= t1.addingTimeInterval(Flights.timeSlop), seen[f.id] == nil { seen[f.id] = f }
                }
            }
        }
        // It can't have taken off while you were still seen at the airport. If that leaves none,
        // something is off: then it's for you to say.
        var since = t0, odd = false
        if let still = hop.still, !seen.isEmpty {
            let first = still.addingTimeInterval(-Flights.timeSlop)
            let later = seen.filter { $0.value.off! >= first }
            if !later.isEmpty {
                (seen, since) = (later, still)
            } else if flying.contains(where: { $0 >= first }) {
                seen = [:]
            } else {
                odd = true
            }
        }
        // the least time to spare first
        func spare(_ f: Flight) -> Double { t1.timeIntervalSince(since) - f.on!.timeIntervalSince(f.off!) }
        let found = seen.values.sorted { (spare($0), $0.id) < (spare($1), $1.id) }
        if found.isEmpty {
            if !flying.isEmpty { throw FlightError("FlightAware doesn't have its landing yet; run this again in a while", again: true) }
            let none = "FlightAware has no nonstop flight between those airports at that time"
            if t1.timeIntervalSince(t0) >= Flights.nonstopS(hop) + Flights.connectS { return Found(connection: none) }
            throw FlightError(none + " (a private flight, or another airport nearby?)")
        }
        func could(_ fs: [Flight]) -> [FlightChoice] { fs.sorted { ($0.off!, $0.id) < ($1.off!, $1.id) }.map(\.choice) }
        if found.count == 1 && flightSaved(found[0]) { return Found(flight: found[0]) }
        // Two flights take at least connectS longer than one. So does one after a long wait without GPS.
        let extra = Int((spare(found[0]) / 60).rounded(.down))
        let longer = spare(found[0]) >= Flights.connectS ? "it took \(extra / 60) h \(extra % 60) min longer than a nonstop flight" : ""
        if !hop.air.isEmpty {
            // those that were flying when most of the points in the air were recorded
            let flown = found.filter { f in 2 * hop.air.filter { Flights.wasUp(f, $0.t!.date) }.count >= hop.air.count }
            var close: [(off: Double, flight: Flight, track: [FlightPosition], whole: Bool)] = []
            for f in flown.prefix(4) {
                let track = try flightTrack(f)
                let (away, whole) = Flights.distanceOff(hop, f, track)
                if let off = away ?? (found.count == 1 && longer.isEmpty ? 0 : nil), off <= Flights.fitM {
                    close.append((off, f, track, whole))
                }
            }
            close.sort { $0.off < $1.off }
            // Flights a minute or two apart fly nearly the same path: the right one is far closer.
            if let best = close.first, close.count == 1 || close[1].off > 2 * best.off + Flights.clearM, best.whole,
               best.off <= Flights.sameM || longer.isEmpty || !Flights.oneEnd(hop, best.flight) {
                return Found(flight: best.flight, positions: best.track)
            }
            if !longer.isEmpty {
                let left = close.map(\.flight) + flown.dropFirst(4)
                return Found(choices: could(left), connection: left.isEmpty ? "no nonstop flight between those airports fits these points" : longer)
            }
            return Found(choices: could(found))
        }
        if found.count == 1 && longer.isEmpty && !odd { return Found(flight: found[0], positions: try flightTrack(found[0])) }
        return Found(choices: could(found), connection: longer)
    }

    private func flightSaved(_ f: Flight) -> Bool { FileManager.default.fileExists(atPath: outputURL("\(f.name).kml").path) }

    /// still_there with seen_at_rest, for the files of a run: when you were last seen at the airport.
    func stillThere(_ hops: [Hop], _ o: Options) throws -> [Hop] {
        guard let first = hops.map({ $0.start.t! }).min(), let last = hops.map({ $0.end.t! }).max() else { return hops }
        var files = (o.track ?? []) + (o.before ?? [])
        if let r = o.recordings { files += Tracks.recordingFiles(try recordingNames(r), first: first.localDate, last: last.localDate) }
        return Flights.stillThere(hops, files.flatMap { p in
            Flights.seenAtRest(p) { try? Data(contentsOf: resolvePath($0), options: .mappedIfSafe) }
        })
    }

    /// _find_flights: look up and save each flight in the GPS history. Never stops the run.
    func findFlights(_ hops: [Hop]) throws -> [String] {
        if hops.isEmpty {
            log("\n  Flights: none in these points.")
            return []
        }
        var saved: [String] = []
        for h in hops {
            let a = h.start.t!.localTime, b = h.end.t!.localTime
            if h.dests.isEmpty {
                let from = h.origins.first.map { "from \($0.iata)" } ?? "already in the air"
                log("\n  Flight: \(from) at \(a.format("yyyy-MM-dd HH:mm")), "
                    + "and still in the air where these points end. It's saved with the ones it landed in.")
                continue
            }
            if h.origins.isEmpty {
                log("\n  Flight: to \(h.dests[0].iata), landed by \(b.format("yyyy-MM-dd HH:mm")), but already in the air where these points begin.")
                log("  Note: to find that flight, add the recording from before with --before, or save it by number with --flight.")
                flightTroubles.append(FlightTrouble(h, "it took off before this recording began, so save it with Flight in the Roads tab", .cut))
                continue
            }
            let route = "\(h.origins[0].iata) to \(h.dests[0].iata)", group = FlightTrouble.group(h)
            log("\n  Flight: \(route), between \(a.format("yyyy-MM-dd HH:mm")) and \(b.format("HH:mm")).")
            if let still = h.still {
                log("  You were still at \(h.origins[0].iata) at \(Stamp(still, offset: a.offset).format("HH:mm")), by a rough position.")
            }
            if flightAwareKey.isEmpty {
                log("  Note: \(RoadToKML.noFlightKey)")
                flightTroubles.append(FlightTrouble(h, "add a FlightAware key in the Roads tab's Settings to save the path", .noKey))
                continue
            }
            do {
                let found = try identify(h)
                let choices = found.choices
                if found.flight == nil && !found.connection.isEmpty {
                    if choices.isEmpty {
                        log("  Note: \(found.connection), so it was probably a connection. Save each of its flights by number with --flight.")
                    } else {
                        log("  Note: \(found.connection), so it may have been a connection: if so, save each of its flights by number with --flight.")
                        log("  If it was a nonstop flight, save the right one with:")
                        logChoices(choices, group: group)
                    }
                    flightTroubles.append(FlightTrouble(h, "it \(choices.isEmpty ? "was probably" : "may have been") a connection, so save each of its flights with Flight in the Roads tab", .connection))
                    continue
                }
                guard let flight = found.flight else {
                    log("  Note: \(choices.count) flight(s) could be it, and your points don't settle which. Save the right one with:")
                    logChoices(choices, group: group)
                    flightTroubles.append(FlightTrouble(h, "it could be \(choices.map(\.ident).joined(separator: " or ")), so save the right one with Flight in the Roads tab", .choose))
                    continue
                }
                log("  It was \(flight.name), \(flight.times).")
                guard let positions = found.positions, !flightSaved(flight) else {
                    log("  Its path is already in the folder.")
                    continue
                }
                saved.append(try saveFlight(flight, positions))
            } catch let e as FlightError {
                log("  WARNING: couldn't look this flight up: \(e).")
                let old = h.end.t!.date <= today().addingTimeInterval(-Flights.maxAge)
                flightTroubles.append(FlightTrouble(h, "\(e)", e.again ? .again : old ? .tooOld : .failed))
                if e.again { missing.flights += 1 }
            }
        }
        return saved
    }
}
