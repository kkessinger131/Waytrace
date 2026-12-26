import Foundation

/// The log of a Road to KML run, kept as a text file in Road KML/Logs:
/// "2026-12-26 10.41.05 GPS history.txt". It's written when the run starts and again when it
/// ends, so a run that was cut off (Waytrace closed) has one too, and says so.
struct RunLogFile: Equatable, Identifiable, Sendable {
    var label: String
    var started: Date
    var status: String
    var id: String { name }
    var name: String { "\(Self.stamp().string(from: started)) \(Self.safe(label)).txt" }

    /// The most logs kept; the oldest go first.
    static let most = 200
    static let running = "didn't finish: Waytrace closed during the run"

    func text(command: String, lines: [String], ended: Date? = nil) -> String {
        var head = [label, "Status: \(status)", "Command: \(command)"]
        if let ended { head.append("Took: \(Int(ended.timeIntervalSince(started).rounded())) s") }
        return (head + [""] + lines).joined(separator: "\n") + "\n"
    }

    init(label: String, started: Date, status: String = RunLogFile.running) {
        (self.label, self.started, self.status) = (label, started, status)
    }

    /// Reads one back from its name and its first lines.
    init?(name: String, text: String) {
        guard name.hasSuffix(".txt"), let date = Self.stamp().date(from: String(name.prefix(19))) else { return nil }
        let head = text.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
        guard head.count >= 2, head[1].hasPrefix("Status: ") else { return nil }
        self.init(label: String(head[0]), started: date, status: String(head[1].dropFirst(8)))
    }

    /// The log itself, without the lines at the top.
    static func lines(of text: String) -> [String] {
        let all = text.components(separatedBy: "\n")
        guard let blank = all.firstIndex(of: "") else { return all }
        return Array(all[(blank + 1)...].dropLast(all.last == "" ? 1 : 0))
    }

    /// The names to delete so that `most` are left.
    static func old(_ names: [String], most: Int = RunLogFile.most) -> [String] {
        Array(names.filter { $0.hasSuffix(".txt") && stamp().date(from: String($0.prefix(19))) != nil }.sorted().dropLast(most))
    }

    private static func safe(_ s: String) -> String {
        let t = String(s.map { $0.isLetter || $0.isNumber || "-_ ,.".contains($0) ? $0 : " " })
        return String(t.split(separator: " ").joined(separator: " ").prefix(60)).trimmingCharacters(in: .whitespaces)
    }

    private static func stamp() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }
}
