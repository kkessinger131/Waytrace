import Foundation
import UIKit

/// The line KML of a finished recording, saved next to it as Tracks/<name>.kml so the backup
/// copies it into Recordings/ (the only file of a recording that's backed up). It's the same
/// file as Export › KML: the line, a marker per point, and the photos and videos taken during
/// the recording as points on the line. Written when a recording stops (or rolls over at
/// midnight) once its walking/driving labels are filled in, again whenever the labels are
/// filled in later or "Check for photos again" finds a change, and with "Back up now" for any
/// finished recording that doesn't have one yet.
///
/// While recording, `makeInProgress` writes the same file with what there is so far, for the
/// backup. It's dated just before the recording's CSV, so it always counts as out of date:
/// it never passes for the finished KML, which replaces it.
enum RecordingKML {
    static func url(for recording: URL) -> URL {
        recording.deletingPathExtension().appendingPathExtension("kml")
    }

    /// Recordings whose KML is being made right now (so a backup doesn't make an older one
    /// at the same time).
    @MainActor private static var busy: Set<URL> = []
    /// One KML is written at a time, so one of a recording in progress that's still being
    /// made at STOP can't replace the finished one.
    private static let writing = NSLock()

    /// Makes (or remakes) the KML for one finished recording. Asks for photo access only if
    /// the app is on screen; without it the KML has no photos.
    @MainActor
    @discardableResult
    static func write(for recording: URL) async -> Bool {
        busy.insert(recording)
        defer { busy.remove(recording) }
        let photos = await canSeePhotos(ask: UIApplication.shared.applicationState == .active)
        return await Task.detached(priority: .utility) { make(recording, photos: photos) }.value
    }

    /// Looks for the photos of a finished recording again (see PhotoCheck). Changes nothing yet.
    nonisolated static func checkPhotos(_ recording: URL) -> PhotoCheck {
        let points = TrackStore.shared.loadPoints(from: recording)
        let old = (try? Data(contentsOf: url(for: recording))).map { PhotoCheck.markers(inKML: String(decoding: $0, as: UTF8.self)) } ?? []
        guard let w = PhotoPlacer.window(points) else { return PhotoCheck(inKML: old, found: []) }
        let now = PhotoPlacer.place(PhotoLibrary.items(from: w.lowerBound, to: w.upperBound), on: points)
        return PhotoCheck(inKML: old, found: now.markers, unplaced: now.unplaced.count)
    }

    enum Remade { case same, saved, failed }

    /// Remakes the KML with exactly these photos, in the time zone it was made in before. That
    /// also brings one from an earlier version of the app up to date. `same`: nothing to change.
    @MainActor
    static func remake(for recording: URL, photos: [PhotoMarker]) async -> Remade {
        busy.insert(recording)
        defer { busy.remove(recording) }
        return await Task.detached(priority: .userInitiated) {
            writing.withLock {
                let old = (try? Data(contentsOf: url(for: recording))).map { String(decoding: $0, as: UTF8.self) }
                let points = TrackStore.shared.loadPoints(from: recording)
                guard !points.isEmpty else { return .failed }
                let new = text(points, of: recording, note: nil, markers: photos,
                               zone: old.flatMap(PhotoCheck.zone(ofKML:)) ?? .current)
                return new == old ? .same : save(new, of: recording) ? .saved : .failed
            }
        }.value
    }

    /// The finished recordings in `directory` that have no KML yet, or whose KML is older than
    /// the recording, leaving out `active` and any being made now.
    @MainActor
    static func missing(in directory: URL, except active: URL?) -> [URL] {
        let fm = FileManager.default
        let csvs = ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "csv" }
        return csvs.filter { csv in
            guard csv != active, !busy.contains(csv) else { return false }
            guard let kml = modified(url(for: csv)) else { return true }
            return modified(csv).map { kml < $0 } ?? false
        }
    }

    @MainActor
    static func canSeePhotos(ask: Bool) async -> Bool {
        var access = PhotoLibrary.currentAccess
        if access == nil, ask { access = await PhotoLibrary.requestAccess() }
        return access == .allowed || access == .limited
    }

    /// Off the main thread. False if the recording is empty or the file couldn't be written.
    @discardableResult
    nonisolated static func make(_ recording: URL, photos: Bool) -> Bool {
        writing.withLock {
            save(TrackStore.shared.loadPoints(from: recording), of: recording, note: nil, photos: photos)
        }
    }

    /// The KML of a recording that's still going, with what it has so far. False if there's
    /// nothing yet, it finished meanwhile, or the file couldn't be written.
    @discardableResult
    nonisolated static func makeInProgress(_ recording: URL, photos: Bool) async -> Bool {
        // The labels are normally filled in at STOP; if this copy is all that's left of the
        // recording, it should have them too.
        let points = await MotionAnnotator.annotate(TrackStore.shared.loadPoints(from: recording))
        guard let last = points.last?.time else { return false }
        return writing.withLock {
            let kml = url(for: recording)
            guard let csv = modified(recording) else { return false }
            if let k = modified(kml), k >= csv { return false }     // the finished one is there
            let note = "in progress, up to \(last.formatted(date: .omitted, time: .shortened))"
            guard save(points, of: recording, note: note, photos: photos) else { return false }
            do {
                try FileManager.default.setAttributes([.modificationDate: csv.addingTimeInterval(-1)], ofItemAtPath: kml.path)
                return true
            } catch {
                try? FileManager.default.removeItem(at: kml)        // could pass for the finished one
                return false
            }
        }
    }

    private nonisolated static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private nonisolated static func save(_ points: [TrackPoint], of recording: URL, note: String?, photos: Bool) -> Bool {
        var markers: [PhotoMarker] = []
        if photos, let w = PhotoPlacer.window(points) {
            markers = PhotoPlacer.place(PhotoLibrary.items(from: w.lowerBound, to: w.upperBound), on: points).markers
        }
        return !points.isEmpty && save(text(points, of: recording, note: note, markers: markers), of: recording)
    }

    private nonisolated static func text(_ points: [TrackPoint], of recording: URL, note: String?, markers: [PhotoMarker],
                                         zone: TimeZone = .current) -> String {
        let name = recording.deletingPathExtension().lastPathComponent
        let track = ExportTrack(name: name, points: points, gaps: RecordingLog.load(for: recording).gaps)
        return Exporter.kml([track], title: note.map { "\(name) (\($0))" } ?? name, photos: [markers], zone: zone)
    }

    private nonisolated static func save(_ text: String, of recording: URL) -> Bool {
        do {
            try Data(text.utf8).write(to: url(for: recording), options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
