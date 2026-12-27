import Foundation

/// Decides when the GPS can rest during a recording, and when it must wake again.
///
/// Resting never stops the recording. Core Location keeps running the whole time, just at
/// cell-tower accuracy, so iOS keeps the app alive exactly as before; only the GPS chip is
/// let off. Nothing is saved while resting, because you haven't gone anywhere.
///
/// Rest only after **all** of these have held, without a break, for `restAfter` (4 min):
///  - every good fix stayed inside a small circle (40 m, or 1.5 × the fix's accuracy). No good
///    fix at all, deep indoors, doesn't stand in the way;
///  - the motion coprocessor reported no walking, running, cycling or driving. Sitting at a
///    red light reads as "automotive", so it counts as driving and keeps the GPS on;
///  - fewer than 30 steps were counted (pacing around a room or a trailhead doesn't rest).
/// Without motion data (permission off, or no reading yet) the wait doubles. When a rest ended
/// but the GPS shows you never left its circle, `restAgainAfter` (2 min) is enough.
///
/// Wake at the first sign of movement: 10 steps, any walking/running/cycling/driving report,
/// a coarse fix clearly outside the circle, leaving a 150 m geofence, or the GPS check made
/// every 5 minutes finding you've moved. That last one needs no motion data at all, so the
/// longest a move can go unnoticed is about 5 minutes even if every other signal fails.
///
/// **No signal** (a plane, a tunnel, the Metro). Searching for satellites costs as much as
/// using them. After 2 minutes without a position good enough to save, the GPS is let off and
/// looks again for 15 s every minute. Every fifth look lasts 30 s, as a GPS that has been off
/// for long can need that. Setting off on foot or by car gets a whole new search straight
/// away, at most once in 10 minutes, and a look otherwise.
///
/// Standing still isn't having no signal, though iOS sends no positions then either (see
/// `platformDistanceFilter`). So it's first asked for one even without a move (`probe`), which
/// comes within a second or two when there is a signal.
struct StillnessDetector: Sendable {
    struct Config: Equatable, Sendable {
        var restAfter: TimeInterval = 240
        var restAgainAfter: TimeInterval = 120
        var radiusFloor = 40.0
        var radiusPerAccuracy = 1.5
        /// Fixes vaguer than this don't count as evidence either way while the GPS is on.
        /// (Indoors, wifi positions are often ±65 m, and indoors is where resting matters.)
        var goodAccuracy = 100.0
        var stepsToReset = 30
        var stepsToWake = 10
        var checkEvery: TimeInterval = 300
        var checkTimeout: TimeInterval = 25
        /// A coarse (cell-tower) fix wakes the GPS when it is this far outside the circle,
        /// on top of its own uncertainty.
        var coarseMargin = 200.0
        var coarseMaxAccuracy = 3000.0

        /// Good enough to save. None of these for `lostAfter` (and `probeFor`): no signal.
        var usableAccuracy = 50.0
        var lostAfter: TimeInterval = 120
        var probeFor: TimeInterval = 15
        var lookEvery: TimeInterval = 60
        var lookFor: TimeInterval = 15
        var longLook = 5
        var longLookFor: TimeInterval = 30
        var searchAgainAfter: TimeInterval = 600
    }

    struct Fix: Equatable, Sendable {
        var latitude: Double
        var longitude: Double
        var accuracy: Double
        var time: Date
    }

    enum Phase: Equatable, Sendable {
        case active
        case resting
        case checking(since: Date)
        /// No signal: the GPS is off between looks.
        case lost
        case looking(since: Date)
    }

    enum Event: Equatable, Sendable {
        /// Turn the GPS down: you've been still long enough.
        case rest
        /// Turn the GPS back up and start saving again.
        case wake(String)
        /// Turn the GPS up briefly to look where you are.
        case startCheck
        /// The look found you still where you were: turn it back down.
        case endCheck
        /// Ask for a position even without a move: is there a signal?
        case probe
        /// There is. Back to normal.
        case probeOver
        /// There isn't. Turn the GPS down.
        case lost
        /// The rest is over, but there was no signal a moment ago: look first.
        case lookAfterRest(String)
        case startLook
        case endLook
        /// The signal is back.
        case found
    }

    var config: Config
    var motionAvailable: Bool
    private(set) var phase: Phase = .active
    private(set) var anchor: Fix?
    private(set) var stillSince: Date
    private(set) var restedSince: Date?
    private var steps = 0
    private var stepsAtStill = 0
    private var stepsAtRest = 0
    private var lastStep: Date?
    /// nil until the motion coprocessor has said anything.
    private var lastMotionMoving: Bool?
    private var inVehicle = false
    private var lastCheck: Date?

    /// Where it last rested, until a good fix shows you've left.
    private var spot: Fix?
    /// A good fix since then says you're still there.
    private var atSpot = false

    private var lastUsable: Date
    private var probing: Date?
    /// When the last full search ended without a signal.
    private var searched: Date?
    private var lastLook: Date?
    private var looks = 0
    private var restedWhileLost = false

    init(config: Config = Config(), motionAvailable: Bool, now: Date) {
        self.config = config
        self.motionAvailable = motionAvailable
        self.stillSince = now
        self.lastUsable = now
    }

    var isResting: Bool {
        switch phase {
        case .resting, .checking: return true
        default: return false
        }
    }

    /// No signal.
    var isLost: Bool {
        switch phase {
        case .lost, .looking: return true
        default: return false
        }
    }

    /// When `tick` is next needed to the second (a look, a check or a probe ends, or a look is due).
    var nextDue: Date? {
        switch phase {
        case .active: return probing?.addingTimeInterval(config.probeFor)
        case .resting: return nil
        case .checking(let since): return since.addingTimeInterval(config.checkTimeout)
        case .lost: return lastLook?.addingTimeInterval(config.lookEvery)
        case .looking(let since): return since.addingTimeInterval(lookLength)
        }
    }

    /// How often to call `tick`: less often while resting, as each call wakes the app.
    var tickEvery: TimeInterval { isResting ? 30 : 15 }

    private var lookLength: TimeInterval { looks % config.longLook == 0 ? config.longLookFor : config.lookFor }

    func radius(of f: Fix) -> Double { max(config.radiusFloor, config.radiusPerAccuracy * f.accuracy) }

    /// How long you must be still before resting, given what the motion coprocessor has said.
    var requiredStill: TimeInterval {
        let wait = atSpot ? min(config.restAgainAfter, config.restAfter) : config.restAfter
        return motionAvailable && lastMotionMoving != nil ? wait : wait * 2
    }

    // MARK: - Inputs

    mutating func fix(_ f: Fix) -> Event? {
        guard f.accuracy >= 0 else { return nil }
        let usable = f.accuracy <= config.usableAccuracy, good = usable || f.accuracy <= config.goodAccuracy
        switch phase {
        case .active:
            var event: Event?
            if usable {
                (lastUsable, searched) = (f.time, nil)
                if probing != nil { (probing, event) = (nil, .probeOver) }
            }
            if good { place(f) }
            return event
        case .lost, .looking:
            if usable {
                phase = .active
                (lastUsable, searched, probing) = (f.time, nil, nil)
                place(f)
                return .found
            }
            if good { place(f) }
            // Normally tick() does this. A rough position also comes if iOS held the app meanwhile.
            return phase == .lost ? lookIfDue(f.time) : nil
        case .resting:
            guard let a = anchor else {
                if good { anchor = f }
                return nil
            }
            guard f.accuracy <= config.coarseMaxAccuracy else { return nil }
            let d = Self.distance(a, f)
            if d > radius(of: a) + f.accuracy + config.coarseMargin {
                return wake("a rough position \(Int(d.rounded())) m away", at: f.time, left: true)
            }
            return nil
        case .checking:
            guard good else { return nil }
            if usable { restedWhileLost = false }       // there is a signal
            if let a = anchor {
                let d = Self.distance(a, f)
                if d > radius(of: a) {
                    return wake("the GPS check found you \(Int(d.rounded())) m away", at: f.time, left: true)
                }
            } else if usable {
                return wake("the first position", at: f.time, left: true)
            } else {
                anchor = f
            }
            phase = .resting
            lastCheck = f.time
            return .endCheck
        }
    }

    /// One reading from the motion coprocessor (see `MotionReading`).
    mutating func motion(_ r: MotionReading, at t: Date) -> Event? {
        let setOff = r.vehicle && !inVehicle
        inVehicle = r.vehicle
        lastMotionMoving = r.moving
        if isResting { return r.wakes ? wake(r.label, at: t) : nil }
        if r.moving { restartClock(at: t) }
        return isLost && setOff ? stir(r.label, at: t) : nil
    }

    /// Steps counted since recording began (CMPedometer's running total).
    mutating func steps(_ total: Int, at t: Date) -> Event? {
        let setOff = total > steps && t.timeIntervalSince(lastStep ?? .distantPast) > 60
        if total > steps { lastStep = t }
        steps = total
        if isResting {
            return total - stepsAtRest >= config.stepsToWake ? wake("\(total - stepsAtRest) steps", at: t) : nil
        }
        if total - stepsAtStill >= config.stepsToReset { restartClock(at: t) }
        return isLost && setOff ? stir("walking", at: t) : nil
    }

    /// The geofence around the resting spot reported that you left it.
    mutating func leftRegion(at t: Date) -> Event? {
        isResting ? wake("left the area", at: t, left: true) : nil
    }

    /// Called every few seconds by a timer: no fixes arrive while you stand still, so time
    /// alone has to move things on.
    mutating func tick(_ now: Date) -> Event? {
        if !isResting, lastMotionMoving != true, now.timeIntervalSince(stillSince) >= requiredStill {
            restedWhileLost = isLost
            anchor = anchor ?? spot
            phase = .resting
            probing = nil
            restedSince = now
            stepsAtRest = steps
            lastCheck = now
            return .rest
        }
        switch phase {
        case .active:
            if let p = probing {
                guard now.timeIntervalSince(p) >= config.probeFor else { return nil }
                phase = .lost
                (probing, searched, lastLook, looks) = (nil, now, now, 0)
                return .lost
            }
            guard now.timeIntervalSince(lastUsable) >= config.lostAfter else { return nil }
            probing = now
            return .probe
        case .lost:
            return lookIfDue(now)
        case .looking(let since):
            guard now.timeIntervalSince(since) >= lookLength else { return nil }
            phase = .lost
            return .endLook
        case .resting:
            if now.timeIntervalSince(lastCheck ?? now) >= config.checkEvery {
                phase = .checking(since: now)
                return .startCheck
            }
            return nil
        case .checking(let since):
            if now.timeIntervalSince(since) >= config.checkTimeout {
                // No good fix in time (indoors): stay resting and look again later.
                phase = .resting
                lastCheck = now
                return .endCheck
            }
            return nil
        }
    }

    /// Look now (the app was opened while resting, so show a sharp position).
    mutating func checkNow(_ now: Date) -> Event? {
        if phase == .lost { return look(now) }
        guard phase == .resting else { return nil }
        phase = .checking(since: now)
        return .startCheck
    }

    // MARK: - Helpers

    private mutating func restartClock(at t: Date) {
        stillSince = t
        stepsAtStill = steps
    }

    /// A good fix: still inside the circle?
    private mutating func place(_ f: Fix) {
        if let s = spot {
            atSpot = Self.distance(s, f) <= max(radius(of: s), radius(of: f))
            if !atSpot { spot = nil }
        }
        if let a = anchor, Self.distance(a, f) <= radius(of: a) { return }
        anchor = f
        restartClock(at: f.time)
    }

    private mutating func wake(_ reason: String, at t: Date, left: Bool = false) -> Event {
        if isResting { spot = left ? nil : anchor }
        atSpot = false
        restedSince = nil
        restartClock(at: t)
        if isResting, restedWhileLost, let s = searched, t.timeIntervalSince(s) < config.searchAgainAfter {
            _ = look(t)
            return .lookAfterRest(reason)
        }
        phase = .active
        anchor = nil            // re-anchored by the next sharp fix
        (lastUsable, probing) = (t, nil)
        return .wake(reason)
    }

    /// Without a signal, you set off: a full search, or a look if there was one just now.
    private mutating func stir(_ reason: String, at t: Date) -> Event? {
        if t.timeIntervalSince(searched ?? .distantPast) >= config.searchAgainAfter { return wake(reason, at: t) }
        guard phase == .lost, t.timeIntervalSince(lastLook ?? .distantPast) >= 20 else { return nil }
        return look(t)
    }

    private mutating func lookIfDue(_ t: Date) -> Event? {
        t.timeIntervalSince(lastLook ?? .distantPast) >= config.lookEvery ? look(t) : nil
    }

    private mutating func look(_ t: Date) -> Event {
        phase = .looking(since: t)
        lastLook = t
        looks += 1
        return .startLook
    }

    static func distance(_ a: Fix, _ b: Fix) -> Double {
        let r = 6_371_008.8
        let p1 = a.latitude * .pi / 180, p2 = b.latitude * .pi / 180
        let dp = p2 - p1, dl = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * asin(min(1, h.squareRoot()))
    }
}

/// What a motion-coprocessor reading means for resting. Built from CMMotionActivity's flags
/// by `MotionWatch`; kept separate so the rules can be tested without a phone.
struct MotionReading: Equatable, Sendable {
    /// Counts as movement while deciding whether to rest (any travel flag at medium or high
    /// confidence, including "automotive" while stopped at a light).
    var moving: Bool
    /// Wakes the GPS while resting. Deliberately eager: a false wake only costs a little
    /// battery, a missed one costs track.
    var wakes: Bool
    /// In a vehicle that isn't standing.
    var vehicle = false
    var label: String

    enum Confidence: Int, Sendable { case low, medium, high }

    static func from(walking: Bool, running: Bool, cycling: Bool, automotive: Bool, stationary: Bool,
                     confidence: Confidence) -> MotionReading {
        let travel = walking || running || cycling || automotive
        let label = running ? "running" : cycling ? "cycling" : walking ? "walking"
            : automotive ? (stationary ? "in a vehicle, stopped" : "driving") : stationary ? "still" : "unknown"
        let moving = travel && confidence != .low
        let wakes = ((walking || running || cycling) && confidence != .low) || (automotive && !stationary)
        return MotionReading(moving: moving, wakes: wakes, vehicle: automotive && !stationary, label: "motion: \(label)")
    }
}
