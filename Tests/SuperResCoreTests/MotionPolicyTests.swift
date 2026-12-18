import XCTest
import SuperResCore

final class MotionPolicyTests: XCTestCase {
    func testClockAcceptsBothObservedMPVTimeBasesButNotRemoteTimestamps() throws {
        let now: Int64 = 2_620_638
        let expected = 62_809 + 0.012896355
        for stamp: Int64 in [2_633_534_355, 2_633_534] {
            let time = MotionClock.target(stamp, nowUS: now, host: 62_809)
            XCTAssertEqual(try XCTUnwrap(time), expected, accuracy: 0.000002)
        }
        XCTAssertNil(MotionClock.target(0, nowUS: now, host: 0))
        XCTAssertNil(MotionClock.target(Int64.max, nowUS: now, host: 0))
        XCTAssertNil(MotionClock.target(33_230_000, nowUS: now, host: 0))
        XCTAssertNil(MotionClock.target(1, nowUS: Int64.min, host: 0))
        XCTAssertNil(MotionClock.target(now, nowUS: now, host: .nan))
    }

    private func plan(_ mode: MotionMode, _ source: Double, _ hz: Int, rate: Double = 1,
                      load: Int = 0) -> MotionPlan {
        MotionPlan(mode: mode, nominalFPS: source, playbackRate: rate, displayHz: hz, load: load)
    }

    func testAutomaticAndManualTiersObeySourceDisplaySpeedAndEngine() {
        XCTAssertEqual(plan(.auto, 30, 60).targetFPS, 60)
        XCTAssertEqual(plan(.auto, 24, 60).targetFPS, 48)
        XCTAssertEqual(plan(.auto, 60, 120).targetFPS, 120)
        XCTAssertEqual(plan(.auto, 60, 180).targetFPS, 120)
        XCTAssertEqual(plan(.auto, 24, 120, rate: 1.5).targetFPS, 72)
        XCTAssertFalse(plan(.auto, 30, 60, rate: 2).enabled)
        let fasterThanDisplay = plan(.auto, 60, 60, rate: 2)
        XCTAssertEqual(fasterThanDisplay.sourceFPS, 120)
        XCTAssertEqual(fasterThanDisplay.targetFPS, 60)
        XCTAssertFalse(fasterThanDisplay.enabled)
        XCTAssertEqual(plan(.off, 60, 180, rate: 3).targetFPS, 120)
        XCTAssertFalse(plan(.x2, 60, 60).enabled)
        XCTAssertFalse(plan(.fps60, 60, 120).enabled)
        XCTAssertFalse(plan(.fps48, 60, 120).enabled)
        XCTAssertEqual(plan(.x3, 30, 120).targetFPS, 90)
        XCTAssertEqual(plan(.x3, 30, 60).targetFPS, 60)
        XCTAssertEqual(plan(.fps120, 24, 120).targetFPS, 72)
        XCTAssertFalse(plan(.fps120, 24, 120).supported)
        XCTAssertFalse(plan(.x3, 60, 180).supported)
        XCTAssertFalse(plan(.fps90, 30, 60).supported)
        XCTAssertTrue(plan(.fps60, 24, 60).supported)
        XCTAssertTrue(plan(.fps90, 60, 120).supported)
        XCTAssertFalse(plan(.auto, .nan, 60).enabled)
        XCTAssertFalse(plan(.auto, 25, 60, rate: 0).enabled)
        XCTAssertFalse(plan(.off, 24, 120).enabled)
        XCTAssertEqual(plan(.fps60, 30_000 / 1_001, 60).ratio, 2, accuracy: 0.00001)
        XCTAssertEqual(plan(.fps48, 24_000 / 1_001, 120).ratio, 2, accuracy: 0.00001)
        XCTAssertFalse(plan(.fps60, 60_000 / 1_001, 60).enabled)
    }

    func testNearMatchingAndSlowRatesCannotActivateAnUnusableDelay() {
        for mode in [MotionMode.auto, .x2, .x3, .fps60, .fps90, .fps120] {
            XCTAssertFalse(plan(mode, 60_000 / 1_001, 60).enabled, mode.rawValue)
            XCTAssertFalse(plan(mode, 5, 60, rate: 0.25).enabled, mode.rawValue)
            XCTAssertFalse(plan(mode, 8, 120, rate: 0.25).enabled, mode.rawValue)
        }
        XCTAssertEqual(plan(.x3, 30_000 / 1_001, 60).ratio, 2)
        XCTAssertTrue(plan(.auto, 50, 60).enabled)
        XCTAssertTrue(plan(.auto, 12, 120, rate: 0.25).enabled)
    }

    func testFractionalCadenceUsesRealIntervalsAndAtMostTwoDistinctPhases() {
        for (mode, fps, target): (MotionMode, Int, Int) in [
            (.fps48, 30, 48), (.fps60, 24, 60), (.fps90, 60, 90), (.fps120, 50, 120),
            (.fps90, 30, 90), (.fps120, 60, 120)
        ] {
            let schedule = plan(mode, Double(fps), 120)
            var output = 0
            for i in 0..<(fps * 10) {
                let steps = schedule.steps(at: UInt64(i))
                XCTAssertTrue((1...3).contains(steps))
                output += steps
                XCTAssertLessThanOrEqual(abs(Double(output) - (Double(i) + 1) * schedule.ratio), 1)
            }
            XCTAssertEqual(output, target * 10)
        }
        XCTAssertEqual(plan(.fps60, 24, 60).steps(at: .max), 3)
    }

    func testFractionalPlaybackFillsActualDisplaySlotsAtBothStartingPhases() {
        // A fixed 2,3,2,3 sequence can be exactly out of phase with the
        // screen's 3,2,3,2 ticks. A 1,2 cadence has the same problem.
        for (mode, fps, screen) in [(MotionMode.fps60, 24, 60), (.fps90, 60, 90), (.fps120, 50, 120)] {
            let schedule = plan(mode, Double(fps), screen)
            let span = 1 / Double(fps)
            for phase in [0.03, 0.34, 0.57, 0.93] {
                var count = 0
                var tick = phase / Double(screen)
                for i in 0..<fps {
                    var cursor = MotionCursor()
                    let start = Double(i) * span
                    var last: Double?
                    while tick < start + span {
                        let value = cursor.phase(elapsed: tick - start, span: span,
                                                 plan: schedule, ordinal: UInt64(i), ready: true)
                        if last == nil { XCTAssertEqual(value, 0) }
                        if value != last { count += 1 }
                        last = value
                        tick += 1 / Double(screen)
                    }
                }
                XCTAssertEqual(count, screen, "\(fps)→\(screen) at phase \(phase)")
            }
        }
    }

    func testFractionalCadenceUsesOnlyEligiblePairsOnIntermediateDisplays() {
        for (mode, fps, hz, target) in [(MotionMode.fps90, 60, 100, 90), (.fps48, 30, 50, 48),
                                         (.fps60, 24, 64, 60)] {
            let plan = plan(mode, Double(fps), hz)
            let span = 1.0 / Double(fps)
            for phase in [0.05, 0.24, 0.59, 0.83] {
                var tick = phase / Double(hz)
                var count = 0
                for i in 0..<fps {
                    let start = Double(i) * span
                    let slots = plan.playbackSteps(at: UInt64(i), span: span, firstElapsed: tick - start)
                    var cursor = MotionCursor()
                    var previous: Double?
                    var distinct = 0
                    while tick < start + span {
                        let t = cursor.phase(elapsed: tick - start, span: span, plan: plan,
                                             ordinal: UInt64(i), ready: true)
                        if t != previous { distinct += 1 }
                        previous = t
                        tick += 1 / Double(hz)
                    }
                    XCTAssertEqual(distinct, slots)
                    count += distinct
                }
                XCTAssertEqual(count, target, "\(fps)→\(target) at \(hz) Hz, phase \(phase)")
            }
        }
    }

    func testPredictionDoesNotLoseEligiblePhasesNearFractionalBoundaries() {
        for (mode, fps, hz) in [(MotionMode.fps90, 60, 100), (.fps48, 30, 50), (.fps60, 24, 64)] {
            let plan = plan(mode, Double(fps), hz)
            let span = 1.0 / Double(fps)
            let period = 1.0 / Double(hz)
            var missing = 0
            for i in 0..<fps {
                for phase in 0..<100 {
                    let lag = Double(phase) * period / 100
                    let needed = plan.playbackSteps(at: UInt64(i), span: span, firstElapsed: lag)
                    let prediction = plan.predictedSteps(at: UInt64(i), span: span, target: 1, tick: 1 + lag - period)
                    if prediction < needed { missing += 1 }
                }
            }
            XCTAssertEqual(missing, 0, "\(fps) at \(hz) Hz")
        }
    }

    func testPredictingShortIntervalsAvoidsUnusedWorkWithoutLockingTheDrawPhase() {
        let plan = plan(.fps90, 60, 90)
        let span = 1.0 / 60
        XCTAssertEqual(plan.predictedSteps(at: 0, span: span, target: 1.002, tick: 1), 1)
        XCTAssertEqual(plan.predictedSteps(at: 1, span: span, target: 1.009, tick: 1), 2)
        XCTAssertEqual(plan.predictedSteps(at: 1, span: span, target: 1.0001, tick: 1), 2)
        XCTAssertEqual(plan.playbackSteps(at: 1, span: span, firstElapsed: 0.009), 1)
        XCTAssertEqual(plan.playbackSteps(at: 0, span: span, firstElapsed: 0.002), 2)
        XCTAssertEqual(plan.playbackSteps(at: 0, span: .nan, firstElapsed: 0), 1)
    }

    func testDeadlineAndRealFramePriority() {
        var cursor = MotionCursor()
        func phase(_ t: Double, _ ready: Bool = true) -> Double {
            cursor.phase(elapsed: t / 1000, span: 1.0 / 60, steps: 2, ready: ready)
        }
        XCTAssertEqual(phase(2), 0)
        XCTAssertEqual(phase(8.1), 0)
        XCTAssertEqual(phase(8.5, false), 0)
        XCTAssertEqual(phase(13), 0.5)
        XCTAssertEqual(phase(14, false), 0.5)
        XCTAssertEqual(phase(18), 1)
        XCTAssertEqual(phase(14), 1)
        cursor = MotionCursor()
        XCTAssertEqual(phase(10), 0, "Late pickup must still display the real input")
        XCTAssertEqual(phase(17), 1)
        cursor = MotionCursor()
        for (milliseconds, phase) in [(1, 0.0), (14, 1.0/3), (27, 2.0/3), (43, 1.0)] {
            XCTAssertEqual(cursor.phase(elapsed: Double(milliseconds) / 1000, span: 0.04,
                                        steps: 3, ready: true), phase, accuracy: 0.0001)
        }
    }

    func testBudgetUsesWindowsHysteresisRecoveryAndPressure() {
        var budget = MotionBudget()
        func sample(_ now: Double, seconds: Double = 0.002, missed: Int = 0,
                    late: Int = 0, pressure: QualityLoad.Pressure = .normal) {
            budget.observe(now: now, gpuSeconds: seconds, targetFPS: 120, inputs: 60, missed: missed,
                           requests: 60, late: late, pressure: pressure)
        }
        sample(0, late: 21)
        sample(1)
        sample(2, missed: 4)
        XCTAssertEqual(budget.level, 0)
        sample(3, seconds: 0.010)
        XCTAssertEqual(budget.level, 1)
        XCTAssertEqual(plan(.x3, 30, 120, load: 1).targetFPS, 90)
        sample(4, seconds: 0.012)
        sample(5, seconds: 0.010)
        XCTAssertEqual(budget.level, 1)
        sample(6, seconds: 0.011)
        sample(7, seconds: 0.011)
        XCTAssertEqual(budget.level, 2)
        XCTAssertEqual(plan(.x3, 30, 120, load: 2).targetFPS, 60)
        XCTAssertEqual(plan(.x2, 60, 120, load: 2).targetFPS, 90)
        for i in 8...13 { sample(Double(i)) }
        XCTAssertEqual(budget.level, 2)
        sample(14)
        XCTAssertEqual(budget.level, 1)
        sample(15, pressure: .critical)
        XCTAssertFalse(plan(.auto, 30, 120, load: budget.level).enabled)
        for i in 16...30 { sample(Double(i), seconds: .nan) }
        XCTAssertEqual(budget.level, 3)
    }
    func testNativeOverrunProtectsTheNextPairAndDoesNotLowerTargetFPS() {
        var budget = MotionBudget()
        budget.deferNative(now: 0.1)
        XCTAssertEqual(budget.level, 1)
        XCTAssertTrue(budget.nativePaused)
        XCTAssertEqual(plan(.auto, 60, 120, load: budget.level).targetFPS, 120)
        for tick in 1...20 {
            budget.observe(now: Double(tick), gpuSeconds: 0.002, targetFPS: 120, inputs: 60, missed: 0,
                           requests: 60, late: 0, pressure: .normal)
        }
        XCTAssertTrue(budget.nativePaused)
        budget.observe(now: 21, gpuSeconds: 0.002, targetFPS: 120, inputs: 60, missed: 0,
                       requests: 60, late: 0, pressure: .normal)
        XCTAssertFalse(budget.nativePaused)
        XCTAssertEqual(budget.level, 0)
    }

    func testFastUHDReducesNativeCostBeforeDroppingPhasesAndBacksOffFailedRetries() {
        let uhd = PixelSize(3840, 2160)
        let high = plan(.auto, 60, 180)
        XCTAssertTrue(high.preferNative(source: uhd, load: 0))
        XCTAssertFalse(high.preferNative(source: uhd, load: 1))
        XCTAssertTrue(high.preferNative(source: PixelSize(1920, 1080), load: 1))
        XCTAssertFalse(plan(.x3, 30, 120).preferNative(source: uhd, load: 0))
        XCTAssertEqual(high.flowEdge(load: 1), 640)
        var budget = MotionBudget()
        func sample(_ now: Int, _ late: Int = 0) {
            budget.observe(now: Double(now), gpuSeconds: 0.002, targetFPS: 120, inputs: 60, missed: 0,
                           requests: 60, late: late, pressure: .normal)
        }
        sample(0, 20)
        sample(1, 20)
        for tick in 2...15 { sample(tick) }
        XCTAssertEqual(budget.level, 1)
        for tick in 16...24 { sample(tick) }
        XCTAssertEqual(budget.level, 0)
        for tick in 25...28 { sample(tick, 21) }
        XCTAssertEqual(budget.level, 1)
        for tick in 29...53 { sample(tick) }
        XCTAssertEqual(budget.level, 1)
        for tick in 54...80 { sample(tick) }
        XCTAssertEqual(budget.level, 0)
    }
}
