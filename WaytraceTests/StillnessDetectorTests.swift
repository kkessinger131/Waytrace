import Foundation
import XCTest
#if canImport(FormsCheck)
@testable import FormsCheck
#endif

/// The rules for resting the GPS: never during a red light, a short break or a traffic jam;
/// always back on at the first sign of moving.
final class StillnessDetectorTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_793_000_000)
    let lat = 38.93, lon = -77.07

    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    /// A fix `north` meters north of the start, `s` seconds in.
    func fix(_ s: TimeInterval, north: Double = 0, acc: Double = 8) -> StillnessDetector.Fix {
        .init(latitude: lat + north / (6_371_008.8 * .pi / 180), longitude: lon, accuracy: acc, time: at(s))
    }

    let still = MotionReading.from(walking: false, running: false, cycling: false, automotive: false, stationary: true, confidence: .high)
    let walking = MotionReading.from(walking: true, running: false, cycling: false, automotive: false, stationary: false, confidence: .high)
    let stoppedInCar = MotionReading.from(walking: false, running: false, cycling: false, automotive: true, stationary: true, confidence: .high)
    let driving = MotionReading.from(walking: false, running: false, cycling: false, automotive: true, stationary: false, confidence: .low)

    /// Ticks every 15 s from `from` to `to` (seconds); returns the events.
    /// With `signal`, a question for a position (a probe) is answered a second later.
    func run(_ d: inout StillnessDetector, _ from: TimeInterval, _ to: TimeInterval, signal: Bool = true) -> [(TimeInterval, StillnessDetector.Event)] {
        var out: [(TimeInterval, StillnessDetector.Event)] = []
        var s = from
        while s <= to {
            if let e = d.tick(at(s)) {
                if e == .probe, signal {
                    XCTAssertEqual(d.fix(fix(s + 1)), .probeOver)
                } else {
                    out.append((s, e))
                }
            }
            s += 15
        }
        return out
    }

    /// Every event while nothing but time passes: ticks every 15 s, and to the second when due.
    func wait(_ d: inout StillnessDetector, _ from: TimeInterval, _ to: TimeInterval) -> [(TimeInterval, StillnessDetector.Event)] {
        var out: [(TimeInterval, StillnessDetector.Event)] = []
        for s in stride(from: from, through: to, by: 1)
        where Int(s - from) % 15 == 0 || d.nextDue.map({ at(s) >= $0 }) == true {
            if let e = d.tick(at(s)) { out.append((s, e)) }
        }
        return out
    }

    func testRestsAfterFourStillMinutes() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        XCTAssertNil(d.fix(fix(0)))
        XCTAssertNil(d.motion(still, at: at(1)))
        XCTAssertTrue(run(&d, 0, 225).isEmpty, "not before 4 minutes")
        XCTAssertEqual(d.tickEvery, 15)
        XCTAssertEqual(d.tick(at(240)), .rest)
        XCTAssertTrue(d.isResting)
        XCTAssertEqual(d.tickEvery, 30, "fewer wake-ups while resting")
    }

    func testRedLightAndTrafficJamNeverRest() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0))
        _ = d.motion(stoppedInCar, at: at(0))       // automotive + stationary: waiting at a light
        XCTAssertTrue(run(&d, 0, 1800).isEmpty, "30 minutes stuck in traffic: GPS stays on")
        XCTAssertFalse(d.isResting)
    }

    func testShortHikingBreakDoesntRest() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0))
        _ = d.motion(walking, at: at(0))
        _ = d.steps(400, at: at(60))
        _ = d.motion(still, at: at(70))             // sit on a rock
        XCTAssertTrue(run(&d, 70, 70 + 230).isEmpty, "just under 4 minutes")
        _ = d.motion(walking, at: at(70 + 235))     // and off again
        _ = d.steps(450, at: at(70 + 238))
        XCTAssertTrue(run(&d, 310, 600).isEmpty)
    }

    func testLongBreakRestsAndStepsWakeIt() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0))
        _ = d.motion(walking, at: at(0))
        _ = d.steps(400, at: at(30))
        _ = d.motion(still, at: at(60))
        XCTAssertEqual(run(&d, 60, 400).map(\.1), [.rest])
        XCTAssertNil(d.steps(405, at: at(500)), "a few steps (shifting about) don't wake it")
        XCTAssertEqual(d.steps(412, at: at(510)), .wake("12 steps"))
        XCTAssertFalse(d.isResting)
        XCTAssertNil(d.anchor, "re-anchored by the next sharp fix")
    }

    func testPacingAroundDoesntRest() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0))
        _ = d.motion(still, at: at(0))
        var steps = 0
        for m in 0..<20 {                           // 40 steps a minute in a shop, inside the circle
            steps += 40
            _ = d.steps(steps, at: at(Double(m) * 60 + 30))
            XCTAssertTrue(run(&d, Double(m) * 60, Double(m) * 60 + 45).isEmpty, "minute \(m)")
        }
    }

    func testMovingOutOfTheCircleRestartsTheClock() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0))
        _ = d.motion(still, at: at(0))
        _ = d.fix(fix(200, north: 35))              // inside 40 m
        XCTAssertNil(d.tick(at(225)))
        _ = d.fix(fix(230, north: 90))              // outside: you moved
        XCTAssertNil(d.tick(at(320)))
        _ = d.fix(fix(400, north: 95))
        XCTAssertNil(d.tick(at(460)))
        XCTAssertEqual(d.tick(at(470)), .rest)
    }

    func testIndoorDriftStillRests() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0, acc: 65))
        _ = d.motion(still, at: at(0))
        for (i, n) in [30.0, -45, 60, -20, 75].enumerated() {   // wifi wander, ±65 m
            _ = d.fix(fix(Double(i + 1) * 40, north: n, acc: 65))
        }
        XCTAssertEqual(d.tick(at(240)), .rest)
    }

    func testWithoutMotionDataTheWaitDoubles() {
        var d = StillnessDetector(motionAvailable: false, now: t0)
        _ = d.fix(fix(0))
        XCTAssertTrue(run(&d, 0, 465).isEmpty)
        XCTAssertEqual(d.tick(at(480)), .rest)

        var e = StillnessDetector(motionAvailable: true, now: t0)   // allowed, but nothing heard yet
        _ = e.fix(fix(0))
        XCTAssertTrue(run(&e, 0, 465).isEmpty)
        XCTAssertEqual(e.tick(at(480)), .rest)
    }

    func testRestsDeepIndoorsWithoutAnyGoodFix() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.motion(still, at: at(0))
        _ = d.fix(fix(10, acc: 400))                // too vague to anchor on
        XCTAssertEqual(wait(&d, 0, 240).last?.1, .rest)
        XCTAssertNil(d.anchor)
        XCTAssertEqual(d.tick(at(540)), .startCheck)
        XCTAssertEqual(d.fix(fix(543)), .wake("the first position"), "worth a point")
    }

    func resting() -> StillnessDetector {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0))
        _ = d.motion(still, at: at(0))
        _ = d.steps(100, at: at(0))
        XCTAssertEqual(d.tick(at(240)), .rest)
        return d
    }

    func testDrivingOffWakesEvenAtLowConfidence() {
        var d = resting()
        XCTAssertNil(d.motion(stoppedInCar, at: at(400)), "sitting in the parked car")
        XCTAssertEqual(d.motion(driving, at: at(420)), .wake("motion: driving"))
    }

    func testCoarseFixWakesOnlyWhenClearlyElsewhere() {
        var d = resting()
        XCTAssertNil(d.fix(fix(350, north: 1500, acc: 1414)), "cell-tower jitter")
        XCTAssertEqual(d.fix(fix(360, north: 3000, acc: 1414)), .wake("a rough position 3000 m away"))
    }

    func testGeofenceExitWakes() {
        var d = resting()
        XCTAssertEqual(d.leftRegion(at: at(400)), .wake("left the area"))
        XCTAssertNil(d.leftRegion(at: at(410)), "already awake")
    }

    func testGPSCheckEveryFiveMinutes() {
        var d = resting()
        XCTAssertNil(d.tick(at(240 + 290)))
        XCTAssertEqual(d.tick(at(240 + 300)), .startCheck)
        XCTAssertNil(d.fix(fix(545, acc: 300)), "too vague to decide")
        XCTAssertEqual(d.fix(fix(550, north: 10)), .endCheck, "still here")
        XCTAssertTrue(d.isResting)
        XCTAssertNil(d.tick(at(840)))
        XCTAssertEqual(d.tick(at(850)), .startCheck)
        XCTAssertEqual(d.fix(fix(855, north: 400)), .wake("the GPS check found you 400 m away"))
    }

    func testCheckWithNoFixGivesUpAndRestsAgain() {
        var d = resting()
        XCTAssertEqual(d.tick(at(540)), .startCheck)
        XCTAssertEqual(d.nextDue, at(565))
        XCTAssertNil(d.tick(at(555)))
        XCTAssertEqual(d.tick(at(565)), .endCheck)
        XCTAssertTrue(d.isResting)
        XCTAssertEqual(d.checkNow(at(570)), .startCheck, "opening the app looks right away")
    }

    // MARK: Resting again at the same spot

    func testRestsAgainSoonerIfYouNeverLeft() {
        var d = resting()
        XCTAssertEqual(d.steps(130, at: at(1000)), .wake("30 steps"))
        _ = d.fix(fix(1003, north: 12))
        _ = d.steps(150, at: at(1030))              // to the kitchen and back
        _ = d.motion(still, at: at(1040))
        XCTAssertTrue(run(&d, 1040, 1115).isEmpty)
        XCTAssertEqual(run(&d, 1120, 1150).map(\.1), [.rest], "2 minutes, not 4")
    }

    func testWaitsTheFullTimeOnceYouLeft() {
        var d = resting()
        _ = d.steps(130, at: at(1000))
        _ = d.fix(fix(1003, north: 12))
        _ = d.fix(fix(1060, north: 200))            // out of the circle, then you stop
        _ = d.motion(still, at: at(1060))
        _ = d.fix(fix(1120, north: 203))
        XCTAssertNil(d.tick(at(1185)))
        _ = d.fix(fix(1200, north: 205))
        XCTAssertNil(d.tick(at(1290)))
        XCTAssertEqual(d.tick(at(1300)), .rest)
    }

    // MARK: No signal

    func testALongRedLightIsntALostSignal() {
        for signsOfDriving in [true, false] {       // the phone may or may not say you're in a car
            var d = StillnessDetector(motionAvailable: true, now: t0)
            for s in stride(from: 0.0, through: 60, by: 1) { XCTAssertNil(d.fix(fix(s, north: s * 12))) }
            _ = d.motion(signsOfDriving ? stoppedInCar : still, at: at(61))
            // Standing: iOS sends nothing by itself. Three and a half minutes at the light.
            var probes = 0
            for s in stride(from: 61.0, through: 270, by: 15) {
                if let e = d.tick(at(s)) {
                    XCTAssertEqual(e, .probe)
                    probes += 1
                    XCTAssertEqual(d.fix(fix(s + 1, north: 720)), .probeOver)
                }
                XCTAssertEqual(d.phase, .active)
            }
            XCTAssertEqual(probes, 1)
            XCTAssertNil(d.fix(fix(271, north: 735)), "green: saved as ever")
        }
    }

    func testWithoutASignalItLooksFifteenSecondsEveryMinute() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0))
        _ = d.motion(driving, at: at(1))
        _ = d.motion(.from(walking: false, running: false, cycling: false, automotive: true, stationary: false, confidence: .high), at: at(2))
        let e = wait(&d, 0, 500)
        XCTAssertEqual(e.prefix(2).map(\.0), [120, 135])
        XCTAssertEqual(e.prefix(2).map(\.1), [.probe, .lost])
        let looks = stride(from: 2, to: e.count - 1, by: 2).map { (e[$0], e[$0 + 1]) }
        XCTAssertEqual(looks.map(\.0.0), [195, 255, 315, 375, 435])
        XCTAssertTrue(looks.allSatisfy { $0.0.1 == .startLook && $0.1.1 == .endLook })
        XCTAssertEqual(looks.map { $0.1.0 - $0.0.0 }, [15, 15, 15, 15, 30], "every fifth look is longer")
        XCTAssertTrue(d.isLost)
        XCTAssertNil(d.fix(fix(520, north: 9000, acc: 1400)), "a cell-tower position changes nothing")
        XCTAssertEqual(d.fix(fix(556, north: 9000, acc: 12)), .found)
        XCTAssertEqual(d.phase, .active)
    }

    func testVagueFixesDontCountAsASignal() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0))
        _ = d.motion(walking, at: at(0))
        for s in stride(from: 10.0, through: 130, by: 10) {     // a mall: Wi-Fi positions, too vague to save
            XCTAssertNil(d.fix(fix(s, north: s, acc: 65)))
            if s == 120 { XCTAssertEqual(d.tick(at(s)), .probe) }
        }
        XCTAssertEqual(d.tick(at(135)), .lost)
    }

    func testSettingOffLooksStraightAway() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0))
        _ = d.motion(walking, at: at(0))
        _ = wait(&d, 0, 215)
        XCTAssertEqual(d.phase, .lost)
        XCTAssertEqual(d.steps(20, at: at(230)), .startLook, "getting off the train")
        XCTAssertNil(d.steps(24, at: at(233)))
        XCTAssertEqual(d.tick(at(245)), .endLook)
        XCTAssertNil(d.steps(60, at: at(265)), "still walking: every minute will do")
        XCTAssertEqual(d.steps(80, at: at(1000)), .wake("walking"), "long since the last full search")
        XCTAssertEqual(d.phase, .active)
    }

    func testARestWithoutASignal() {
        var d = StillnessDetector(motionAvailable: true, now: t0)
        _ = d.fix(fix(0))
        _ = d.motion(walking, at: at(10))
        _ = d.steps(100, at: at(100))
        _ = d.motion(still, at: at(110))            // sitting down in a basement
        XCTAssertEqual(wait(&d, 110, 350).last?.1, .rest)
        XCTAssertEqual(d.steps(115, at: at(400)), .lookAfterRest("15 steps"), "no signal just now: look first")
        XCTAssertTrue(d.isLost)
        _ = d.motion(still, at: at(410))
        XCTAssertEqual(wait(&d, 410, 660).last?.1, .rest)
        XCTAssertEqual(d.steps(130, at: at(4000)), .wake("15 steps"), "hours later: search in full")
    }

    func testMotionReadings() {
        XCTAssertFalse(still.moving)
        XCTAssertFalse(still.wakes)
        XCTAssertTrue(stoppedInCar.moving, "a red light keeps the GPS on")
        XCTAssertFalse(stoppedInCar.wakes)
        XCTAssertFalse(stoppedInCar.vehicle)
        XCTAssertTrue(driving.vehicle)
        XCTAssertTrue(driving.wakes)
        XCTAssertFalse(driving.moving, "low confidence doesn't hold off resting")
        let unsure = MotionReading.from(walking: true, running: false, cycling: false, automotive: false, stationary: false, confidence: .low)
        XCTAssertFalse(unsure.wakes)
        let cycling = MotionReading.from(walking: false, running: false, cycling: true, automotive: false, stationary: false, confidence: .medium)
        XCTAssertTrue(cycling.moving && cycling.wakes)
        XCTAssertEqual(cycling.label, "motion: cycling")
    }
}
