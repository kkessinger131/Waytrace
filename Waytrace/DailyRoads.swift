import Foundation
import RoadKit
import Combine
import Network
import UIKit

/// The automatic road map: after a recording stops (and at midnight, when a recording rolls
/// over to a new day), each day it covers is run through Road to KML with the GPS history
/// settings from the Roads tab, one file per recording per day, named after the recording:
/// Road KML/roads_2026-11-08_09-12-44.kml. A file name is never reused: not one on the phone,
/// not one in the backup folder (even if it's gone from the phone), not one another waiting
/// map has taken. If the preferred name is taken, _2, _3… is added, so a second recording on
/// the same day can never overwrite the first one's map. There's no running map of
/// everywhere; that stays in QGIS. With Find my flights on, a flight taken that day is saved as
/// its own KML too, on the day it landed.
///
/// Runs wait while a Road to KML run is already going. While a recording runs in the
/// background, maps wait until you next open the app, so the heavy work never competes with
/// the recording. When the map servers are busy, a map that failed or has parts missing is
/// tried again after 30 minutes, 2 hours, 6 hours and then once a day until it's complete; a
/// more complete one takes the place of the map's own incomplete one. A run that fails for
/// another reason is tried three times.
///
/// After an update, the maps of earlier recordings can be made again (UpdateAsk): one map for
/// each whole recording, beside the old one, from the recording on the phone or else its KML in
/// the backup. Those wait for Wi-Fi, and in the background, while a recording is going, for the
/// charger and the GPS to be resting.
@MainActor
final class DailyRoads: ObservableObject {
    static let shared = DailyRoads()

    @Published private(set) var plan: DailyPlan
    @Published private(set) var lastResult: String?
    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: Key.enabled) }
    }

    private var retryTimer: Timer?
    private var runningID: String?
    private var lastTick = Date.distantPast
    private let network = NetworkWatch()
    /// A map is being made, or about to be.
    var isStarting: Bool { runningID != nil }

    private enum Key {
        static let plan = "daily.plan"
        static let enabled = "daily.enabled"
        static let result = "daily.result"
    }

    private init() {
        let d = UserDefaults.standard
        plan = d.data(forKey: Key.plan).flatMap { try? JSONDecoder().decode(DailyPlan.self, from: $0) } ?? DailyPlan()
        enabled = d.object(forKey: Key.enabled) as? Bool ?? true
        lastResult = d.string(forKey: Key.result)
        network.onChange = { DailyRoads.shared.tick(now: true) }
    }

    /// Queue a finished recording's days (its name is its file name without .csv).
    func enqueue(recording: String, days: [String]) {
        guard enabled, !days.isEmpty else { return }
        plan.add(recording: recording, days: days)
        save()
        kick()
    }

    /// Start the next waiting map if now is a good time. Called after enqueueing, when the
    /// app comes to the front, and when any Road to KML run ends.
    func kick() {
        retryTimer?.invalidate()
        retryTimer = nil
        guard !plan.isEmpty, runningID == nil, !RoadJobs.shared.isRunning else { return }
        // Don't start heavy work in the background while a recording is running.
        let recorder = LocationRecorder.shared
        let behind = recorder.isRecording && UIApplication.shared.applicationState == .background
        let idle = recorder.restingSince != nil && [.charging, .full].contains(UIDevice.current.batteryState)
        if let entry = plan.next(now: Date(), daily: enabled && !behind, reruns: network.isFree && (!behind || idle)) {
            start(entry)
        } else if let at = plan.nextRetry(after: Date()) {
            retryTimer = Timer.scheduledTimer(withTimeInterval: max(5, at.timeIntervalSinceNow), repeats: false) { _ in
                MainActor.assumeIsolated { DailyRoads.shared.kick() }
            }
        }
    }

    /// Every few seconds while recording: reruns may be able to go on now (the phone was put on
    /// the charger, say).
    func tick(now: Bool = false) {
        guard plan.rerunsLeft > 0, now || Date().timeIntervalSince(lastTick) > 60 else { return }
        lastTick = Date()
        kick()
    }

    // MARK: - Rerunning earlier maps

    /// The recordings that have a road map: on this phone, or only as a KML in the backup.
    func mapped() -> [String] {
        let recorder = LocationRecorder.shared
        let names = Set(TrackStore.shared.sessions().map(\.name) + Backup.shared.recordingNames())
        let maps = DailyPlan.takenNames((try? FileManager.default.contentsOfDirectory(atPath: RoadJobs.shared.outputDirectory.path)) ?? [])
            .union(DailyPlan.takenNames(Backup.shared.roadKMLNames()))
        return Rerun.mapped(recordings: names, maps: maps, active: recorder.isRecording ? recorder.sessionName : nil)
    }

    func rerun(_ recordings: [String]) {
        plan.rerun(recordings)
        save()
        kick()
    }

    func stopReruns() {
        let mid = plan.entries.contains { $0.id == runningID && $0.isRerun }
        plan.stopReruns()
        save()
        if mid { RoadJobs.shared.cancel() }
    }

    /// One recording's points from `day`.
    private func points(of recording: String, on day: String) -> [TrackPoint] {
        let store = TrackStore.shared
        let url = store.tracksDirectory.appendingPathComponent(recording).appendingPathExtension("csv")
        return store.loadPoints(from: url).filter { DailyPlan.dayString($0.time) == day }
    }

    /// The recordings with points on `day` (those that started that day or up to two days
    /// before, in case one ran past midnight).
    private func recordings(on day: String) -> [String] {
        TrackStore.shared.sessions().filter { s in
            guard let start = s.startDate else { return true }
            let d = DailyPlan.dayString(start)
            return d <= day && d >= DailyPlan.dayString(Self.date(day).addingTimeInterval(-2 * 86400))
        }
        .map(\.name)
        .filter { !points(of: $0, on: day).isEmpty }
        .sorted()
    }

    /// The file this map writes. The name it was given on an earlier try is kept if it's
    /// still free (a failed run writes nothing); otherwise it gets one that no file on the
    /// phone, in the backup folder, or any other waiting map has.
    private func outputName(for entry: DailyPlan.Entry, recording: String) -> String {
        if entry.partial != nil, let own = entry.output { return own }     // its own incomplete map
        let dir = RoadJobs.shared.outputDirectory
        var taken = DailyPlan.takenNames((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        taken.formUnion(DailyPlan.takenNames(Backup.shared.roadKMLNames()))
        taken.formUnion(plan.reservedOutputs(except: entry.id))
        // Ask the file system too, in case the folder listing failed.
        let exists = { (name: String) in FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) }
        if let kept = entry.output, !taken.contains(kept.lowercased()), !exists(kept) { return kept }
        return DailyPlan.uniqueName(DailyPlan.preferredStem(day: entry.day, recording: recording), taken: taken, exists: exists)
    }

    private func start(_ entry: DailyPlan.Entry) {
        let jobs = RoadJobs.shared
        let day = entry.day
        guard let recording = entry.recording else {
            // Queued by an earlier version for the whole day: one map per recording instead.
            plan.split(entry.id, into: recordings(on: day))
            save()
            kick()
            return
        }
        runningID = entry.id
        Task {
            if !(await make(entry, recording)) {
                runningID = nil
                save()
                kick()
                RoadJobs.shared.letSleep()
            }
        }
    }

    /// The points to map, ready for --track.
    private struct Source {
        var file: URL
        var first: Date
        var last: Date
        /// All of the file, whatever the date.
        var whole = false
    }

    private func source(for entry: DailyPlan.Entry, _ recording: String, stem: String) async -> Source? {
        let jobs = RoadJobs.shared
        let store = TrackStore.shared
        let csv = store.tracksDirectory.appendingPathComponent(recording).appendingPathExtension("csv")
        var points: [TrackPoint]
        if !entry.isRerun {
            points = DailyPlan.points(on: entry.day, from: [self.points(of: recording, on: entry.day)])
        } else if FileManager.default.fileExists(atPath: csv.path) {
            points = await Task.detached(priority: .utility) { store.loadPoints(from: csv) }.value
        } else {
            // Only its KML is left, in the backup.
            let file = jobs.inputsDirectory.appendingPathComponent("rerun_\(stem).kml")
            guard let data = await Backup.shared.recordingKML(recording), let span = Rerun.span(ofKML: String(decoding: data, as: UTF8.self)),
                  (try? data.write(to: file, options: .atomic)) != nil else { return nil }
            return Source(file: file, first: span.lowerBound, last: span.upperBound, whole: true)
        }
        guard points.count >= 2 else { return nil }
        points.sort { $0.time < $1.time }
        let file = jobs.inputsDirectory.appendingPathComponent("daily_\(stem)_Records.json")
        guard let data = try? Exporter.records([ExportTrack(name: stem, points: points, seen: RecordingLog.load(for: csv).allSeen)]),
              (try? data.write(to: file, options: .atomic)) != nil else {
            note("\(stem): couldn't prepare the recording's points.")
            return nil
        }
        return Source(file: file, first: points[0].time, last: points[points.count - 1].time, whole: entry.isRerun)
    }

    /// Starts an entry's run. False if there's nothing to run (the entry is done with then), or
    /// another run got in first.
    private func make(_ entry: DailyPlan.Entry, _ recording: String) async -> Bool {
        let jobs = RoadJobs.shared
        let name = outputName(for: entry, recording: recording)
        plan.setOutput(name, for: entry.id)
        save()
        let stem = (name as NSString).deletingPathExtension
        guard let source = await source(for: entry, recording, stem: stem) else {
            done(entry, entry.isRerun ? .failed : nil)
            return false
        }
        var form = RoadFormStore.shared.track
        form.files = [jobs.argPath(source.file)]
        form.dateKind = source.whole ? .all : .day
        form.day = Self.date(entry.day)
        // A further try of an incomplete map is made to one side, to see if it's better.
        form.shape.output = entry.partial == nil ? name : "Inputs/\(name)"
        try? FileManager.default.removeItem(at: jobs.inputsDirectory.appendingPathComponent(name))
        form.line = false        // the recording's own KML is already its line
        form.recordings = false  // the recording is the file being mapped
        form.pickSomeTrips()
        var (argv, problems) = form.build()
        guard problems.isEmpty else {
            note("\(name): the GPS history settings in the Roads tab have a problem: \(problems[0].message)")
            done(entry, .failed)
            return false
        }
        if source.whole { argv = PhotoList.argv(argv, from: source.first, to: source.last) }
        // A flight that landed after midnight took off in the recording before.
        let before = form.flights ? jobs.beforeInput("daily_\(stem)", first: source.first) : nil
        if let before { argv += ["--before", jobs.argPath(before)] }
        let label = (entry.isRerun ? "Rerun: " : "Daily roads: ")
            + source.first.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
        // Photos taken that day add points to the trips they were taken on (--photos).
        let window = source.whole ? source.first.addingTimeInterval(-60)...source.last.addingTimeInterval(60) : nil
        let started = await jobs.start(argv, photosIn: window, label: label, automatic: true,
                                       quiet: entry.isRerun ? .always : entry.attempts > 0 ? .untilComplete : .no) { job in
            if let before { try? FileManager.default.removeItem(at: before) }
            DailyRoads.shared.finished(entry, name: name, job: job, input: source.file)
        }
        return started.job != nil
    }

    private func finished(_ entry: DailyPlan.Entry, name: String, job: RoadJob, input: URL) {
        runningID = nil
        let jobs = RoadJobs.shared
        let made = keepBest(job, name, partial: entry.partial)
        let servers = job.missing.any
        switch job.status {
        case .running:
            return
        case .cancelled:
            note("\(name): cancelled.")
            done(entry, .failed)
        case .done where servers, .failed where servers:
            let at = plan.failed(entry.id, servers: true, partial: job.status == .done && made ? job.missing.map : nil, now: Date())
            let what = job.missing.map == 0 ? "FlightAware couldn't be reached for a flight"
                : job.status == .done && made ? "saved, but some map data is missing" : "the map servers didn't answer"
            note("\(name): \(what)" + (at.map { "; will try again \($0.formatted(.relative(presentation: .named)))." } ?? ".") + flightNote(job))
            if at == nil { done(entry, .failed) }
        case .done:
            note((made ? "Saved \(name)." : "No roads to map that day.") + flightNote(job))
            done(entry, made ? .saved : .empty)
        case .failed where (job.errorLine ?? "").contains("No trips found"):
            // Nothing to map (only standing still, or only trip types switched off).
            note("\(name): no trips to map." + flightNote(job))
            done(entry, .empty)
        case .failed:
            if plan.failed(entry.id, now: Date()) != nil {
                note("\(name): failed (\(job.errorLine ?? "error")); will try again later.")
            } else {
                note("\(name): failed three times (\(job.errorLine ?? "error")). You can run it from the Roads tab.")
                done(entry, .failed)
            }
        }
        if !plan.entries.contains(where: { $0.id == entry.id }) || input.pathExtension == "kml" {
            try? FileManager.default.removeItem(at: input)
        }
        save()
        kick()
        jobs.letSleep()
    }

    /// The map a run made is in the Road KML folder now, or was already (`partial`: how much the
    /// one there is missing) and stays if the new one is no better. False if there's none.
    private func keepBest(_ job: RoadJob, _ name: String, partial: Int?) -> Bool {
        let jobs = RoadJobs.shared
        guard let new = job.outputs.first(where: { $0.lastPathComponent == name }) else { return false }
        guard let partial else { return true }
        let old = jobs.outputDirectory.appendingPathComponent(name)
        let fm = FileManager.default
        if job.missing.map < partial || !fm.fileExists(atPath: old.path) {
            try? fm.removeItem(at: old)
            guard (try? fm.moveItem(at: new, to: old)) != nil else { return false }
            job.outputs = job.outputs.map { $0 == new ? old : $0 }
            Backup.shared.backUp(reason: "road map completed")
        } else {
            try? fm.removeItem(at: new)
            job.outputs.removeAll { $0 == new }
        }
        jobs.refreshFiles()
        return true
    }

    /// An entry is finished with. When it was the last of the reruns, says how they went.
    private func done(_ entry: DailyPlan.Entry, _ result: DailyPlan.RerunResult?) {
        plan.finished(entry.id)
        if entry.isRerun, let result, let summary = plan.reran(result) {
            note(summary)
            Notifier.shared.rerunsFinished(summary)
        }
    }

    /// " Flight saved: IAH-DCA UAL2311 20250604.", and why any others weren't.
    private func flightNote(_ job: RoadJob) -> String {
        let saved = job.flights.map { ($0 as NSString).deletingPathExtension }
        return (saved.isEmpty ? "" : " Flight saved: \(saved.joined(separator: ", ")).")
            + (job.flightTroubles.isEmpty ? "" : " " + FlightTrouble.words(job.flightTroubles))
    }

    private func note(_ s: String) {
        lastResult = s
        UserDefaults.standard.set(s, forKey: Key.result)
    }

    private func save() {
        if let d = try? JSONEncoder().encode(plan) { UserDefaults.standard.set(d, forKey: Key.plan) }
    }

    /// Noon on that day, in the phone's time zone.
    static func date(_ day: String) -> Date {
        let p = day.split(separator: "-").compactMap { Int($0) }
        var c = DateComponents()
        c.year = p.first; c.month = p.count > 1 ? p[1] : 1; c.day = p.count > 2 ? p[2] : 1; c.hour = 12
        return Calendar.current.date(from: c) ?? Date()
    }
}

/// Is the phone on a network where downloading a lot is fine (Wi-Fi, not a hotspot or Low Data Mode)?
@MainActor
final class NetworkWatch {
    private let monitor = NWPathMonitor()
    private(set) var isFree = false
    var onChange: (@MainActor () -> Void)?

    init() {
        monitor.pathUpdateHandler = { path in
            let free = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            MainActor.assumeIsolated { self.update(free) }
        }
        monitor.start(queue: .main)
    }

    private func update(_ free: Bool) {
        guard free != isFree else { return }
        isFree = free
        onChange?()
    }
}
