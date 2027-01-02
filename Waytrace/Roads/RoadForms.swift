import Foundation
#if canImport(Combine)
import Combine
#endif
import RoadKit

// The forms of road_to_kml_ui.html (GPS history, Flight, Road), turned into command lines for
// the engine.

enum RoadMode: String, CaseIterable, Identifiable, Codable {
    // Same order as the browser UI's tabs: GPS history first.
    case track, flight, road
    var id: String { rawValue }
    var title: String {
        switch self {
        case .road: return "Road"
        case .track: return "GPS history"
        case .flight: return "Flight"
        }
    }
}

/// The two ways to find a road in the Road tab: by its name, or as one OpenStreetMap way.
enum RoadBy: String, CaseIterable, Identifiable {
    case name, link, file
    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: return "Name"
        case .link: return "OSM link"
        case .file: return "OSM file"
        }
    }
}

enum SourceChoice: String, CaseIterable, Identifiable, Codable {
    case auto, osm, tiger, both = "osm,tiger"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "OSM, with TIGER/Line where OSM has nothing"
        case .osm: return "OSM only"
        case .tiger: return "TIGER/Line only"
        case .both: return "OSM and TIGER/Line, combined"
        }
    }
    /// The line under a choice. For a road by name it only says that a county is still missing.
    func detail(track: Bool, needsCounty: Bool = false) -> String? {
        switch (self, track) {
        case (.auto, true): return "TIGER/Line is used instead for stretches OSM couldn't match or where OSM data couldn't be downloaded."
        case (.tiger, true): return "The counties you passed through are found automatically, and each one's road file is downloaded."
        case (.auto, false): return needsCounty ? "Per county, so TIGER/Line fallback needs counties." : nil
        case (.tiger, false), (.both, false): return needsCounty ? "Needs counties." : nil
        default: return nil
        }
    }
}

enum OutlineChoice: String, CaseIterable, Identifiable, Codable {
    case on, both, off
    var id: String { rawValue }
    var title: String {
        switch self {
        case .on: return "Use where mapped"
        case .both: return "Combine with centerlines"
        case .off: return "Don't use"
        }
    }
}

struct Problem: Hashable {
    let field: String
    let message: String
}

/// "Width and output", shared by every form.
struct ShapeOptions: Codable, Equatable {
    var lanes = ""
    var leftWidth = ""
    var rightWidth = ""
    var output = ""
    var notes = ""
    var stripInner = false
    var wait = false

    func args(_ a: inout [String]) {
        let t = { (s: String) in s.trimmingCharacters(in: .whitespaces) }
        if let n = Int(t(lanes)), n != 0 { a += ["--lanes", String(n)] }
        if !t(leftWidth).isEmpty { a += ["--leftwidth", t(leftWidth)] }
        if !t(rightWidth).isEmpty { a += ["--rightwidth", t(rightWidth)] }
        if !t(output).isEmpty { a += ["--output", t(output)] }
        if !t(notes).isEmpty { a += ["--notes", t(notes)] }
        if stripInner { a.append("--strip-inner") }
        if wait { a.append("--wait") }
    }

    func problems() -> [Problem] {
        var p: [Problem] = []
        let t = { (s: String) in s.trimmingCharacters(in: .whitespaces) }
        if !t(lanes).isEmpty && Int(t(lanes)) == nil { p.append(Problem(field: "lanes", message: "Extra lanes must be a whole number.")) }
        if !t(leftWidth).isEmpty && Double(t(leftWidth)) == nil { p.append(Problem(field: "leftwidth", message: "Left edge must be a number of meters.")) }
        if !t(rightWidth).isEmpty && Double(t(rightWidth)) == nil { p.append(Problem(field: "rightwidth", message: "Right edge must be a number of meters.")) }
        return p
    }

}

func outlineArgs(_ o: OutlineChoice, _ a: inout [String]) {
    if o == .off { a.append("--no-outlines") } else if o == .both { a += ["--outlines", "both"] }
}

struct RoadForm: Codable, Equatable {
    var road = ""
    var state = ""
    var county = ""
    var city = ""
    var from = ""
    var to = ""
    var source = SourceChoice.auto
    var junctions = true
    var ramps = false
    var outlines = OutlineChoice.on
    var shape = ShapeOptions()

    func build() -> ([String], [Problem]) {
        let t = { (s: String) in s.trimmingCharacters(in: .whitespaces) }
        var p: [Problem] = [], a: [String] = []
        if t(road).isEmpty { p.append(Problem(field: "road", message: "Enter a road name.")) }
        if t(state).isEmpty { p.append(Problem(field: "state", message: "Enter at least one state.")) }
        if t(from).isEmpty != t(to).isEmpty {
            p.append(Problem(field: t(from).isEmpty ? "from" : "to", message: "Give both ends of the stretch, or neither."))
        }
        if !t(city).isEmpty && Planning.splitList(state).count > 1 {
            p.append(Problem(field: "city", message: "City works with a single state."))
        }
        p += shape.problems()
        a += ["--road", t(road)]
        if !t(state).isEmpty { a += ["--state", t(state)] }
        if !t(county).isEmpty { a += ["--county", t(county)] }
        if !t(city).isEmpty { a += ["--city", t(city)] }
        if source != .auto { a += ["--source", source.rawValue] }
        if !t(from).isEmpty && !t(to).isEmpty { a += ["--from", t(from), "--to", t(to)] }
        if !junctions { a.append("--no-junctions") }
        if ramps { a.append("--ramps") }
        outlineArgs(outlines, &a)
        shape.args(&a)
        return (a, p)
    }

}

enum DateKind: String, CaseIterable, Identifiable, Codable {
    case day, month, range, all
    var id: String { rawValue }
    var title: String {
        switch self {
        case .day: return "One day"
        case .month: return "A month"
        case .range: return "A range"
        case .all: return "Everything"
        }
    }
}

struct TrackForm: Codable, Equatable {
    /// Paths as given to --track (relative to the output folder when inside it).
    var files: [String] = []
    var dateKind = DateKind.day
    var day = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
    var month = Date()
    var rangeFrom = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    var rangeTo = Date()
    var drive = true, walk = true, bike = true, other = true
    var source = SourceChoice.auto
    var junctions = true
    var outlines = OutlineChoice.on
    var shape = ShapeOptions()
    /// Saved as optionals so forms saved by earlier versions still load.
    var photosChoice: Bool?
    var recordingsChoice: Bool?
    var lineChoice: Bool?
    var flightsChoice: Bool?
    var trainChoice: Bool?

    /// Where the app keeps its recordings, from Road KML (the engine's folder).
    static let recordingsFolder = "../Tracks"

    /// Use the photos from the library taken on these dates (--photos).
    var photos: Bool {
        get { photosChoice ?? true }
        set { photosChoice = newValue }
    }

    /// Use this phone's Waytrace recordings from these dates too (--recordings).
    var recordings: Bool {
        get { recordingsChoice ?? true }
        set { recordingsChoice = newValue }
    }

    /// Also save the line KML (--line).
    var line: Bool {
        get { lineChoice ?? false }
        set { lineChoice = newValue }
    }

    /// Find the flights and save their paths (--flights).
    var flights: Bool {
        get { flightsChoice ?? true }
        set { flightsChoice = newValue }
    }

    /// Map train rides, on their tracks.
    var train: Bool {
        get { trainChoice ?? true }
        set { trainChoice = newValue }
    }

    static func ymd(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    var dateSpec: String {
        switch dateKind {
        case .day: return TrackForm.ymd(day)
        case .month: return String(TrackForm.ymd(month).prefix(7))
        case .range: return "\(TrackForm.ymd(rangeFrom))..\(TrackForm.ymd(rangeTo))"
        case .all: return "all"
        }
    }

    var modes: [String] {
        [("drive", drive), ("walk", walk), ("bike", bike), ("other", other), ("train", train)].filter(\.1).map(\.0)
    }

    /// Every kind of trip, if none is picked: for the maps made from a recording, which don't
    /// show this form.
    mutating func pickSomeTrips() {
        guard modes.isEmpty else { return }
        drive = true; walk = true; bike = true; other = true; train = true
    }

    func build() -> ([String], [Problem]) {
        var p: [Problem] = [], a: [String] = []
        if files.isEmpty { p.append(Problem(field: "files", message: "Add at least one file or recording.")) }
        if modes.isEmpty { p.append(Problem(field: "modes", message: "Pick at least one kind of trip.")) }
        if dateKind == .range && rangeTo < rangeFrom { p.append(Problem(field: "date", message: "The last day is before the first.")) }
        p += shape.problems()
        a += ["--track"] + (files.isEmpty ? ["<file>"] : files)
        a += ["--date", dateSpec]
        if source != .auto { a += ["--source", source.rawValue] }
        if !modes.isEmpty && modes.count < 5 { a += ["--travel-modes", modes.joined(separator: ",")] }
        if photos { a += ["--photos", PhotoList.argPath(dateSpec)] }
        if recordings { a += ["--recordings", TrackForm.recordingsFolder] }
        if flights { a.append("--flights") }
        if line { a.append("--line") }
        if !junctions { a.append("--no-junctions") }
        outlineArgs(outlines, &a)
        shape.args(&a)
        return (a, p)
    }

}

/// One flight, by its number and the day it left.
struct FlightForm: Codable, Equatable {
    var number = ""
    var day = Date()
    var from = ""
    var to = ""

    func build() -> ([String], [Problem]) {
        let t = { (s: String) in s.trimmingCharacters(in: .whitespaces) }
        var p: [Problem] = []
        if t(number).isEmpty { p.append(Problem(field: "number", message: "Enter a flight number.")) }
        var a = ["--flight", t(number).isEmpty ? "<number>" : t(number), "--date", TrackForm.ymd(day)]
        if !t(from).isEmpty { a += ["--from", t(from)] }
        if !t(to).isEmpty { a += ["--to", t(to)] }
        return (a, p)
    }

}

struct XMLForm: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable, Identifiable { case url, file; var id: String { rawValue } }
    var kind = Kind.url
    var url = ""
    var file = ""
    var road = ""
    var state = ""
    var from = ""
    var to = ""
    var shape = ShapeOptions()

    var sourcePath: String { (kind == .url ? url : file).trimmingCharacters(in: .whitespaces) }

    func build() -> ([String], [Problem]) {
        let t = { (s: String) in s.trimmingCharacters(in: .whitespaces) }
        var p: [Problem] = [], a: [String] = []
        if sourcePath.isEmpty { p.append(Problem(field: kind == .url ? "url" : "file", message: "Give a link or a file.")) }
        if t(from).isEmpty != t(to).isEmpty { p.append(Problem(field: t(from).isEmpty ? "from" : "to", message: "Give both points, or neither.")) }
        for (f, v) in [("from", from), ("to", to)] where !t(v).isEmpty && (try? Planning.parseClipPoint(t(v))) == nil {
            p.append(Problem(field: f, message: "With a downloaded way, the ends of a stretch must be latitude,longitude points."))
        }
        p += shape.problems()
        a += ["--source", "xml", sourcePath.isEmpty ? "<link-or-file>" : sourcePath]
        if !t(road).isEmpty { a += ["--road", t(road)] }
        if !t(state).isEmpty { a += ["--state", t(state)] }
        if !t(from).isEmpty && !t(to).isEmpty { a += ["--from", t(from), "--to", t(to)] }
        shape.args(&a)
        return (a, p)
    }

}

/// The forms as they're kept between launches.
struct SavedForms: Codable {
    var mode: RoadMode
    /// In the Road tab: one OpenStreetMap way rather than a road by name.
    var way: Bool
    var road: RoadForm, track: TrackForm, xml: XMLForm
    var flight: FlightForm

    init(mode: RoadMode, way: Bool, road: RoadForm, track: TrackForm, xml: XMLForm, flight: FlightForm) {
        (self.mode, self.way, self.road, self.track, self.xml, self.flight) = (mode, way, road, track, xml, flight)
    }

    /// Also reads what earlier builds kept, when OSM way and Batch were tabs of their own.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let tab = try c.decodeIfPresent(String.self, forKey: .mode) ?? ""
        mode = tab == "xml" ? .road : RoadMode(rawValue: tab) ?? .track
        way = try c.decodeIfPresent(Bool.self, forKey: .way) ?? (tab == "xml")
        road = try c.decode(RoadForm.self, forKey: .road)
        track = try c.decode(TrackForm.self, forKey: .track)
        xml = try c.decode(XMLForm.self, forKey: .xml)
        flight = try c.decodeIfPresent(FlightForm.self, forKey: .flight) ?? FlightForm()
    }
}

/// The forms and the chosen tab, kept between launches.
@MainActor
final class RoadFormStore: ObservableObject {
    static let shared = RoadFormStore()

    @Published var mode: RoadMode { didSet { save() } }
    @Published var way: Bool { didSet { save() } }
    @Published var road: RoadForm { didSet { save() } }
    @Published var track: TrackForm { didSet { save() } }
    @Published var flight: FlightForm { didSet { save() } }
    @Published var xml: XMLForm { didSet { save() } }

    private init() {
        let s = UserDefaults.standard.data(forKey: "roads.forms").flatMap { try? JSONDecoder().decode(SavedForms.self, from: $0) }
        mode = s?.mode ?? .track
        way = s?.way ?? false
        road = s?.road ?? RoadForm()
        track = s?.track ?? TrackForm()
        var f = s?.flight ?? FlightForm()
        if f.day < Date(timeIntervalSinceNow: -10 * 86400) { f.day = Date() }   // FlightAware goes back 10 days
        flight = f
        xml = s?.xml ?? XMLForm()
    }

    private func save() {
        let s = SavedForms(mode: mode, way: way, road: road, track: track, xml: xml, flight: flight)
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: "roads.forms") }
    }

    /// The Road tab's choice.
    var roadBy: RoadBy {
        get { !way ? .name : xml.kind == .url ? .link : .file }
        set {
            way = newValue != .name
            if way { xml.kind = newValue == .link ? .url : .file }
        }
    }

    func build() -> ([String], [Problem]) {
        switch mode {
        case .road: return way ? xml.build() : road.build()
        case .track: return track.build()
        case .flight: return flight.build()
        }
    }

    /// "python road_to_kml.py ..." for the current tab.
    var command: String { OptionParser.shellQuote(["python", "road_to_kml.py"] + build().0) }
}
