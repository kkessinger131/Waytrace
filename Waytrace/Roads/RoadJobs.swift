import Foundation
import Combine
import MapKit
import RoadKit
import UIKit

/// One line of a run's log, colored the way road_to_kml_ui.html colors it.
struct LogLine: Identifiable, Hashable {
    enum Kind { case plain, error, warning, ok, heading }
    let id: Int
    let text: String
    let kind: Kind

    static func classify(_ line: String) -> Kind {
        if line.contains("ERROR") || line.contains("error:") || line.contains("FAILED") { return .error }
        if line.contains("WARNING") || line.contains("Note:") || line.contains("Reminder:") { return .warning }
        if line.contains("Saved:") || line.hasPrefix("Done.") || line.range(of: "\\bOK\\b", options: .regularExpression) != nil { return .ok }
        if line.range(of: "^\\s*(=+|-{3}|#{4})", options: .regularExpression) != nil || line.contains("Road to KML") { return .heading }
        return .plain
    }
}

/// A road surface ready for MapKit: polygons (with holes) and pins for junctions left round;
/// for a line file (--line), its lines and photos; for a flight, its path.
struct MapSurface: Sendable {
    struct Polygon: Sendable { let exterior: [CLLocationCoordinate2D]; let holes: [[CLLocationCoordinate2D]] }
    struct Pin: Identifiable, Sendable {
        enum Kind: Sendable { case junction, photo, photoByTime }
        let id: Int; let coordinate: CLLocationCoordinate2D; let title: String; let detail: String
        var kind = Kind.junction
    }
    var polygons: [Polygon] = []
    var lines: [[CLLocationCoordinate2D]] = []
    var pins: [Pin] = []
    var description = ""

    var isEmpty: Bool { polygons.isEmpty && pins.isEmpty && lines.isEmpty }

    var mkLines: [MKPolyline] { lines.map { MKPolyline(coordinates: $0, count: $0.count) } }

    /// Adds another file's shapes (a run's line file to its surface).
    mutating func merge(_ other: MapSurface) {
        polygons += other.polygons
        lines += other.lines
        let base = (pins.map(\.id).max() ?? 0) + 1
        pins += other.pins.map { Pin(id: base + $0.id, coordinate: $0.coordinate, title: $0.title, detail: $0.detail, kind: $0.kind) }
    }

    var mkPolygons: [MKPolygon] {
        polygons.map { p in
            let holes = p.holes.map { MKPolygon(coordinates: $0, count: $0.count) }
            return MKPolygon(coordinates: p.exterior, count: p.exterior.count, interiorPolygons: holes)
        }
    }

    var rect: MKMapRect? {
        var r: MKMapRect?
        for p in polygons {
            for c in p.exterior {
                let pt = MKMapPoint(c)
                let one = MKMapRect(x: pt.x, y: pt.y, width: 0, height: 0)
                r = r.map { $0.union(one) } ?? one
            }
        }
        for c in pins.map(\.coordinate) + lines.joined() {
            let pt = MKMapPoint(c)
            let one = MKMapRect(x: pt.x, y: pt.y, width: 0, height: 0)
            r = r.map { $0.union(one) } ?? one
        }
        return r
    }

    /// From the engine's WGS84 result.
    init(geometry: Geometry?, pins: [RoundJunction]) {
        if let g = geometry {
            for p in g.polygonParts {
                let r = p.rings
                polygons.append(Polygon(exterior: r.exterior.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) },
                                        holes: r.interiors.map { $0.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) } }))
            }
        }
        self.pins = pins.enumerated().map { i, p in
            Pin(id: i, coordinate: CLLocationCoordinate2D(latitude: p.lat, longitude: p.lon), title: "Junction left round \(i + 1)",
                detail: p.reason)
        }
    }

    init() {}

    /// From a KML file written by road_to_kml (or anything with Polygons and Points).
    init(kml data: Data) throws {
        let root = try MiniXML.parse(data)
        func coords(_ text: String) -> [CLLocationCoordinate2D] {
            text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" }).compactMap { item in
                let p = item.split(separator: ",")
                guard p.count >= 2, let lon = Double(p[0]), let lat = Double(p[1]) else { return nil }
                return CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
        }
        func ring(_ boundary: MiniXMLNode?) -> [CLLocationCoordinate2D]? {
            guard let b = boundary, let c = b.iter().first(where: { $0.local == "coordinates" }) else { return nil }
            return coords(c.text)
        }
        var n = 0
        for el in root.iter() {
            if el.local == "LineString", let c = el.iter().first(where: { $0.local == "coordinates" }) {
                let line = coords(c.text)
                if line.count >= 2 { lines.append(line) }
            } else if el.local == "Track" {              // a flight's gx:Track
                let line = el.children.filter { $0.local == "coord" }.compactMap { c -> CLLocationCoordinate2D? in
                    let p = c.text.split(separator: " ").compactMap { Double($0) }
                    return p.count >= 2 ? CLLocationCoordinate2D(latitude: p[1], longitude: p[0]) : nil
                }
                if line.count >= 2 { lines.append(line) }
            } else if el.local == "Polygon" {
                guard let outer = ring(el.children.first { $0.local == "outerBoundaryIs" }), outer.count >= 3 else { continue }
                let holes = el.children.filter { $0.local == "innerBoundaryIs" }.compactMap { ring($0) }
                polygons.append(Polygon(exterior: outer, holes: holes))
            } else if el.local == "Placemark", let pt = el.iter().first(where: { $0.local == "Point" }),
                      let c = pt.iter().first(where: { $0.local == "coordinates" }), let ll = coords(c.text).first {
                // A line file's GPS points (#fix) stay off the map; its photos show.
                let style = el.children.first { $0.local == "styleUrl" }?.text ?? ""
                if style == "#fix" { continue }
                n += 1
                let name = el.children.first { $0.local == "name" }?.text ?? "Point \(n)"
                let desc = el.children.first { $0.local == "description" }?.text ?? ""
                let kind: Pin.Kind = !style.hasPrefix("#wt") ? .junction : style.hasSuffix("ByTime") ? .photoByTime : .photo
                pins.append(Pin(id: n, coordinate: ll, title: name, detail: desc, kind: kind))
            } else if el.local == "Document", description.isEmpty {
                description = el.children.first { $0.local == "description" }?.text ?? ""
            }
        }
    }
}

/// A KML file in the output folder.
struct OutputFile: Identifiable, Hashable {
    let url: URL
    let size: Int
    let modified: Date
    var id: String { url.lastPathComponent }
    var name: String { url.lastPathComponent }
}

/// One run of the engine, watched by the UI.
@MainActor
final class RoadJob: ObservableObject, Identifiable {
    enum Status: Equatable { case running, done, failed, cancelled }

    let id = UUID()
    let label: String
    let argv: [String]
    let started = Date()
    @Published var lines: [LogLine] = []
    @Published var status: Status = .running
    @Published var ended: Date?
    @Published var outputs: [URL] = []
    @Published var surface = MapSurface()
    @Published var errorLine: String?
    /// The flight paths among `outputs`, the flights to pick from when the run couldn't tell
    /// which one you took, those still to pick from the run before, and why the ones that
    /// weren't saved weren't.
    @Published var flights: [String] = []
    @Published var flightChoices: [FlightChoice] = []
    @Published var flightsLeft: [FlightChoice] = []
    @Published var flightTroubles: [FlightTrouble] = []
    /// What the run couldn't download.
    var missing = MissingData()
    /// Which runs the notification leaves out: every one of a round of reruns (one says when
    /// they're all done), and further tries of a map until it's complete.
    enum Quiet { case no, untilComplete, always }
    var quiet = Quiet.no
    var isQuiet: Bool { quiet == .always || (quiet == .untilComplete && (status != .done || missing.any)) }

    init(label: String, argv: [String]) {
        self.label = label
        self.argv = argv
    }

    var statusWords: String {
        switch status {
        case .running: return "running"
        case .done: return "finished"
        case .failed: return "stopped with an error"
        case .cancelled: return "cancelled"
        }
    }
}

/// Runs road_to_kml jobs one at a time on a background thread and keeps the output folder.
@MainActor
final class RoadJobs: ObservableObject {
    static let shared = RoadJobs()

    let outputDirectory: URL
    let inputsDirectory: URL
    let statsURL: URL

    @Published var current: RoadJob?
    @Published private(set) var files: [OutputFile] = []
    @Published var overpassURL: String {
        didSet { UserDefaults.standard.set(overpassURL, forKey: "roads.overpassURL") }
    }
    /// Is there a FlightAware key? (The key itself stays in the Keychain.)
    @Published var hasFlightKey = !FlightKey.load().isEmpty

    private var engine: RoadToKML?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let pending = PendingLines()
    /// Slows the engine down while the app is in the background (see BackgroundPacer).
    let pacer = BackgroundPacer()
    private var onFinish: (@MainActor (RoadJob) -> Void)?
    private var automatic = false

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let out = docs.appendingPathComponent("Road KML", isDirectory: true)
        let inputs = out.appendingPathComponent("Inputs", isDirectory: true)
        for d in [out, inputs] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        outputDirectory = out
        inputsDirectory = inputs
        statsURL = out.appendingPathComponent("overpass_mirror_stats.txt")
        _overpassURL = Published(initialValue: UserDefaults.standard.string(forKey: "roads.overpassURL") ?? "")
        refreshFiles()
        let pacer = self.pacer
        Pacing.hook = { pacer.tick() }
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            pacer.inBackground = true
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            pacer.inBackground = false
        }
    }

    var isRunning: Bool { current?.status == .running }

    /// A path for the command line: relative to the output folder when it's inside it
    /// (the app's folder moves when iOS updates the app, so saved batches keep working).
    func argPath(_ url: URL) -> String {
        let base = outputDirectory.standardizedFileURL.path + "/"
        let p = url.standardizedFileURL.path
        return p.hasPrefix(base) ? String(p.dropFirst(base.count)) : p
    }

    func url(forArg p: String) -> URL {
        p.hasPrefix("/") ? URL(fileURLWithPath: p) : outputDirectory.appendingPathComponent(p)
    }

    /// Copy a file the user picked (Files app, iCloud Drive…) into Inputs.
    func importFile(_ source: URL) throws -> URL {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var dest = inputsDirectory.appendingPathComponent(source.lastPathComponent)
        if FileManager.default.fileExists(atPath: dest.path) {
            let same = (try? Data(contentsOf: dest)) == (try? Data(contentsOf: source))
            if !same {
                let stem = source.deletingPathExtension().lastPathComponent, ext = source.pathExtension
                var k = 2
                repeat {
                    dest = inputsDirectory.appendingPathComponent("\(stem)-\(k)" + (ext.isEmpty ? "" : ".\(ext)"))
                    k += 1
                } while FileManager.default.fileExists(atPath: dest.path)
            } else {
                return dest
            }
        }
        try FileManager.default.copyItem(at: source, to: dest)
        return dest
    }

    /// Write a recording as Takeout Records.json into Inputs (what --track reads, with
    /// accuracy and walking/driving per point).
    func recordingInput(_ session: TrackSession) throws -> URL {
        let points = TrackStore.shared.loadPoints(from: session.url)
        let data = try Exporter.records([ExportTrack(name: session.name, points: points, seen: RecordingLog.load(for: session.url).allSeen)])
        let url = inputsDirectory.appendingPathComponent("\(session.name)_Records.json")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// The points of the 24 hours before a recording's first one, from every recording, for
    /// --before: a flight cut in two at midnight took off in the one before. nil if there are none.
    func beforeInput(_ name: String, first: Date) -> URL? {
        // Newest first, back to the last one that began before then (it may have run into it).
        // Names are in the time zone of where they began, so allow a day either way.
        var near: [[TrackPoint]] = [], seen: [RecordingLog.Spot] = []
        for s in TrackStore.shared.sessions() {
            guard let start = s.startDate, start < first.addingTimeInterval(86400) else { continue }
            near.append(TrackStore.shared.loadPoints(from: s.url))
            seen += RecordingLog.load(for: s.url).allSeen
            if start < first.addingTimeInterval(-2 * 86400) { break }
        }
        let points = DailyPlan.points(before: first, from: near)
        let url = inputsDirectory.appendingPathComponent("\(name)_before_Records.json")
        guard !points.isEmpty, let data = try? Exporter.records([ExportTrack(name: name, points: points, seen: seen)]),
              (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return url
    }

    /// Writes the photo lists (Inputs/photos_<dates>.csv) that argv or batch rows name, from
    /// the photo library, just before a run. Without access to the photos the lists are left
    /// empty, and the note to show is returned.
    /// `window`: only the photos taken then, whatever dates the lists are named for.
    func preparePhotoLists(argv: [String], rows: [[String: String]] = [], window only: ClosedRange<Date>? = nil, ask: Bool) async -> String? {
        var specs: [String: String] = [:]
        var i = 0
        while i < argv.count {
            i += 1
            guard argv[i - 1] == "--photos" else { continue }
            while i < argv.count && !argv[i].hasPrefix("--") {
                if let s = PhotoList.dateSpec(of: argv[i]) { specs[argv[i]] = s }
                i += 1
            }
        }
        for r in rows {
            for p in (r["photos"] ?? "").split(separator: ";") {
                let path = p.trimmingCharacters(in: .whitespaces)
                if let s = PhotoList.dateSpec(of: path) { specs[path] = s }
            }
        }
        guard !specs.isEmpty else { return nil }
        var access = PhotoLibrary.currentAccess
        if access == nil && ask { access = await PhotoLibrary.requestAccess() }
        let allowed = access == .allowed || access == .limited
        try? FileManager.default.createDirectory(at: inputsDirectory, withIntermediateDirectories: true)
        for (path, spec) in specs {
            let window = only ?? PhotoList.window(spec)
            var photos: [PhotoInfo] = []
            if allowed {
                photos = await Task.detached(priority: .userInitiated) {
                    PhotoLibrary.items(from: window.lowerBound, to: window.upperBound)
                }.value
            }
            try? PhotoList.csv(photos).write(to: url(forArg: path), atomically: true, encoding: .utf8)
        }
        return allowed ? nil : "Waytrace can't see your photos (Settings › Privacy & Security › Photos), so this run doesn't use them."
    }

    /// Makes the photo lists a run reads, then starts it: every run that can have --photos
    /// starts here. The job is nil if one is already running; the note is about the photos.
    func start(_ argv: [String], rows: [[String: String]] = [], photosIn window: ClosedRange<Date>? = nil, label: String,
               automatic: Bool = false, quiet: RoadJob.Quiet = .no, onFinish: (@MainActor (RoadJob) -> Void)? = nil) async -> (job: RoadJob?, note: String?) {
        if isRunning { return (nil, nil) }
        let note = await preparePhotoLists(argv: argv, rows: rows, window: window, ask: !automatic)
        let job = run(argv, label: label, automatic: automatic, onFinish: onFinish)
        job?.quiet = quiet
        return (job, note)
    }

    /// Start a run. Returns the job, or nil if one is already running. `automatic` runs (the
    /// daily road map) always notify when they finish; others only if you've left the app.
    @discardableResult
    func run(_ argv: [String], label: String, automatic: Bool = false,
             onFinish: (@MainActor (RoadJob) -> Void)? = nil) -> RoadJob? {
        if isRunning { return nil }
        let (argv, missing) = PhotoList.withoutMissing(argv) { FileManager.default.fileExists(atPath: url(forArg: $0).path) }
        let job = RoadJob(label: label, argv: argv)
        if missing > 0 {
            let text = "  Note: the list of your photos couldn't be made, so this run doesn't use them."
            job.lines = [LogLine(id: 0, text: text, kind: LogLine.classify(text))]
        }
        current = job
        RunLogs.shared.begin(job)
        self.onFinish = onFinish
        self.automatic = automatic

        let http = HTTPClient()
        let engine = RoadToKML(services: .live(http: http), outputDirectory: outputDirectory, mirrorStatsPath: statsURL)
        engine.overpassURL = overpassURL.trimmingCharacters(in: .whitespaces)
        engine.flightAwareKey = FlightKey.load()
        http.isCancelled = { [weak engine] in engine?.cancelled ?? true }
        let pending = self.pending
        pending.reset()
        engine.log = RunLog(onLine: { line in
            if pending.add(line) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    MainActor.assumeIsolated { RoadJobs.shared.flush(into: job) }
                }
            }
        })
        self.engine = engine
        // Keep running when you switch apps: location updates (GPS off) keep the app alive.
        // Without location access, iOS's ~30 s of background time is all there is, and the
        // run is cancelled cleanly when it runs out.
        RunKeepAlive.shared.start()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Road to KML") {
            MainActor.assumeIsolated {
                let jobs = RoadJobs.shared
                if !RunKeepAlive.shared.isActive { jobs.cancel() }
                if jobs.backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(jobs.backgroundTask)
                    jobs.backgroundTask = .invalid
                }
            }
        }
        pacer.inBackground = UIApplication.shared.applicationState == .background
        let threadPacer = pacer
        let outDir = outputDirectory

        let thread = Thread {
            threadPacer.attachToCurrentThread()
            defer { threadPacer.detach() }
            let result = engine.run(argv)
            var surface = MapSurface(geometry: engine.lastSurface, pins: engine.lastPins)
            if let line = engine.lastLineOutput {
                let u = line.hasPrefix("/") ? URL(fileURLWithPath: line) : outDir.appendingPathComponent(line)
                if let data = try? Data(contentsOf: u), let s = try? MapSurface(kml: data) { surface.merge(s) }
            }
            let outputs = engine.outputs, flights = engine.flightOutputs
            let choices = engine.flightChoices, troubles = engine.flightTroubles, missing = engine.missing
            if surface.isEmpty {                         // only flights: show those
                for f in flights {
                    if let data = try? Data(contentsOf: outDir.appendingPathComponent(f)), let s = try? MapSurface(kml: data) { surface.merge(s) }
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    (job.flights, job.flightChoices, job.flightTroubles) = (flights, choices, troubles)
                    job.missing = missing
                    RoadJobs.shared.finish(job, result, surface, outputs)
                }
            }
        }
        thread.stackSize = 16 << 20
        thread.qualityOfService = automatic ? .utility : .userInitiated
        thread.start()
        return job
    }

    func cancel() { engine?.cancel() }

    private func flush(into job: RoadJob) {
        let new = pending.take()
        guard !new.isEmpty else { return }
        let start = job.lines.count
        job.lines += new.enumerated().map { LogLine(id: start + $0.offset, text: $0.element, kind: LogLine.classify($0.element)) }
    }

    private func finish(_ job: RoadJob, _ result: RunResult, _ surface: MapSurface, _ outputs: [String]) {
        flush(into: job)
        job.ended = Date()
        job.status = result.code == 0 ? .done : result.code == -1 ? .cancelled : .failed
        job.errorLine = result.error
        job.outputs = outputs.map { url(forArg: $0) }
        job.surface = surface
        engine = nil
        RunLogs.shared.end(job)
        refreshFiles()
        FlightReminders.shared.update(from: job)
        let task = backgroundTask
        backgroundTask = .invalid
        let callback = onFinish, wasAutomatic = automatic
        onFinish = nil
        automatic = false
        Notifier.shared.runFinished(job, automatic: wasAutomatic)
        if !job.outputs.isEmpty { Backup.shared.backUp(reason: "Road to KML run") }
        callback?(job)
        // The daily map may be waiting for this run to end.
        if callback == nil { DailyRoads.shared.kick() }
        // Only now let the app sleep: a next day's map may have just started (or be getting ready
        // to), and the keep-alive can't be restarted from the background.
        letSleep()
        if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
    }

    /// Lets the app sleep again unless a run is going or about to start.
    func letSleep() {
        if !isRunning && !DailyRoads.shared.isStarting { RunKeepAlive.shared.stop() }
    }

    func refreshFiles() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: outputDirectory, includingPropertiesForKeys: keys)) ?? []
        files = urls.filter { $0.pathExtension.lowercased() == "kml" }.map { u in
            let v = try? u.resourceValues(forKeys: Set(keys))
            return OutputFile(url: u, size: v?.fileSize ?? 0, modified: v?.contentModificationDate ?? .distantPast)
        }.sorted { $0.modified > $1.modified }
    }

    func delete(_ file: OutputFile) {
        try? FileManager.default.removeItem(at: file.url)
        refreshFiles()
    }

    var mirrorReport: String? { MirrorStats(path: statsURL).reportText }

    /// Is this a usable Overpass server address? (road_to_kml_ui.py's check)
    static func validOverpassURL(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return true }
        guard let u = URL(string: t), let scheme = u.scheme?.lowercased(), ["http", "https"].contains(scheme), u.host != nil else { return false }
        return true
    }
}

/// Log lines waiting to be shown (written from the engine's thread).
final class PendingLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var scheduled = false

    func reset() { lock.lock(); lines = []; scheduled = false; lock.unlock() }

    /// Add a line; true if the caller should schedule a flush.
    func add(_ line: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
        if scheduled { return false }
        scheduled = true
        return true
    }

    func take() -> [String] {
        lock.lock(); defer { lock.unlock() }
        let out = lines
        lines = []
        scheduled = false
        return out
    }
}
