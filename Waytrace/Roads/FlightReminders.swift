import Foundation
import Combine
import RoadKit

/// Flights that were found in a recording but couldn't be saved by themselves: listed in the
/// Roads tab under Flight, with one reminder while FlightAware still has them. The Record tab
/// asks about the ones only you can tell (see FlightAnswer.swift).
@MainActor
final class FlightReminders: ObservableObject {
    static let shared = FlightReminders()

    @Published private(set) var flights: UnsavedFlights
    private static let key = "flights.unsaved"
    /// The Record tab can be there before the phone's first unlock, when the settings look empty:
    /// the kept list must not be taken for empty then, and written over.
    private var loaded = false

    private init() {
        flights = UnsavedFlights()
        load()
    }

    private func load() {
        guard !loaded, FirstUnlock.happened else { return }
        loaded = true
        if let d = UserDefaults.standard.data(forKey: Self.key), let kept = try? JSONDecoder().decode(UnsavedFlights.self, from: d) { flights = kept }
    }

    /// After any run: adds the flights it couldn't save, and drops the ones there's a path for now.
    func update(from job: RoadJob) {
        apply(job.flightTroubles.filter { $0.kind != .tooOld }.map { t in
            UnsavedFlight(from: t.from, to: t.to, left: t.left, landed: t.landed, reason: t.reason,
                          canLookUp: [.noKey, .again, .cut].contains(t.kind),
                          choices: job.flightChoices.filter { $0.group == t.group }.map {
                              .init(ident: $0.ident, origin: $0.origin, dest: $0.dest, times: $0.times, argv: $0.argv)
                          },
                          kind: Self.kind(t.kind))
        })
    }

    private static func kind(_ k: FlightTrouble.Kind) -> UnsavedFlight.Kind {
        switch k {
        case .choose: return .pick
        case .connection: return .connection
        case .cut: return .cut
        case .noKey: return .key
        case .again: return .later
        case .failed, .tooOld: return .failed
        }
    }

    /// Opened again: some may be saved, or too old, by now.
    func refresh() {
        load()
        if !flights.all.isEmpty { apply([]) }
    }

    func dismiss(_ f: UnsavedFlight) {
        flights.dismiss(f.id, now: Date())
        save()
    }

    private func apply(_ found: [UnsavedFlight]) {
        load()
        guard loaded else { return }
        let before = flights
        guard !found.isEmpty || !before.all.isEmpty else { return }
        let files = Set(RoadJobs.shared.files.map(\.url.lastPathComponent) + Backup.shared.roadKMLNames())
        flights.update(found: found, files: files, now: Date())
        if flights != before { save() }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(flights) { UserDefaults.standard.set(d, forKey: Self.key) }
        Notifier.shared.remind(of: flights.all)
    }

    /// Looks a flight up again, from the recordings around it. Returns what to say if it can't.
    func lookUp(_ f: UnsavedFlight) -> String? {
        let jobs = RoadJobs.shared
        let store = TrackStore.shared
        let span = f.left.addingTimeInterval(-86400)...f.landed.addingTimeInterval(3 * 3600)
        let near = store.sessions().filter { s in
            s.startDate.map { $0 < span.upperBound.addingTimeInterval(86400) && $0 > span.lowerBound.addingTimeInterval(-2 * 86400) } ?? false
        }
        let points = DailyPlan.points(in: span, from: near.map { store.loadPoints(from: $0.url) })
        guard points.count >= 2 else { return "The recording of that flight isn't on this iPhone any more." }
        let seen = near.flatMap { RecordingLog.load(for: $0.url).allSeen }
        let input = jobs.inputsDirectory.appendingPathComponent("flight_Records.json")
        let line = jobs.inputsDirectory.appendingPathComponent("flight_line.kml")
        try? FileManager.default.removeItem(at: line)
        guard let data = try? Exporter.records([ExportTrack(name: "flight", points: points, seen: seen)]),
              (try? data.write(to: input, options: .atomic)) != nil else { return "Couldn't prepare the recording's points." }
        // A line needs no map downloads; it isn't kept.
        let argv = ["--track", jobs.argPath(input), "--date", "all", "--flights", "--line-only", "--output", jobs.argPath(line)]
        let job = jobs.run(argv, label: "Flight \(f.route)") { job in
            job.outputs.removeAll { $0.lastPathComponent == line.lastPathComponent }
            for u in [input, line] { try? FileManager.default.removeItem(at: u) }
        }
        return job == nil ? "A Road to KML run is already in progress." : nil
    }
}
