import Foundation
import Combine

/// Copies recordings' KML and road maps into a folder you pick once, normally in iCloud Drive,
/// so they're safe if the phone is lost or the app has to be deleted.
///
///   <folder>/Recordings/2026-11-08_09-12-44.kml   each recording's line, points and photos
///   <folder>/Road KML/roads_2026-11-08_09-12-44.kml   every KML Road to KML made
///
/// Only KML files are copied: a recording's CSV and log stay on the phone (its KML holds every
/// point). Copies are made when a recording's KML is written (at STOP), after each Road to
/// KML run, and with "Back up now". The recording in progress is copied too, as a KML of what
/// it has so far (see LiveBackup); the finished KML replaces it at STOP. A file is only
/// copied when it has changed. Nothing is ever deleted from the backup folder: deleting a
/// recording on the phone leaves its copy.
/// The folder is remembered with a bookmark, which is how an app keeps access to a folder
/// outside its own; a free Apple ID can't use iCloud's own app storage, but this works.
@MainActor
final class Backup: ObservableObject {
    static let shared = Backup()

    @Published private(set) var folderName: String?
    @Published private(set) var lastBackup: Date?
    @Published private(set) var lastResult: String?
    @Published private(set) var working = false

    private var again = false
    /// Says so when backups keep failing.
    private var watch: BackupWatch

    private enum Key {
        static let watch = "backup.watch"
        static let bookmark = "backup.bookmark"
        static let name = "backup.name"
        static let last = "backup.last"
        static let result = "backup.result"
    }

    private init() {
        let d = UserDefaults.standard
        watch = d.data(forKey: Key.watch).flatMap { try? JSONDecoder().decode(BackupWatch.self, from: $0) } ?? BackupWatch()
        // A folder that can't be reached right now is still the one to back up to, so trying to
        // says what's wrong instead of doing nothing.
        if d.data(forKey: Key.bookmark) != nil {
            folderName = resolve()?.lastPathComponent ?? d.string(forKey: Key.name) ?? "the backup folder"
            d.set(folderName, forKey: Key.name)
        }
        let t = d.double(forKey: Key.last)
        lastBackup = t > 0 ? Date(timeIntervalSince1970: t) : nil
        lastResult = d.string(forKey: Key.result)
    }

    var isSet: Bool { folderName != nil }

    /// Remember a folder picked in the Files picker.
    func setFolder(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: Key.bookmark)
            folderName = url.lastPathComponent
            UserDefaults.standard.set(url.lastPathComponent, forKey: Key.name)
            noteResult(ok: true)
            backUp(reason: "folder chosen")
        } catch {
            note("Couldn't keep access to that folder: \(error.localizedDescription)")
        }
    }

    func forgetFolder() {
        UserDefaults.standard.removeObject(forKey: Key.bookmark)
        folderName = nil
        noteResult(ok: true)
    }

    /// Keeps track of how backups go, and sends a notification when they've been failing for a
    /// day, or at once when only you can put it right.
    private func noteResult(ok: Bool, urgent: Bool = false) {
        if watch.result(ok: ok, urgent: urgent, now: Date()) { Notifier.shared.backupFailing(lastResult ?? "") }
        if let d = try? JSONEncoder().encode(watch) { UserDefaults.standard.set(d, forKey: Key.watch) }
    }

    /// `inProgress`: the recording being made, to copy what it has so far. Returns whether a
    /// backup started (one that's asked for while another runs follows it, except for the
    /// recording in progress, which asks again soon).
    @discardableResult
    func backUp(reason: String, inProgress: URL? = nil) -> Bool {
        guard isSet else { return false }
        if working {
            if inProgress == nil { again = true }
            return false
        }
        guard let folder = resolve() else {
            note("Lost access to the backup folder. Choose it again in Settings.")
            noteResult(ok: false, urgent: true)
            return false
        }
        working = true
        let tracks = TrackStore.shared.tracksDirectory
        let sources: [(URL, String)] = [(tracks, "Recordings"),
                                         (RoadJobs.shared.outputDirectory, "Road KML")]
        // Backing up by hand also makes the KML for finished recordings that don't have one
        // (made before this was added, or the app was closed before it was written), or whose
        // KML is older than the recording.
        let byHand = reason == "by hand" || reason == "folder chosen"
        let recording = LocationRecorder.shared.currentRecording
        let missing = byHand ? RecordingKML.missing(in: tracks, except: recording) : []
        let live = inProgress ?? (byHand ? recording : nil)
        Task.detached(priority: .utility) {
            if !missing.isEmpty || live != nil {
                let photos = await RecordingKML.canSeePhotos(ask: false)
                for csv in missing { RecordingKML.make(csv, photos: photos) }
                if let live { await RecordingKML.makeInProgress(live, photos: photos) }
            }
            let result = Backup.copyChanged(sources, into: folder)
            await MainActor.run {
                let b = Backup.shared
                b.working = false
                b.lastBackup = Date()
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Key.last)
                b.note(result.text)
                b.noteResult(ok: result.ok, urgent: result.waiting > 0)
                if b.again { b.again = false; b.backUp(reason: reason) }
            }
        }
        return true
    }

    /// The file names in the backup's Road KML folder (including files iCloud keeps only in
    /// the cloud, listed as ".name.icloud"), so a new road map never takes the name of one
    /// that's there and the backup copy is never replaced, even if it's gone from the phone.
    func roadKMLNames() -> [String] { names(in: "Road KML") }

    /// The recordings that have a KML in the backup's Recordings folder (names without .kml).
    func recordingNames() -> [String] {
        // As they're spelled: iCloud's ".name.kml.icloud" stands for name.kml.
        names(in: "Recordings").map { $0.hasPrefix(".") && $0.hasSuffix(".icloud") ? String($0.dropFirst().dropLast(7)) : $0 }
            .filter { $0.lowercased().hasSuffix(".kml") }.map { String($0.dropLast(4)) }
    }

    private func names(in sub: String) -> [String] {
        guard isSet, let folder = resolve() else { return [] }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let dir = folder.appendingPathComponent(sub, isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    /// A recording's KML from the backup (downloaded from iCloud if it isn't on this phone), or
    /// nil if it can't be read.
    func recordingKML(_ name: String) async -> Data? {
        guard isSet, let folder = resolve() else { return nil }
        return await Task.detached(priority: .utility) {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            var data: Data?, error: NSError?
            NSFileCoordinator().coordinate(readingItemAt: folder.appendingPathComponent("Recordings/\(name).kml"), options: [], error: &error) {
                data = try? Data(contentsOf: $0)
            }
            return data
        }.value
    }

    /// What "Delete backed-up recordings" would do: the recordings that can go (see Cleanup),
    /// and the names of older ones whose files aren't confirmed in the backup yet. nil if
    /// there's no backup folder or it can't be reached.
    func cleanupPlan(now: Date = Date()) -> (delete: [TrackSession], notBackedUp: [String])? {
        guard isSet, let folder = resolve() else { return nil }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let dir = folder.appendingPathComponent("Recordings", isDirectory: true)
        guard fm.fileExists(atPath: dir.path) else { return ([], []) }
        let keys: [URLResourceKey] = [.fileSizeKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemDownloadingStatusKey]
        var backup: [String: Cleanup.Backed] = [:]
        for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [] {
            let v = try? url.resourceValues(forKeys: Set(keys))
            let b = Cleanup.backed(name: url.lastPathComponent, size: v?.fileSize,
                                   notDownloaded: v?.ubiquitousItemDownloadingStatus == .notDownloaded,
                                   uploaded: v?.ubiquitousItemIsUploaded)
            backup[b.key] = b.value
        }
        let store = TrackStore.shared
        let recorder = LocationRecorder.shared
        let active = recorder.isRecording ? recorder.sessionName : nil
        var delete: [TrackSession] = [], missing: [String] = []
        for s in store.sessions() {
            let modified = (try? s.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let kml = try? RecordingKML.url(for: s.url).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            // A KML older than the recording may not hold all of it.
            let current = kml?.contentModificationDate.map { k in modified.map { k >= $0 } ?? true } ?? false
            let ended = store.loadPoints(from: s.url).last?.time ?? modified ?? now
            let local = Cleanup.Local(name: s.name, ended: ended, kmlSize: current ? kml?.fileSize : nil)
            switch Cleanup.check(local, backup: backup, active: active, now: now) {
            case .delete: delete.append(s)
            case .notBackedUp: missing.append(s.name)
            case .tooNew, .recording: break
            }
        }
        return (delete, missing)
    }

    /// Deletes those recordings (CSV, KML and log) from the phone; their KML in the backup stays.
    func deleteBackedUp(_ sessions: [TrackSession]) {
        var n = 0
        for s in sessions where (try? TrackStore.shared.delete(s)) != nil { n += 1 }
        LocationRecorder.shared.libraryChanged()
        note("Deleted \(n) backed-up recording(s) from this iPhone; their KML in \(folderName ?? "the backup folder") stays.")
    }

    private func note(_ s: String) {
        lastResult = s
        UserDefaults.standard.set(s, forKey: Key.result)
    }

    private func resolve() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: Key.bookmark) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return nil
        }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Key.bookmark)
        }
        return url
    }

    struct CopyResult: Sendable {
        var text: String
        var ok: Bool
        /// Files that have been waiting for over a day to reach iCloud (often because it's full).
        var waiting = 0
    }

    /// Copies new and changed .kml files. Runs off the main thread.
    nonisolated static func copyChanged(_ sources: [(URL, String)], into folder: URL) -> CopyResult {
        let fm = FileManager.default
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        var copied = 0, failed = 0
        var firstError: String?
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        for (dir, name) in sources {
            let dest = folder.appendingPathComponent(name, isDirectory: true)
            let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [])
                .filter { Cleanup.isBackedUp($0.lastPathComponent) }
            guard !files.isEmpty else { continue }
            let coordinator = NSFileCoordinator()
            var coordError: NSError?
            coordinator.coordinate(writingItemAt: dest, options: [], error: &coordError) { dest in
                try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
            }
            for src in files {
                let target = dest.appendingPathComponent(src.lastPathComponent)
                let s = try? src.resourceValues(forKeys: Set(keys))
                let t = try? target.resourceValues(forKeys: Set(keys))
                if let t, t.fileSize == s?.fileSize,
                   let tm = t.contentModificationDate, let sm = s?.contentModificationDate, tm >= sm { continue }
                var err: NSError?
                var ok = false
                coordinator.coordinate(writingItemAt: target, options: .forReplacing, error: &err) { target in
                    do {
                        let data = try Data(contentsOf: src)
                        try data.write(to: target, options: .atomic)
                        ok = true
                    } catch {
                        if firstError == nil { firstError = error.localizedDescription }
                    }
                }
                if let err, firstError == nil { firstError = err.localizedDescription }
                if ok { copied += 1 } else { failed += 1 }
            }
            if let coordError, firstError == nil { firstError = coordError.localizedDescription }
        }
        let when = Date().formatted(date: .omitted, time: .shortened)
        if failed > 0 {
            return CopyResult(text: "\(when): \(failed) file(s) couldn't be copied (\(firstError ?? "unknown error")).", ok: false)
        }
        let done = copied == 0 ? "\(when): everything already backed up." : "\(when): copied \(copied) file(s)."
        let late = notUploaded(sources.map { folder.appendingPathComponent($0.1, isDirectory: true) })
        if late.count > 0 {
            return CopyResult(text: done + " But \(late.count) file(s) still haven't reached iCloud after a day (\(late.why ?? "is iCloud storage full?")).",
                              ok: false, waiting: late.count)
        }
        return CopyResult(text: done, ok: true)
    }

    /// The files in these folders that were copied over a day ago and that iCloud still hasn't taken.
    private nonisolated static func notUploaded(_ folders: [URL]) -> (count: Int, why: String?) {
        let keys: Set<URLResourceKey> = [.ubiquitousItemIsUploadedKey, .ubiquitousItemUploadingErrorKey, .contentModificationDateKey]
        var count = 0, why: String?
        for dir in folders {
            for url in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? [] {
                guard let v = try? url.resourceValues(forKeys: keys), v.ubiquitousItemIsUploaded == false,
                      let copied = v.contentModificationDate, Date().timeIntervalSince(copied) > 86400 else { continue }
                count += 1
                why = why ?? v.ubiquitousItemUploadingError?.localizedDescription
            }
        }
        return (count, why)
    }
}
