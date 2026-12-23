import Foundation

// road_flights.py: flights, from FlightAware's AeroAPI, by number (--flight) or found in GPS
// history (--flights). See that file for how it works.

/// A lookup that didn't work, in words for the log.
struct FlightError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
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

    /// The command line that saves it.
    public var argv: [String] { ["--flight", ident, "--date", day, "--from", origin, "--to", dest] }
}

/// A flight in GPS history: the last and first points on the ground, and those in the air.
struct Hop {
    let start: TrackPoint, end: TrackPoint
    let air: [TrackPoint]
    let origins: [Airport], dests: [Airport]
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
    static let airportM = 8_000.0, airportFarM = 40_000.0
    static let timeSlop: TimeInterval = 5 * 60
    static let looseS = 3.0 * 3600
    static let fitM = 15_000.0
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
    /// airport to the first at another. `eve` is the day before's points: a flight that took
    /// off then counts if it landed among `points`.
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
        var hops: [Hop] = [], i = 0, done = 0
        while i < legs.count {
            guard air(i) else { i += 1; continue }
            var first = i, last = i
            while first > 0 && legs[first - 1].v >= keepSpeed && first - 1 >= done { first -= 1 }
            while true {
                var j = last + 1, lull = 0.0
                while j < legs.count && !air(j) && lull + legs[j].s <= lullS { lull += legs[j].s; j += 1 }
                guard j < legs.count, air(j), lull == 0 || stillGoing(last + 1, j) else { break }
                last = j
            }
            while last + 1 < legs.count && legs[last + 1].v >= keepSpeed { last += 1 }
            i = last + 1
            done = i
            let a = pts[first], b = pts[last + 1]
            if Tracks.haversine(a.lat, a.lon, b.lat, b.lon) < hopMinM || b.t! < since { continue }
            // With the phone off all the way, only being right at both airports says it was a flight.
            let flown = last > first
            let origins = nearAirports(a.lat, a.lon, far: flown), dests = nearAirports(b.lat, b.lon, far: flown)
            guard let o = origins.first, let d = dests.first, o != d else { continue }
            hops.append(Hop(start: a, end: b, air: Array(pts[(first + 1)..<(last + 1)]), origins: origins, dests: dests))
        }
        return hops
    }

    /// without_air: the points, less those in the air (which could otherwise match roads below).
    static func withoutAir(_ points: [TrackPoint], _ hops: [Hop]) -> [TrackPoint] {
        guard hops.contains(where: { !$0.air.isEmpty }) else { return points }
        return points.filter { p in
            guard let t = p.t else { return true }
            return !hops.contains { $0.start.t! < t && t < $0.end.t! }
        }
    }

    /// fits: do the points recorded in the air follow this track? nil if there's nothing to go on.
    static func fits(_ hop: Hop, _ track: [FlightPosition]) -> Bool? {
        let line = track.filter { $0.time != nil }
        var off: [Double] = []
        for k in stride(from: 0, to: hop.air.count, by: max(1, hop.air.count / 50)) {
            let p = hop.air[k], t = p.t!.date
            for (a, b) in zip(line, line.dropFirst()) where a.time! <= t && t <= b.time! && b.time!.timeIntervalSince(a.time!) <= 300 {
                let span = b.time!.timeIntervalSince(a.time!)
                let f = span > 0 ? t.timeIntervalSince(a.time!) / span : 0
                off.append(Tracks.haversine(p.lat, p.lon, a.lat + (b.lat - a.lat) * f, a.lon + (b.lon - a.lon) * f))
                break
            }
        }
        if off.isEmpty { return nil }
        return off.sorted()[off.count / 2] <= fitM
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
                throw FlightError("couldn't reach FlightAware (\(error))")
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
        if status == 429 { throw FlightError("FlightAware's limit on lookups was reached; try again in a few minutes") }
        throw FlightError("FlightAware answered HTTP \(status)" + (detail.isEmpty ? "" : ": \(detail)"))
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

    private func logChoices(_ choices: [FlightChoice]) {
        for c in choices {
            log("    \(c.origin)-\(c.dest) \(c.ident)  \(c.times)  (--flight \(c.ident) --date \(c.day) --from \(c.origin) --to \(c.dest))")
        }
        flightChoices += choices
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
                logChoices(choices)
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

    /// identify: which flight a hop was, with its positions (nil if it's saved already), or
    /// the flights it could have been.
    private func identify(_ hop: Hop) throws -> (Flight?, [FlightPosition]?, [FlightChoice]) {
        let now = today()
        let t0 = hop.start.t!.date, t1 = hop.end.t!.date
        if t1 <= now.addingTimeInterval(-Flights.maxAge) { throw FlightError("it was \(Flights.tooOld)") }
        let start = max(t0.addingTimeInterval(-6 * 3600), now.addingTimeInterval(-Flights.maxAge + 300))
        let end = min(t1, now.addingTimeInterval(86400))
        var seen: [String: Flight] = [:], flying = false
        for a in hop.origins.prefix(2) {
            for b in hop.dests.prefix(2) {
                try checkCancel()
                let data = try flightAware("/airports/\(a.icao)/flights/to/\(b.icao)", [
                    ("connection", "nonstop"), ("start", Flights.iso(start)), ("end", Flights.iso(end)), ("max_pages", "2")])
                for item in data["flights"] as? [[String: Any]] ?? [] {
                    guard let segs = item["segments"] as? [[String: Any]], segs.count == 1 else { continue }
                    let f = Flight(raw: segs[0])
                    guard !f.cancelled, let off = f.off, off >= t0.addingTimeInterval(-Flights.timeSlop) else { continue }
                    guard let on = f.on else { flying = true; continue }
                    if on <= t1.addingTimeInterval(Flights.timeSlop), seen[f.id] == nil { seen[f.id] = f }
                }
            }
        }
        // the least time to spare first
        func spare(_ f: Flight) -> Double { t1.timeIntervalSince(t0) - f.on!.timeIntervalSince(f.off!) }
        let found = seen.values.sorted { (spare($0), $0.id) < (spare($1), $1.id) }
        if found.isEmpty {
            throw FlightError(flying ? "FlightAware doesn't have its landing yet; run this again in a while"
                : "FlightAware has no nonstop flight between those airports at that time (a private flight, or a "
                    + "connection with the phone off?)")
        }
        if found.count == 1 && flightSaved(found[0]) { return (found[0], nil, []) }
        let choices = found.sorted { ($0.off!, $0.id) < ($1.off!, $1.id) }.map(\.choice)
        if !hop.air.isEmpty {
            for f in found.prefix(4) {
                let track = try flightTrack(f)
                let ok = Flights.fits(hop, track)
                if ok == true || (ok == nil && found.count == 1) { return (f, track, []) }
            }
            return (nil, nil, choices)
        }
        if found.count == 1 && spare(found[0]) <= Flights.looseS { return (found[0], try flightTrack(found[0]), []) }
        return (nil, nil, choices)
    }

    private func flightSaved(_ f: Flight) -> Bool { FileManager.default.fileExists(atPath: outputURL("\(f.name).kml").path) }

    /// _find_flights: look up and save each flight in the GPS history. Never stops the run.
    func findFlights(_ hops: [Hop]) throws -> [String] {
        if hops.isEmpty {
            log("\n  Flights: none in these points.")
            return []
        }
        var saved: [String] = []
        for h in hops {
            let a = h.start.t!.localTime, b = h.end.t!.localTime
            log("\n  Flight: \(h.origins[0].iata) to \(h.dests[0].iata), between \(a.format("yyyy-MM-dd HH:mm")) and \(b.format("HH:mm")).")
            if flightAwareKey.isEmpty {
                log("  Note: \(RoadToKML.noFlightKey)")
                flightTrouble = "\(h.origins[0].iata) to \(h.dests[0].iata): add a FlightAware key in the Roads tab's Settings to save its path"
                continue
            }
            do {
                let (flight, positions, choices) = try identify(h)
                guard let flight else {
                    log("  Note: \(choices.count) flight(s) could be it, and your points don't settle which. Save the right one with:")
                    logChoices(choices)
                    flightTrouble = "\(h.origins[0].iata) to \(h.dests[0].iata): it could be \(choices.map(\.ident).joined(separator: " or ")), so save the right one with Flight in the Roads tab"
                    continue
                }
                log("  It was \(flight.name), \(flight.times).")
                guard let positions, !flightSaved(flight) else {
                    log("  Its path is already in the folder.")
                    continue
                }
                saved.append(try saveFlight(flight, positions))
            } catch let e as FlightError {
                log("  WARNING: couldn't look this flight up: \(e).")
                flightTrouble = "\(h.origins[0].iata) to \(h.dests[0].iata): \(e)"
            }
        }
        return saved
    }
}
