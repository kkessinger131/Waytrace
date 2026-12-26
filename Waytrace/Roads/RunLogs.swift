import Foundation
import Combine

/// The logs of recent Road to KML runs, kept in Road KML/Logs on the phone (not backed up).
@MainActor
final class RunLogs: ObservableObject {
    static let shared = RunLogs()

    /// Newest first.
    @Published private(set) var all: [RunLogFile] = []
    private let folder: URL

    private init() {
        folder = RoadJobs.shared.outputDirectory.appendingPathComponent("Logs", isDirectory: true)
    }

    /// A run starts: its log says it didn't finish until it does.
    func begin(_ job: RoadJob) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        write(RunLogFile(label: job.label, started: job.started), job)
    }

    func end(_ job: RoadJob) {
        write(RunLogFile(label: job.label, started: job.started, status: job.statusWords), job)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for n in RunLogFile.old(names) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(n)) }
    }

    private func write(_ log: RunLogFile, _ job: RoadJob) {
        let text = log.text(command: "road_to_kml.py " + job.argv.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " "),
                            lines: job.lines.map(\.text), ended: job.ended)
        try? Data(text.utf8).write(to: folder.appendingPathComponent(log.name), options: .atomic)
    }

    /// Reads the list again.
    func load() async {
        let folder = self.folder
        // A run that's going has a log too, but it's under Last run.
        let going = RoadJobs.shared.isRunning ? RoadJobs.shared.current.map { RunLogFile(label: $0.label, started: $0.started).name } : nil
        all = await Task.detached(priority: .userInitiated) {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted(by: >).compactMap { n in
                n == going ? nil : (try? String(contentsOf: folder.appendingPathComponent(n), encoding: .utf8)).flatMap { RunLogFile(name: n, text: $0) }
            }
        }.value
    }

    func lines(of log: RunLogFile) -> [LogLine] {
        let text = (try? String(contentsOf: folder.appendingPathComponent(log.name), encoding: .utf8)) ?? ""
        return RunLogFile.lines(of: text).enumerated().map { LogLine(id: $0.offset, text: $0.element, kind: LogLine.classify($0.element)) }
    }
}
