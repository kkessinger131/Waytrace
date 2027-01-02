import Foundation
import CoreLocation
import Combine
import UIKit

/// Owns the CLLocationManager and turns its stream of fixes into saved points.
///
/// How the sampling works
/// - Core Location runs with best accuracy and a small distance filter (5 m), so while you
///   stand still iOS stops waking the app; while you move it delivers roughly one fix a second.
/// - Every `interval` seconds (10 by default) the recorder makes one save attempt, using the
///   newest fix, or a slightly older one from the last 3 s if it is more accurate.
/// - In between, a fix whose direction of travel has turned 60° or more since the last saved
///   point is saved straight away (TurnDetector), so corners stay sharp.
/// - The attempt is dropped if the fix is within `minDistance` (10 m) of the previously saved
///   point, or if its accuracy is worse than `maxAccuracy`. With the drift guard on, a fix
///   must also have moved further than its own uncertainty.
/// - Saved points are appended to a CSV file immediately.
/// - When you stay in one place for a while, the GPS rests (StillnessDetector): Core Location
///   keeps running at cell-tower accuracy, which keeps the app alive exactly as before, and
///   the GPS comes back the moment the motion coprocessor, the step counter, a geofence or a
///   GPS check every 5 minutes says you're moving. Without a signal it only looks now and then.
@MainActor
final class LocationRecorder: NSObject, ObservableObject {
    static let shared = LocationRecorder()

    struct Stats: Equatable {
        var attempts = 0
        var saved = 0
        var skippedTooClose = 0
        var skippedPoorAccuracy = 0
        /// Extra points saved at sharp turns.
        var atTurns = 0
    }

    @Published private(set) var isRecording = false
    @Published private(set) var sessionName: String?
    @Published private(set) var sessionStart: Date?
    @Published private(set) var points: [TrackPoint] = []
    @Published private(set) var lastFix: CLLocation?
    @Published private(set) var stats = Stats()
    @Published private(set) var authorization: CLAuthorizationStatus = .notDetermined
    @Published private(set) var hasPreciseLocation = true
    /// Bumped whenever files on disk change, so lists can reload.
    @Published private(set) var libraryRevision = 0
    @Published var message: String?
    /// When the GPS started resting (nil while it's on).
    @Published private(set) var restingSince: Date?
    /// When the signal went (nil while there is one).
    @Published private(set) var lostSince: Date?
    /// The last rest or wake, for the status card ("GPS woke at 14:02: 12 steps").
    @Published private(set) var restNote: String?
    /// Shown after the recording picked up again from a gap ("Resumed at 14:31 after…").
    @Published private(set) var resumeNote: String?
    /// Gaps and GPS rests of the current recording (saved as <name>.log.json).
    private var log = RecordingLog()
    /// The recording whose latest gap still needs its first point after.
    private var gapAwaitingPoint: URL?
    /// The install's signing expiry, read once (a reinstall restarts the app anyway).
    private let launchExpiry = SigningInfo.current

    private let manager = CLLocationManager()
    private let store = TrackStore.shared
    private var policy = SamplingPolicy.defaults
    private var writer: CSVAppender?
    private var sessionURL: URL?
    /// The file being recorded into, if any.
    var currentRecording: URL? { sessionURL }
    private var segment = 0
    private var lastSaved: CLLocation?
    private var turns = TurnDetector()
    private var latestFix: CLLocation?
    private var windowBest: CLLocation?
    private var nextAttemptAt = Date.distantPast
    private var updatesStartedAt = Date.distantPast
    private var startWhenAuthorized = false
    private let motion = MotionWatch()
    private var stillness: StillnessDetector?
    private var tickTimer: Timer?
    /// Ends a look or a GPS check on time (the tick comes only every 15 to 30 s).
    private var dueTimer: Timer?
    private var liveBackup = LiveBackup(last: .distantPast)
    /// Warns you if Waytrace stops running during a recording.
    private lazy var watchdog = UserDefaults.standard.data(forKey: Key.watchdog)
        .flatMap { try? JSONDecoder().decode(Watchdog.self, from: $0) } ?? Watchdog()
    /// The troubles already told about in this recording.
    private var told: Set<String> = []
    private var triedToResume = Date.distantPast
    private static let restRegionID = "waytrace.resting"

    private enum Key {
        static let activeSession = "recorder.activeSession"
        static let askedForAlways = "recorder.askedForAlways"
        static let heartbeat = "recorder.heartbeat"
        static let waitedForAccess = "recorder.waitedForAccess"
        static let watchdog = "recorder.watchdog"
    }

    private override init() {
        // Nothing here may read the settings: see FirstUnlock.
        super.init()
        manager.delegate = self
        authorization = manager.authorizationStatus
        hasPreciseLocation = manager.accuracyAuthorization == .fullAccuracy
    }

    // MARK: - Buttons

    func record() {
        guard !isRecording else { return }
        message = nil
        switch manager.authorizationStatus {
        case .notDetermined:
            startWhenAuthorized = true
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            message = "Location access is off for Waytrace. Turn it on in Settings › Privacy & Security › Location Services."
        default:
            beginRecording()
        }
    }

    func stop() {
        guard isRecording else { return }
        noteBattery(force: true)
        stopRestWatch()
        stopUpdates()
        UIDevice.current.isBatteryMonitoringEnabled = false
        if let url = sessionURL { log.save(for: url) }
        UserDefaults.standard.removeObject(forKey: Key.heartbeat)
        gapAwaitingPoint = nil
        resumeNote = nil
        let finished = sessionURL
        closeWriter()
        sessionURL = nil
        UserDefaults.standard.removeObject(forKey: Key.activeSession)
        RecordingMarker.name = nil
        isRecording = false
        watchdog.stopped()
        Notifier.shared.clearWatchdog()
        guard let finished else { return }
        if points.isEmpty {
            try? FileManager.default.removeItem(at: finished)
            try? FileManager.default.removeItem(at: RecordingLog.url(for: finished))
            libraryRevision += 1
        } else {
            annotateActivity(of: finished, thenMapDays: DailyPlan.days(of: points))
        }
        Backup.shared.backUp(reason: "recording stopped")
    }

    /// Called whenever the app comes to the foreground. Starting updates that are already
    /// running is harmless; it covers the case where they couldn't be started from the
    /// background (e.g. a relaunch with only "While Using" permission).
    func appBecameActive() {
        if isRecording {
            manager.startUpdatingLocation()
            // Resting? Take a sharp look so the screen shows where you really are.
            if let e = stillness?.checkNow(Date()) { handle(e) }
        } else {
            resumeIfNeeded()
        }
    }

    /// Set when Control Center's (or a shortcut's) Stop asks; the STOP button's question is
    /// shown, so a stray tap can't end a recording.
    @Published var stopRequested = false
    /// Bumped whenever a control was used, so the app shows the Record tab.
    @Published private(set) var controlRevision = 0

    func requestStop() {
        if isRecording { stopRequested = true } else { message = "Waytrace isn't recording." }
    }

    func controlUsed() {
        controlRevision += 1
    }

    /// Recordings were added or deleted elsewhere; lists reload.
    func libraryChanged() {
        libraryRevision += 1
    }

    /// Re-runs the motion lookup for a finished recording (Core Motion keeps 7 days).
    func fillActivity(for session: TrackSession) {
        annotateActivity(of: session.url)
    }

    // MARK: - Relaunch

    /// Continues an interrupted recording: after iOS terminated the app and relaunched it
    /// for a significant location change, after a crash, or when the app is simply reopened.
    func resumeIfNeeded() {
        guard !isRecording,
              let fileName = RecordingMarker.name ?? UserDefaults.standard.string(forKey: Key.activeSession) else { return }
        let url = store.tracksDirectory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            UserDefaults.standard.removeObject(forKey: Key.activeSession)
            RecordingMarker.name = nil
            return
        }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: break
        default:
            // Keep the flag; authorizationChanged() retries when access returns.
            UserDefaults.standard.set(true, forKey: Key.waitedForAccess)
            return
        }

        let existing = store.loadPoints(from: url)
        do {
            writer = try CSVAppender(url: url)
        } catch {
            message = "Couldn't reopen the track file: \(error.localizedDescription)"
            return
        }
        UserDefaults.standard.set(fileName, forKey: Key.activeSession)
        RecordingMarker.name = fileName
        told = []
        message = nil
        sessionURL = url
        sessionName = url.deletingPathExtension().lastPathComponent
        sessionStart = TrackStore.date(fromSessionName: sessionName ?? "") ?? existing.first?.time ?? Date()
        points = existing
        stats = Stats(saved: existing.count)
        segment = (existing.last?.segment ?? -1) + 1
        // The distance rule still applies against the last point saved before the interruption.
        lastSaved = existing.last.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        turns.reset()
        policy = SamplingPolicy.current
        liveBackup = LiveBackup(last: .distantPast)     // interrupted: copy it soon
        startUpdates()
        isRecording = true
        logGapOnResume(url: url, lastPoint: existing.last)
        startRestWatch()
    }

    // MARK: - Gaps: the times Waytrace wasn't running

    /// The recording picked up again after Waytrace had stopped (phone off, iOS closed it,
    /// re-signed…). Notes the gap in the recording's log, says why as best it can tell, and
    /// for a long gap sends a notification.
    private func logGapOnResume(url: URL, lastPoint: TrackPoint?) {
        log = RecordingLog.load(for: url)
        let d = UserDefaults.standard
        let beat = d.data(forKey: Key.heartbeat).flatMap { try? JSONDecoder().decode(Interruption.Heartbeat.self, from: $0) }
        let waited = d.bool(forKey: Key.waitedForAccess)
        d.removeObject(forKey: Key.waitedForAccess)
        let now = Date()
        let lastAlive = max(beat?.time ?? .distantPast, lastPoint?.time ?? .distantPast)
        // A rest that was open when Waytrace stopped ended then.
        if let i = log.rests.indices.last, log.rests[i].to == nil {
            log.rests[i].to = lastAlive > .distantPast ? lastAlive : now
            log.rests[i].wokeBy = "recording interrupted"
        }
        log.signalFound(at: lastAlive > .distantPast ? lastAlive : now)
        if lastAlive > .distantPast, now.timeIntervalSince(lastAlive) >= RecordingLog.minGap {
            let cause = Interruption.cause(last: beat, bootNow: Self.bootTime(), expiryNow: launchExpiry,
                                           buildNow: Self.build, waitedForLocationAccess: waited, now: now)
            var gap = RecordingLog.Gap(from: lastAlive, to: now, cause: cause)
            gap.before = lastPoint.map { .init(latitude: $0.latitude, longitude: $0.longitude, time: $0.time) }
            log.gaps.append(gap)
            gapAwaitingPoint = url
            resumeNote = "Resumed at \(now.formatted(date: .omitted, time: .shortened)) after a " + Interruption.describe(gap, distance: Fmt.distance)
            if gap.duration >= RecordingLog.notifyGap { Notifier.shared.recordingResumed(after: gap) }
        }
        log.save(for: url)
        writeHeartbeat()
    }

    /// Saved every 15 s while recording (30 s while the GPS rests), so a restart can tell when Waytrace was last running
    /// and what changed since.
    private func writeHeartbeat() {
        let beat = Interruption.Heartbeat(time: Date(), boot: Self.bootTime(), expiry: launchExpiry, build: Self.build)
        if let data = try? JSONEncoder().encode(beat) { UserDefaults.standard.set(data, forKey: Key.heartbeat) }
    }

    /// The first point saved after a gap completes it (how far you moved meanwhile).
    private func completeGap(with point: TrackPoint) {
        guard let url = gapAwaitingPoint else { return }
        gapAwaitingPoint = nil
        var l = url == sessionURL ? log : RecordingLog.load(for: url)
        guard let i = l.gaps.indices.last, l.gaps[i].after == nil else { return }
        l.gaps[i].after = .init(latitude: point.latitude, longitude: point.longitude, time: point.time)
        l.save(for: url)
        if url == sessionURL { log = l }
        if let g = l.gaps.last, resumeNote != nil {
            resumeNote = "Resumed at \(g.to.formatted(date: .omitted, time: .shortened)) after a " + Interruption.describe(g, distance: Fmt.distance)
        }
    }

    private static func bootTime() -> Date {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, u_int(mib.count), &tv, &size, nil, 0) == 0 else { return .distantPast }
        return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000)
    }

    private static var build: String { AppVersion.current.text }

    // MARK: - Session files

    private func beginRecording() {
        policy = SamplingPolicy.current
        lastSaved = nil
        turns.reset()
        guard openSession(start: Date()) else { return }
        startUpdates()
        isRecording = true
        startRestWatch()
        requestAlwaysIfNeeded()
    }

    @discardableResult
    private func openSession(start: Date) -> Bool {
        let url = store.newSessionURL(start: start)
        do {
            writer = try CSVAppender(url: url)
        } catch {
            message = "Couldn't create a track file: \(error.localizedDescription)"
            return false
        }
        sessionURL = url
        sessionName = url.deletingPathExtension().lastPathComponent
        sessionStart = start
        points = []
        stats = Stats()
        segment = 0
        log = RecordingLog()
        liveBackup = LiveBackup(last: Date())
        UserDefaults.standard.set(url.lastPathComponent, forKey: Key.activeSession)
        RecordingMarker.name = url.lastPathComponent
        told = []
        writeHeartbeat()
        libraryRevision += 1
        return true
    }

    private func closeWriter() {
        writer?.close()
        writer = nil
    }

    /// With "New file each day" on, the first point saved after midnight starts a new file.
    private func rollOverIfNeeded(for date: Date) {
        guard policy.splitAtMidnight, let sessionName,
              DailyPlan.needsNewFile(at: date, session: sessionName) else { return }
        let finished = sessionURL
        let finishedDays = DailyPlan.days(of: points)
        noteBattery(force: true)        // also saves the finished day's log
        closeWriter()
        openSession(start: Calendar.current.startOfDay(for: date))
        noteBattery(force: true)
        if let finished { annotateActivity(of: finished, thenMapDays: finishedDays) }
    }

    /// Fills in walking/driving labels, then saves the recording's line KML next to it (for
    /// the backup's Recordings folder) and, for a recording just finished, queues its days for
    /// the automatic road map; the labels decide which trips are drives and which are walks.
    private func annotateActivity(of url: URL, thenMapDays days: [String] = []) {
        Task {
            let original = store.loadPoints(from: url)
            if !original.isEmpty, original.contains(where: { $0.activity == nil }) {
                let annotated = await MotionAnnotator.annotate(original)
                // Never touch the file that is currently being appended to.
                if annotated != original, url != sessionURL {
                    try? store.rewrite(annotated, to: url)
                }
            }
            libraryRevision += 1
            if url != sessionURL, await RecordingKML.write(for: url) {
                Backup.shared.backUp(reason: "recording KML")
            }
            if !days.isEmpty {
                DailyRoads.shared.enqueue(recording: url.deletingPathExtension().lastPathComponent, days: days)
            }
        }
    }

    // MARK: - Resting the GPS while you stay put

    private func startRestWatch() {
        stopRestWatch()
        putOffWarning()
        UIDevice.current.isBatteryMonitoringEnabled = true
        noteBattery(force: true)
        paceTick()
        guard policy.restWhenStill else { return }
        var config = StillnessDetector.Config()
        config.restAfter = policy.restAfterMinutes * 60
        config.usableAccuracy = policy.usableAccuracy
        stillness = StillnessDetector(config: config, motionAvailable: MotionWatch.isAvailable, now: Date())
        motion.start(onActivity: { reading, at in
            LocationRecorder.shared.motionReading(reading, at: at)
        }, onSteps: { steps, at in
            LocationRecorder.shared.stepCount(steps, at: at)
        })
    }

    private func stopRestWatch() {
        tickTimer?.invalidate()
        tickTimer = nil
        dueTimer?.invalidate()
        dueTimer = nil
        motion.stop()
        if gpsIsOff { setPrecise() }
        log.restEnded(at: Date(), wokeBy: "recording stopped")
        log.signalFound(at: Date())
        stillness = nil
        stopRestRegion()
        restingSince = nil
        lostSince = nil
    }

    /// The timer for `tick`: every 15 s, and every 30 s while the GPS rests, when iOS may also
    /// shift it a little to share a wake-up with something else.
    private func paceTick() {
        let every = stillness?.tickEvery ?? 15
        if let t = tickTimer, t.isValid, t.timeInterval == every { return }
        tickTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: every, repeats: true) { _ in
            MainActor.assumeIsolated { LocationRecorder.shared.tick() }
        }
        timer.tolerance = every > 15 ? 5 : 0
        tickTimer = timer
    }

    private func tick() {
        guard isRecording else { return }
        writeHeartbeat()
        putOffWarning()
        noteBattery()
        tickStillness()
        backUpInProgress()
        DailyRoads.shared.tick()
    }

    private func tickStillness() {
        if let e = stillness?.tick(Date()) { handle(e) }
    }

    /// Resting, or no signal: at most a short look now and then.
    private var gpsIsOff: Bool { stillness?.isResting == true || stillness?.isLost == true }

    // MARK: - Telling you when something stops the recording

    /// Keeps the warning that Waytrace stopped running ahead of now (see Watchdog).
    private func putOffWarning() {
        guard let ahead = watchdog.tick(now: Date(), resting: gpsIsOff) else { return }
        Notifier.shared.setWatchdog(after: ahead)
        if let d = try? JSONEncoder().encode(watchdog) { UserDefaults.standard.set(d, forKey: Key.watchdog) }
    }

    /// The app is being closed during a recording: say so now instead of in 20 minutes.
    func appWillTerminate() {
        guard isRecording else { return }
        writeHeartbeat()
        if let url = sessionURL { log.save(for: url) }
        Notifier.shared.closedWhileRecording()
    }

    /// Something keeps points from being saved: shown in the app, and as a notification (once per
    /// recording for each kind) unless you're looking at it.
    private func trouble(_ kind: String, _ title: String, _ text: String) {
        message = text
        guard told.insert(kind).inserted, UIApplication.shared.applicationState != .active else { return }
        Notifier.shared.recordingTrouble(kind, title: title, text: text)
    }

    /// Points are being saved again.
    private func troubleOver(_ kind: String) {
        if told.remove(kind) != nil { message = nil }
    }

    /// Copies the recording so far (its KML) to the backup folder when it's time (LiveBackup).
    private func backUpInProgress() {
        guard let url = sessionURL,
              liveBackup.isDue(now: Date(), points: points.count, stopped: stillness?.isResting == true),
              Backup.shared.backUp(reason: "while recording", inProgress: url) else { return }
        liveBackup.started(now: Date(), points: points.count)
    }

    /// Notes the battery in the recording's log (when it changed, or `force`), for the
    /// Battery section of the recording's details.
    private func noteBattery(force: Bool = false) {
        let d = UIDevice.current
        let sample = RecordingLog.BatterySample(time: Date(), level: Double(d.batteryLevel),
                                                charging: d.batteryState == .charging || d.batteryState == .full,
                                                lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        if log.noteBattery(sample, force: force), let url = sessionURL { log.save(for: url) }
    }

    private func motionReading(_ r: MotionReading, at t: Date) {
        if let e = stillness?.motion(r, at: t) { handle(e) }
    }

    private func stepCount(_ n: Int, at t: Date) {
        if let e = stillness?.steps(n, at: t) { handle(e) }
    }

    private func handle(_ event: StillnessDetector.Event) {
        let clock = Date().formatted(date: .omitted, time: .shortened)
        defer {
            scheduleDue()
            paceTick()
        }
        switch event {
        case .rest:
            setCoarse()
            restingSince = Date()
            lostSince = nil
            log.signalFound(at: Date())
            log.restStarted(at: Date())
            noteBattery(force: true)
            if let url = sessionURL { log.save(for: url) }
            restNote = "GPS resting since \(clock): you've stayed in one place."
            startRestRegion()
        case .startCheck, .startLook:
            setPrecise(evenWithoutAMove: true)
        case .endCheck, .endLook:
            setCoarse()
        case .probe:
            setPrecise(evenWithoutAMove: true)
        case .probeOver:
            setPrecise()
        case .lost:
            setCoarse()
            signalLost()
        case .lookAfterRest(let reason):
            setPrecise(evenWithoutAMove: true)
            restingSince = nil
            log.restEnded(at: Date(), wokeBy: reason)
            stopRestRegion()
            signalLost()
        case .found:
            setPrecise()
            if let since = lostSince {
                restNote = "GPS signal back at \(clock) after \(max(1, Int(Date().timeIntervalSince(since) / 60))) min."
            }
            signalOver()
            sampleAfresh()
        case .wake(let reason):
            setPrecise()
            signalOver()
            if let since = restingSince {
                let mins = Int(Date().timeIntervalSince(since) / 60)
                restNote = "GPS woke at \(clock) after resting \(mins) min (\(reason))."
            } else {
                restNote = "GPS woke at \(clock) (\(reason))."
            }
            restingSince = nil
            log.restEnded(at: Date(), wokeBy: reason)
            noteBattery(force: true)
            if let url = sessionURL { log.save(for: url) }
            stopRestRegion()
            sampleAfresh()
        }
    }

    private func signalLost() {
        lostSince = Date()
        log.signalLost(at: Date())
        noteBattery(force: true)
        if let url = sessionURL { log.save(for: url) }
    }

    private func signalOver() {
        guard lostSince != nil else { return }
        lostSince = nil
        log.signalFound(at: Date())
        noteBattery(force: true)
        if let url = sessionURL { log.save(for: url) }
    }

    /// The next good fix is saved straight away.
    private func sampleAfresh() {
        turns.reset()
        updatesStartedAt = Date()
        nextAttemptAt = .distantPast
        windowBest = nil
    }

    private func scheduleDue() {
        dueTimer?.invalidate()
        dueTimer = nil
        guard let due = stillness?.nextDue else { return }
        dueTimer = Timer.scheduledTimer(withTimeInterval: max(0.5, due.timeIntervalSinceNow), repeats: false) { _ in
            MainActor.assumeIsolated { LocationRecorder.shared.tickStillness() }
        }
    }

    /// GPS off; cell towers only. Location updates keep running (never stopped), which is what
    /// keeps the app alive in the background and the recording going.
    private func setCoarse() {
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 100
    }

    /// `evenWithoutAMove`: for a look, a check or a probe, so a position comes even if you
    /// haven't moved since the last one.
    private func setPrecise(evenWithoutAMove: Bool = false) {
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = evenWithoutAMove ? kCLDistanceFilterNone : policy.platformDistanceFilter > 0 ? policy.platformDistanceFilter : kCLDistanceFilterNone
    }

    /// A geofence around the resting spot (needs "Always"). iOS watches it even while the
    /// GPS is off, and reports leaving it.
    private func startRestRegion() {
        guard manager.authorizationStatus == .authorizedAlways,
              CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self),
              let a = stillness?.anchor else { return }
        let region = CLCircularRegion(center: CLLocationCoordinate2D(latitude: a.latitude, longitude: a.longitude),
                                      radius: 150, identifier: Self.restRegionID)
        region.notifyOnEntry = false
        region.notifyOnExit = true
        manager.startMonitoring(for: region)
    }

    private func stopRestRegion() {
        for r in manager.monitoredRegions where r.identifier == Self.restRegionID {
            manager.stopMonitoring(for: r)
        }
    }

    fileprivate func exitedRegion(_ id: String) {
        guard id == Self.restRegionID else { return }
        if let e = stillness?.leftRegion(at: Date()) { handle(e) }
    }

    // MARK: - Core Location

    private func startUpdates() {
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = policy.platformDistanceFilter > 0 ? policy.platformDistanceFilter : kCLDistanceFilterNone
        // .other: no road snapping (that is what .automotiveNavigation does), so walks across
        // plazas and fields are recorded as walked.
        manager.activityType = .other
        // Never let iOS decide you've stopped and silently end updates.
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        updatesStartedAt = Date()
        latestFix = nil
        windowBest = nil
        nextAttemptAt = .distantPast
        manager.startUpdatingLocation()
        // Costs almost nothing extra; it is what lets iOS relaunch the app if it gets killed.
        if CLLocationManager.significantLocationChangeMonitoringAvailable() {
            manager.startMonitoringSignificantLocationChanges()
        }
        if manager.accuracyAuthorization == .reducedAccuracy {
            manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "PreciseTrack")
        }
    }

    private func stopUpdates() {
        manager.stopUpdatingLocation()
        manager.stopMonitoringSignificantLocationChanges()
        manager.allowsBackgroundLocationUpdates = false
    }

    private func requestAlwaysIfNeeded() {
        guard manager.authorizationStatus == .authorizedWhenInUse,
              !UserDefaults.standard.bool(forKey: Key.askedForAlways) else { return }
        UserDefaults.standard.set(true, forKey: Key.askedForAlways)
        manager.requestAlwaysAuthorization()
    }

    private func ingest(_ locations: [CLLocation]) {
        if !isRecording, Date().timeIntervalSince(triedToResume) > 60 {
            // Relaunched for a recording that couldn't be picked up right then: try again.
            triedToResume = Date()
            resumeIfNeeded()
        }
        guard isRecording else { return }
        for location in locations {
            guard location.horizontalAccuracy >= 0, // invalid fix
                  location.timestamp >= updatesStartedAt.addingTimeInterval(-SamplingPolicy.cachedFixTolerance),
                  location.timestamp > (latestFix?.timestamp ?? .distantPast) // out of order
            else { continue }
            latestFix = location

            if stillness != nil {
                if gpsIsOff, location.horizontalAccuracy <= RecordingLog.roughest {
                    log.sighted(.init(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude, time: location.timestamp))
                }
                let f = StillnessDetector.Fix(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                                              accuracy: location.horizontalAccuracy, time: location.timestamp)
                if let e = stillness?.fix(f) {
                    handle(e)
                    // A rough cell-tower position woke the GPS: wait for a sharp one to save.
                    if case .wake = e, location.horizontalAccuracy > (stillness?.config.goodAccuracy ?? 100) { continue }
                }
                if gpsIsOff { continue }        // nothing is saved while resting, or from a rough position
                // Just after waking, iOS may still hand over a cell-tower position.
                if location.horizontalAccuracy > 1000 { continue }
            }

            // Track the sharpest fix in the few seconds leading up to the next attempt.
            if location.timestamp >= nextAttemptAt.addingTimeInterval(-SamplingPolicy.lookback),
               location.horizontalAccuracy <= (windowBest?.horizontalAccuracy ?? .infinity) {
                windowBest = location
            }
            // Between attempts, a sharp turn is saved straight away.
            let turned = turns.isTurn(course: TurnDetector.usableCourse(course: location.course,
                                                                        courseAccuracy: location.courseAccuracy,
                                                                        speed: location.speed))
            guard location.timestamp >= nextAttemptAt else {
                if turned, attempt(location, atTurn: true) {
                    nextAttemptAt = location.timestamp.addingTimeInterval(policy.interval)
                    windowBest = nil
                }
                continue
            }

            var candidate = location
            if let best = windowBest,
               location.timestamp.timeIntervalSince(best.timestamp) <= SamplingPolicy.lookback {
                candidate = best
            }
            attempt(candidate)
            nextAttemptAt = location.timestamp.addingTimeInterval(policy.interval)
            windowBest = nil
        }
        // Only drive the on-screen readout when someone can see it (and not with the rough
        // positions that come in while the GPS rests).
        if UIApplication.shared.applicationState != .background, !gpsIsOff,
           let fix = latestFix, fix.horizontalAccuracy <= 1000 {
            lastFix = fix
        }
    }

    /// One save attempt. A turn point (`atTurn`) isn't counted as an attempt; it only adds a
    /// point when it passes the same rules. Returns whether the point was saved.
    @discardableResult
    private func attempt(_ location: CLLocation, atTurn: Bool = false) -> Bool {
        if !atTurn { stats.attempts += 1 }
        if policy.maxAccuracy > 0, location.horizontalAccuracy > policy.maxAccuracy {
            if !atTurn { stats.skippedPoorAccuracy += 1 }
            return false
        }
        if let last = lastSaved,
           location.distance(from: last) <= policy.requiredMove(forAccuracy: location.horizontalAccuracy) {
            if !atTurn { stats.skippedTooClose += 1 }
            return false
        }
        rollOverIfNeeded(for: location.timestamp)
        guard let writer else {
            trouble("save", "Waytrace can't save points", "No open track file; press STOP and RECORD again.")
            return false
        }
        let point = TrackPoint(location: location, segment: segment)
        do {
            try writer.append(point)
        } catch {
            trouble("save", "Waytrace can't save points", "Couldn't save a point: \(error.localizedDescription)")
            return false
        }
        troubleOver("save")
        points.append(point)
        lastSaved = location
        turns.saved(course: TurnDetector.usableCourse(course: location.course, courseAccuracy: location.courseAccuracy,
                                                      speed: location.speed))
        stats.saved += 1
        if atTurn { stats.atTurns += 1 }
        completeGap(with: point)
        return true
    }

    private func authorizationChanged() {
        authorization = manager.authorizationStatus
        let wasPrecise = hasPreciseLocation
        hasPreciseLocation = manager.accuracyAuthorization == .fullAccuracy
        if isRecording, wasPrecise, !hasPreciseLocation {
            trouble("precise", "Precise Location is off", "Waytrace is recording, but can't save points without Precise Location. "
                    + "Turn it on in Settings › Privacy & Security › Location Services › Waytrace.")
        } else if hasPreciseLocation {
            troubleOver("precise")
        }
        switch authorization {
        case .authorizedAlways, .authorizedWhenInUse:
            if startWhenAuthorized {
                startWhenAuthorized = false
                beginRecording()
            } else if !isRecording {
                resumeIfNeeded()
            }
        case .denied, .restricted:
            if startWhenAuthorized {
                startWhenAuthorized = false
                message = "Waytrace needs location access to record."
            }
        default:
            break
        }
    }

    private func handleFailure(code: CLError.Code?, text: String) {
        switch code {
        case .some(.locationUnknown):
            return // transient: no fix yet (tunnel, deep indoors); Core Location keeps trying
        case .some(.denied):
            guard isRecording else { return }
            stop()
            trouble("access", "Recording stopped", "Location access was turned off, so recording stopped. "
                    + "Turn it back on, then press RECORD.")
        default:
            message = text
        }
    }
}

extension LocationRecorder: CLLocationManagerDelegate {
    // Core Location calls the delegate on the run loop of the thread that created the
    // manager, which is the main thread here.
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated { self.ingest(locations) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let code = (error as? CLError)?.code
        let text = error.localizedDescription
        MainActor.assumeIsolated { self.handleFailure(code: code, text: text) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { self.authorizationChanged() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        let id = region.identifier
        MainActor.assumeIsolated { self.exitedRegion(id) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?,
                                     withError error: Error) {
        // The geofence is only a helper; the motion and GPS checks still wake the GPS.
    }
}
