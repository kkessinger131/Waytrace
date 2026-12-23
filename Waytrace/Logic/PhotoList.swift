import Foundation

/// The photo list a GPS history run reads (road_to_kml.py --photos): each photo or video's
/// file name, time and place from the library, for the run's dates. Waytrace writes it into
/// Road KML › Inputs just before the run (Inputs isn't backed up).
enum PhotoList {
    static let columns = ["name", "time", "latitude", "longitude", "accuracy_m", "altitude_m", "video"]
    static let prefix = "Inputs/photos_"

    /// The --photos path for a --date value: Inputs/photos_2026-10-30.csv,
    /// Inputs/photos_2026-10-01_to_2026-10-31.csv, Inputs/photos_all.csv.
    static func argPath(_ dateSpec: String) -> String {
        let safe = dateSpec.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "..", with: "_to_")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return prefix + (safe.isEmpty ? "all" : safe) + ".csv"
    }

    /// The --date value a photo list path was made for, or nil if it isn't one of ours.
    static func dateSpec(of path: String) -> String? {
        guard path.hasPrefix(prefix), path.hasSuffix(".csv") else { return nil }
        let s = String(path.dropFirst(prefix.count).dropLast(4)).replacingOccurrences(of: "_to_", with: "..")
        return s.isEmpty ? nil : s
    }

    /// The span to fetch photos for: the dates, with a day to spare either side for time
    /// zones (the run itself keeps only what fits the dates and trips).
    static func window(_ dateSpec: String, calendar: Calendar = .current) -> ClosedRange<Date> {
        let all = Date.distantPast...Date.distantFuture
        let s = dateSpec.trimmingCharacters(in: .whitespaces).lowercased()
        if s.isEmpty || s == "all" { return all }
        func day(_ text: String, end: Bool) -> Date? {
            let p = text.split(separator: "-").compactMap { Int($0) }
            guard p.count >= 2, let start = calendar.date(from: DateComponents(year: p[0], month: p[1], day: p.count > 2 ? p[2] : 1)) else {
                return nil
            }
            guard end else { return start }
            return calendar.date(byAdding: p.count > 2 ? .day : .month, value: 1, to: start)
        }
        let parts = s.components(separatedBy: "..")
        let first = parts[0].isEmpty ? Date.distantPast : day(parts[0], end: false)
        let last = (parts.count > 1 ? parts[1] : parts[0]).isEmpty ? Date.distantFuture : day(parts.count > 1 ? parts[1] : parts[0], end: true)
        guard let a = first, let b = last, a <= b else { return all }
        let lo = a == .distantPast ? a : a.addingTimeInterval(-86400)
        let hi = b == .distantFuture ? b : b.addingTimeInterval(86400)
        return lo...hi
    }

    /// A command line for one recording (--date all) with its photo list named for the
    /// recording's own days instead: Inputs/photos_2026-10-30.csv, not photos_all.csv.
    static func argv(_ argv: [String], from first: Date, to last: Date, calendar: Calendar = .current) -> [String] {
        func day(_ d: Date) -> String {
            let c = calendar.dateComponents([.year, .month, .day], from: d)
            return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
        }
        let a = day(min(first, last)), b = day(max(first, last))
        return argv.map { $0 == argPath("all") ? argPath(a == b ? a : "\(a)..\(b)") : $0 }
    }

    /// The command line without the photo lists that couldn't be made (`exists` says which are
    /// there): photos only help, so a missing list never stops a map. Other --photos files are
    /// left for the run to complain about.
    static func withoutMissing(_ argv: [String], exists: (String) -> Bool) -> (argv: [String], missing: Int) {
        var out: [String] = [], missing = 0, i = 0
        while i < argv.count {
            guard argv[i] == "--photos" else { out.append(argv[i]); i += 1; continue }
            var paths: [String] = []
            i += 1
            while i < argv.count && !argv[i].hasPrefix("--") { paths.append(argv[i]); i += 1 }
            let keep = paths.filter { dateSpec(of: $0) == nil || exists($0) }
            missing += paths.count - keep.count
            if !keep.isEmpty || paths.isEmpty { out += ["--photos"] + keep }
        }
        return (out, missing)
    }

    /// CSV text: the file name without its extension (IMG_1234), the time in UTC (the run
    /// shows it in the local time of the nearest point), and the place where there is one.
    static func csv(_ photos: [PhotoInfo]) -> String {
        var out = columns.joined(separator: ",") + "\n"
        func field(_ s: String) -> String {
            s.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }
        for p in photos {
            let name = (p.fileName as NSString).deletingPathExtension
            var row = [field(name.isEmpty ? (p.isVideo ? "Video" : "Photo") : name), TimeFormats.utc.format(p.taken)]
            if let lat = p.latitude, let lon = p.longitude {
                row += [String(format: "%.7f", lat), String(format: "%.7f", lon)]
            } else {
                row += ["", ""]
            }
            row.append(p.accuracy.map { String(format: "%.1f", $0) } ?? "")
            row.append(p.altitude.map { String(format: "%.1f", $0) } ?? "")
            row.append(p.isVideo ? "1" : "0")
            out += row.joined(separator: ",") + "\n"
        }
        return out
    }
}
