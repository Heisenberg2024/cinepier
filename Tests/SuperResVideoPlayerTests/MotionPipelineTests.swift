import XCTest
import Metal
import QuartzCore
import SuperResCore
@testable import SuperResVideoPlayer

final class MotionPipelineTests: XCTestCase {
    private func buffer(_ pixel: UInt32 = 0xff0000ff, patch: Bool = false) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        let properties = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, properties as CFDictionary, &image), 0)
        let result = try XCTUnwrap(image)
        CVPixelBufferLockBaseAddress(result, [])
        defer { CVPixelBufferUnlockBaseAddress(result, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(result))
        for y in 0..<180 {
            let p = base.advanced(by: y * CVPixelBufferGetBytesPerRow(result)).assumingMemoryBound(to: UInt32.self)
            p.initialize(repeating: patch && y > 150 && y < 168 ? 0xffffffff : pixel, count: 320)
        }
        return result
    }

    private func frame(_ i: UInt64, time: Double? = nil, generation: UInt64 = 1,
                       redraw: Bool = false, color: UInt32 = 0xff0000ff) throws -> MPVPlayer.Frame {
        let t = time ?? (Double(i) / 60)
        return MPVPlayer.Frame(pixelBuffer: try buffer(color), timeSeconds: t, arrivalHostTime: t - 0.010,
                               nominalInterval: 1.0/60, serial: i, inputSerial: redraw ? i - 1 : i,
                               redraw: redraw, generation: generation)
    }

    func testMeasuredLeadNeverAdvancesUnclockedOrRewindsAlreadyScheduledInput() throws {
        var queue = PlaybackFrames()
        var first = try frame(1)
        first.hasTarget = true
        queue.append(first)
        var second = try frame(2)
        queue.append(second)
        let now = second.timeSeconds - 0.004
        XCTAssertEqual(queue.due(at: now, after: 1, rate: 1, scheduledSource: true, lead: 0.006)?.serial, 1)
        second.hasTarget = true
        queue.append(second)
        XCTAssertEqual(queue.due(at: now, after: 1, rate: 1, scheduledSource: true, lead: 0.006)?.serial, 2)
        XCTAssertEqual(queue.due(at: now + 0.001, after: 2, rate: 1, scheduledSource: true)?.serial, 2)
        XCTAssertEqual(queue.due(at: now, after: 1, rate: 1, scheduledSource: true, lead: .nan)?.serial, 1)
        XCTAssertEqual(queue.due(at: now, after: 1, rate: 1, lead: 0.006)?.serial, 1)
        XCTAssertEqual(queue.paused(at: now)?.serial, 1)
    }

    func testRateEstimatorRequiresStableDecoderSamplesAndIgnoresDropWindows() throws {
        var timing = SourceCadence(container: nil)
        for rate in [0, .nan, 999, 25, 60, 24] {
            timing.observe(fps: rate)
            XCTAssertNil(timing.interval)
        }
        for rate in [29.97, 30, 29.98] { timing.observe(fps: rate) }
        XCTAssertEqual(try XCTUnwrap(timing.interval), 1 / 29.98, accuracy: 0.0001)
        timing = SourceCadence(container: 60)
        for i in 0..<6 { timing.observe(fps: 30, decoderDrops: Int64(i)) }
        XCTAssertEqual(try XCTUnwrap(timing.interval), 1 / 60)
        for _ in 0..<4 { timing.observe(fps: 59.94, decoderDrops: 5) }
        XCTAssertEqual(try XCTUnwrap(timing.interval), 1 / 60)
        for _ in 0..<3 { timing.observe(fps: 24, decoderDrops: 5) }
        XCTAssertEqual(try XCTUnwrap(timing.interval), 1 / 24)
    }

    func testDisplayJitterAtTheBoundaryPreservesTheRealAndTheMidpoint() throws {
        let plan = MotionPlan(mode: .fps48, nominalFPS: 30, displayHz: 60)
        let interval = 1.0 / 30
        var frames = PlaybackFrames()
        let image = try buffer()
        func push(_ i: UInt64) {
            let t = Double(i) * interval
            frames.append(MPVPlayer.Frame(pixelBuffer: image, timeSeconds: t,
                                          arrivalHostTime: t - 0.010, nominalInterval: interval,
                                          serial: i, inputSerial: i, redraw: false, generation: 1))
        }
        push(1)
        var input: UInt64 = 1
        var generated = 0, originals = 0
        var cursor = MotionCursor()
        for i: UInt64 in 2...31 {
            push(i)
            for offset in [i.isMultiple(of: 2) ? -0.0008 : 0.0003, interval / 2 - 0.0004] {
                let tick = Double(i) * interval + offset
                let frame = try XCTUnwrap(frames.due(at: tick, after: input, rate: 1, interpolating: true, acceptEarlyPair: cursor.canAdvanceEarly))
                if frame.inputSerial != input {
                    originals += 1
                    input = frame.inputSerial
                    cursor = MotionCursor()
                }
                let phase = cursor.phase(elapsed: tick - frame.timeSeconds, span: interval, plan: plan,
                                         ordinal: input - 1, ready: true)
                if frame.timeSeconds > tick {
                    XCTAssertEqual(phase, 0, "Only the previous source is due")
                    XCTAssertLessThanOrEqual(frame.timeSeconds - interval, tick)
                    XCTAssertEqual(frames.due(at: tick, after: i - 1, rate: 1)?.inputSerial, i - 1)
                }
                if phase > 0 && phase < 1 { generated += 1 }
            }
        }
        XCTAssertEqual(originals, 30)
        XCTAssertEqual(generated, 18)
    }

    func testDisplayLeadDoesNotExpireAnAvailableMidpointAfterDrawableWait() {
        let plan = MotionPlan(mode: .auto, nominalFPS: 60, displayHz: 120)
        let span = 1.0 / 60
        let target = 10.0
        for age in [0.0108, 0.0127, 0.01366, 0.01472, 0.0166] {
            var cursor = MotionCursor()
            func phase(_ seconds: Double, ready: Bool) -> Double {
                let elapsed = DisplayTiming.pairElapsed(at: target + seconds, target: target,
                                                        span: span, lead: DisplayTiming.maximumLead, clockedFPS: plan.sourceFPS)
                return cursor.phase(elapsed: elapsed, span: span, plan: plan, ordinal: 10, ready: ready)
            }
            XCTAssertEqual(phase(0.0007, ready: false), 0)
            XCTAssertFalse(cursor.canAdvanceEarly)
            XCTAssertEqual(phase(age, ready: true), 0.5, "Available slot at \(age)")
            XCTAssertTrue(cursor.canAdvanceEarly)
            XCTAssertEqual(phase(span + 0.0001, ready: true), 1)
        }
    }

    func testClockedSixtyUsesAvailableSlotsWithoutLosingRealFramesWhenDrawablesSlowDown() throws {
        let plan = MotionPlan(mode: .auto, nominalFPS: 60, displayHz: 120)
        let interval = 1.0 / 60
        let image = try buffer()
        // Model a 120 Hz request and slower drawable availability. Every
        // pair already has trustworthy timing and a result at its midpoint.
        for hz in [72, 90, 100, 120] {
            for offset in 0..<24 {
                var frames = PlaybackFrames()
                var input: UInt64 = 0, published: UInt64 = 0
                var cursor = MotionCursor()
                var last = -1.0
                var originals = 0, generated = 0
                for index in 0..<(hz * 2) {
                    let tick = 0.05 + (Double(index) + Double(offset) / 24) / Double(hz)
                    while Double(published + 1) * interval <= tick + 0.011 {
                        published += 1
                        let t = Double(published) * interval
                        frames.append(MPVPlayer.Frame(pixelBuffer: image, timeSeconds: t, arrivalHostTime: t - 0.011,
                                                      nominalInterval: interval, serial: published, inputSerial: published,
                                                      redraw: false, generation: 1, hasTarget: true))
                    }
                    let lead = DisplayTiming.maximumLead
                    let selected = try XCTUnwrap(frames.due(at: tick, after: input, rate: 1,
                                                            interpolating: true, acceptEarlyPair: cursor.canAdvanceEarly, lead: lead))
                    if input != selected.inputSerial {
                        input = selected.inputSerial
                        cursor = MotionCursor()
                    }
                    let elapsed = DisplayTiming.pairElapsed(at: tick, target: selected.timeSeconds, span: interval,
                                                            lead: lead, clockedFPS: plan.sourceFPS)
                    let phase = cursor.phase(elapsed: elapsed, span: interval, plan: plan,
                                             ordinal: input - 1, ready: true)
                    let identity = Double(input - 1) + phase
                    XCTAssertGreaterThanOrEqual(identity, last)
                    if identity > last {
                        if phase == 0.5 { generated += 1 } else { originals += 1 }
                    }
                    last = identity
                }
                XCTAssertGreaterThanOrEqual(originals, 119, "\(hz) Hz at \(offset)")
                XCTAssertGreaterThanOrEqual(generated, 2 * hz - 123, "\(hz) Hz at \(offset)")
            }
        }
    }

    func testSaturatedSixtyPreservesBothSlotsForAllRefreshOffsets() throws {
        let plan = MotionPlan(mode: .auto, nominalFPS: 60, displayHz: 120)
        let interval = 1.0 / 60
        let image = try buffer()
        for n in 0..<84 {
            let offset = Double(n) * 0.0001
            var frames = PlaybackFrames()
            var input: UInt64 = 0, published: UInt64 = 0
            var cursor = MotionCursor()
            var originals = 0, generated = 0
            var previousPhase = 0.0
            for index in 0..<240 {
                let jitter = [0.0004, -0.0001, 0.0001, -0.0003, -0.0004, 0.0003][index % 6]
                let tick = Double(index + 2) * interval / 2 + offset + jitter
                while Double(published + 1) * interval <= tick + 0.011 {
                    published += 1
                    let t = Double(published) * interval
                    frames.append(MPVPlayer.Frame(pixelBuffer: image, timeSeconds: t, arrivalHostTime: t - 0.011,
                                                  nominalInterval: interval, serial: published, inputSerial: published,
                                                  redraw: false, generation: 1))
                }
                guard let frame = frames.due(at: tick, after: input, rate: 1, interpolating: true, acceptEarlyPair: cursor.canAdvanceEarly) else { continue }
                if frame.inputSerial != input {
                    originals += 1
                    input = frame.inputSerial
                    cursor = MotionCursor()
                    previousPhase = 0
                }
                let phase = cursor.phase(elapsed: tick - frame.timeSeconds, span: interval, plan: plan,
                                         ordinal: input - 1, ready: true)
                if phase == 0.5 && previousPhase == 0 { generated += 1 }
                previousPhase = phase
            }
            XCTAssertGreaterThanOrEqual(originals, 119)
            XCTAssertGreaterThanOrEqual(generated, 117, "60→120 starting at \(offset)")
        }
    }

    func testSkippedDrawsResumeWithoutRewindingOrReplayingStalePictures() throws {
        let plan = MotionPlan(mode: .auto, nominalFPS: 60, displayHz: 120)
        let span = 1.0 / 60
        let pixels = try buffer()
        for lost in 1...7 {
            // Sweep an entire 120 Hz tick with and without the measured lead.
            for shift in 0..<84 {
                for lead in [0.0, DisplayTiming.maximumLead] {
                    var queue = PlaybackFrames()
                    var published: UInt64 = 0, input: UInt64 = 0
                    var last = 0.0
                    var cursor = MotionCursor()
                    var continuous = false
                    for i in 0..<40 {
                        let tick = Double(i + 2) / 120 + Double(shift) * 0.0001
                        while Double(published + 1) * span <= tick + 0.011 {
                            published += 1
                            let t = Double(published) * span
                            queue.append(MPVPlayer.Frame(pixelBuffer: pixels, timeSeconds: t, arrivalHostTime: t - 0.011,
                                nominalInterval: span, serial: published, inputSerial: published,
                                redraw: false, generation: 1, hasTarget: true))
                        }
                        if (16..<(16 + lost)).contains(i) { continue }
                        let pick = try XCTUnwrap(queue.due(at: tick, after: input, rate: 1,
                                                           interpolating: true, acceptEarlyPair: cursor.canAdvanceEarly, lead: lead))
                        if input != pick.inputSerial {
                            if input > 0, lost <= 3 {
                                XCTAssertEqual(pick.inputSerial, input + 1)
                            }
                            continuous = input != 0 && input + 1 == pick.inputSerial
                            input = pick.inputSerial
                            cursor = MotionCursor()
                        }
                        let elapsed = DisplayTiming.pairElapsed(at: tick, target: pick.timeSeconds, span: span,
                                                                lead: lead, clockedFPS: plan.sourceFPS)
                        let phase = continuous ? cursor.phase(elapsed: elapsed, span: span, plan: plan,
                                                              ordinal: input - 1, ready: true) : 1
                        let picture = Double(input - 1) + phase
                        XCTAssertGreaterThanOrEqual(picture, last)
                        // Include the one source interval of audio compensation.
                        XCTAssertLessThanOrEqual(tick - picture * span, 2 * span + 1e-6)
                        last = picture
                    }
                    XCTAssertGreaterThanOrEqual(input, 20)
                }
            }
        }
    }

    func testHighRefreshPickupKeepsTheOriginalUnderTheCompensatedClock() throws {
        // A 60 fps input is displayed one interval late during interpolation.
        // Miss a few 120 Hz ticks. Suppress synthetic work first, but keep a
        // recent original if the next draw can still catch up.
        let step = 1.0 / 60
        var frames = PlaybackFrames()
        for i in UInt64(2)...4 {
            var sample = try frame(i)
            sample.hasTarget = true
            frames.append(sample)
        }
        let now = 4 * step + 0.012
        XCTAssertEqual(frames.due(at: now, after: 2, rate: 1, interpolating: true)?.inputSerial, 3)
        XCTAssertEqual(frames.due(at: now, after: 1, rate: 1, interpolating: true)?.inputSerial, 3)
        // Resume at the next input as soon as it is due.
        XCTAssertEqual(frames.due(at: now, after: 3, rate: 1, interpolating: true)?.inputSerial, 4)
        var fifth = try frame(5)
        fifth.hasTarget = true
        frames.append(fifth)
        XCTAssertEqual(frames.due(at: now + 0.5 * step, after: 3, rate: 1,
                                  interpolating: true)?.inputSerial, 4)
        XCTAssertEqual(frames.due(at: now + step, after: 4, rate: 1, interpolating: true)?.inputSerial, 5)
    }

    func testExpiredMidpointCannotBlockRecoveryOrOpenAnEarlyPair() throws {
        let plan = MotionPlan(mode: .auto, nominalFPS: 60, displayHz: 120)
        let interval = 1.0 / 60
        var frames = PlaybackFrames()
        for (i, time) in [0.0, interval, 2 * interval].enumerated() {
            var input = try frame(UInt64(i + 883), time: time)
            input.hasTarget = true
            frames.append(input)
        }
        var cursor = MotionCursor()
        XCTAssertEqual(cursor.phase(elapsed: 0.010, span: interval, plan: plan, ordinal: 882, ready: true), 0)
        XCTAssertFalse(cursor.canAdvanceEarly)
        func pick(_ tick: Double) -> UInt64? {
            frames.due(at: tick, after: 883, rate: 1, interpolating: true, acceptEarlyPair: cursor.canAdvanceEarly,
                       lead: DisplayTiming.maximumLead)?.inputSerial
        }
        XCTAssertEqual(pick(interval - 0.001), 883)
        // A delayed draw missed the midpoint entirely. Both pictures are
        // now due, so this selection never advances a future pair.
        XCTAssertEqual(pick(interval + 0.026393), 884)
    }

    func testRecoveryShowsTheSelectedOriginalOnVariableCadence() throws {
        let plan = MotionPlan(mode: .auto, nominalFPS: 60, displayHz: 120)
        var frames = PlaybackFrames()
        for (i, time) in [0.0, 0.027, 0.043666667].enumerated() {
            var input = try frame(UInt64(i + 4), time: time)
            input.hasTarget = true
            frames.append(input)
        }
        let previous = try XCTUnwrap(frames.due(at: 0, after: 0, rate: 1))
        let tick = 0.0525
        let next = try XCTUnwrap(frames.due(at: tick, after: 4, rate: 1, interpolating: true))
        XCTAssertEqual(next.inputSerial, 5)
        XCTAssertTrue(next.follows(previous, rate: 1))
        let span = next.timeSeconds - previous.timeSeconds
        for lead in [0.0, DisplayTiming.maximumLead] {
            var cursor = MotionCursor()
            let elapsed = DisplayTiming.pairElapsed(at: tick, target: next.timeSeconds, span: span,
                                                    lead: lead, clockedFPS: plan.sourceFPS)
            XCTAssertEqual(cursor.phase(elapsed: elapsed, span: span, plan: plan,
                                        ordinal: previous.inputSerial, ready: false), 1)
            // Neither a lookahead nor an unclocked arrival is a deadline.
            let early = DisplayTiming.pairElapsed(at: next.timeSeconds + 0.016, target: next.timeSeconds,
                                                  span: span, lead: lead, clockedFPS: plan.sourceFPS)
            XCTAssertLessThan(early, span)
            XCTAssertLessThan(DisplayTiming.pairElapsed(at: tick, target: next.timeSeconds,
                                                        span: span, lead: lead, clockedFPS: nil), span)
        }
    }

    func testCatchUpDoesNotCrossAnUnconfirmedChangeOfCadence() throws {
        let pixels = try buffer()
        for earlier in [1.0 / 30, nil] {
            var frames = PlaybackFrames()
            for (i, time) in [0.0, 0.027, 0.043666667].enumerated() {
                let id = UInt64(4 + i)
                frames.append(MPVPlayer.Frame(pixelBuffer: pixels, timeSeconds: time,
                    arrivalHostTime: time - 0.01, nominalInterval: i < 2 ? earlier : 1.0 / 60,
                    serial: id, inputSerial: id, redraw: false, generation: 1, hasTarget: true))
            }
            XCTAssertEqual(frames.due(at: 0.0525, after: 4, rate: 1, interpolating: true)?.inputSerial, 6)
        }
    }

    func testRecoveryRequiresClockedAdjacentPicturesAndSpareRefreshes() throws {
        var frames = PlaybackFrames()
        var prior = try frame(5)
        var latest = try frame(6)
        let now = latest.timeSeconds + 0.012
        func pickup(after input: UInt64 = 4, at time: Double? = nil, hz: Int = 120,
                    rate: Double = 1, interpolating: Bool = true) -> UInt64? {
            frames.due(at: time ?? now, after: input, rate: rate, interpolating: interpolating,
                       displayHz: hz)?.inputSerial
        }
        frames.append(prior)
        latest.hasTarget = true
        frames.append(latest)
        XCTAssertEqual(pickup(), 6)
        prior.hasTarget = true
        frames.clear()
        frames.append(prior)
        frames.append(latest)
        XCTAssertEqual(pickup(), 5)
        XCTAssertEqual(pickup(after: 0), 6)
        XCTAssertEqual(pickup(after: 2), 6)
        XCTAssertEqual(pickup(at: now + 0.01), 6)
        XCTAssertEqual(pickup(hz: 60), 6)
        XCTAssertEqual(pickup(hz: 90), 6)
        XCTAssertEqual(pickup(rate: 1.25), 6)
        XCTAssertEqual(pickup(interpolating: false), 6)
        // Adjacent sequence numbers cannot bridge an implausible timestamp.
        var short = try frame(6, time: prior.timeSeconds + 0.003)
        short.hasTarget = true
        frames.clear()
        frames.append(prior)
        frames.append(short)
        XCTAssertEqual(pickup(), 6)
        latest.hasTarget = false
        frames.append(latest)
        XCTAssertEqual(pickup(), 6)
        var changed = try frame(7, generation: 2)
        changed.hasTarget = true
        frames.append(changed)
        XCTAssertEqual(pickup(after: 5, at: now + 1.0 / 60), 7)
        frames.clear()
        frames.append(prior)
        var redraw = try frame(7, time: latest.timeSeconds, redraw: true)
        redraw.hasTarget = true
        frames.append(redraw)
        XCTAssertEqual(pickup(), 6)
    }

    func testWindowPreservesNextDueFrameWithoutEarlyPresentationOrBacklog() throws {
        var frames = PlaybackFrames()
        frames.append(try frame(1))
        frames.append(try frame(2))
        frames.append(try frame(3))
        XCTAssertEqual(frames.latest?.serial, 3)
        XCTAssertEqual(frames.due(at: 0.046, after: 1, rate: 1)?.serial, 2)
        XCTAssertEqual(frames.due(at: 0.046, after: 2, rate: 1)?.serial, 2)
        XCTAssertEqual(frames.due(at: 0.051, after: 1, rate: 1)?.serial, 2)
        XCTAssertEqual(frames.due(at: 0.051, after: 2, rate: 1)?.serial, 3)
        XCTAssertEqual(frames.due(at: 0.082, after: 1, rate: 1)?.serial, 3)
        frames.append(try frame(4, time: 0.05, redraw: true))
        XCTAssertEqual(frames.due(at: 0.052, after: 3, rate: 1)?.serial, 4)
        frames.append(try frame(5, time: 1, generation: 2))
        XCTAssertNil(frames.due(at: 0.90, after: 3, rate: 1))
        XCTAssertEqual(frames.due(at: 1, after: 3, rate: 1)?.serial, 5)
        frames.clear()
        XCTAssertNil(frames.latest)
    }

    func testEarlyPairIsNotReversedByARepeatedDrawBeforeItsTarget() throws {
        var frames = PlaybackFrames()
        frames.append(try frame(1))
        frames.append(try frame(2))
        let tick = 2.0 / 60 - 0.001
        XCTAssertEqual(frames.due(at: tick, after: 1, rate: 1, interpolating: true)?.inputSerial, 2)
        frames.append(try frame(3))
        XCTAssertEqual(frames.due(at: tick + 0.0002, after: 2, rate: 1)?.inputSerial, 2)
        XCTAssertEqual(frames.due(at: tick + 0.0004, after: 2, rate: 1)?.inputSerial, 2)
    }

    func testPauseKeepsDueFrameUntilResumeButAllowsRedrawAndPausedSeek() throws {
        var frames = PlaybackFrames()
        frames.append(try frame(1))
        frames.append(try frame(2))
        let tick = 1.9 / 60
        XCTAssertEqual(frames.paused(at: tick)?.serial, 1)
        frames.append(try frame(3))
        frames.append(try frame(4))
        XCTAssertEqual(frames.paused(at: 5)?.serial, 1)
        XCTAssertEqual(frames.due(at: 5, after: 1, rate: 1)?.serial, 4)
        XCTAssertEqual(frames.paused(at: 5)?.serial, 4)
        frames.append(try frame(5, time: 4.0 / 60, redraw: true))
        XCTAssertEqual(frames.paused(at: 6)?.serial, 5)
        frames.clear()
        XCTAssertNil(frames.paused(at: 6))
        frames.append(try frame(6, time: 9, generation: 2))
        XCTAssertEqual(frames.paused(at: 6)?.serial, 6, "A paused seek has no running wall clock")
    }

    func testSourceOnlyClockedDrawsSurviveWorstCaseSixtyHzPhase() throws {
        let image = try buffer()
        let span = 1.0 / 60
        var worst = 120
        for phase in -40...40 {
            var frames = PlaybackFrames()
            var input: UInt64 = 0, published: UInt64 = 0
            var taken = 0
            for i in 0..<121 {
                let jitter = (i.isMultiple(of: 2) ? 0.0009 : -0.0009)
                let tick = Double(i + 2) * span + Double(phase) * 0.0001 + jitter
                while Double(published + 1) * span < tick + 0.011 {
                    published += 1
                    let t = Double(published) * span
                    frames.append(MPVPlayer.Frame(pixelBuffer: image, timeSeconds: t, arrivalHostTime: t - 0.011,
                                                  nominalInterval: span, serial: published, inputSerial: published,
                                                  redraw: false, generation: 1, hasTarget: true))
                }
                let frame = try XCTUnwrap(frames.due(at: tick, after: input, rate: 1, displayHz: 60, scheduledSource: true))
                if input != frame.inputSerial, i > 0 { taken += 1 }
                input = frame.inputSerial
            }
            worst = min(worst, taken)
        }
        XCTAssertGreaterThanOrEqual(worst, 119)
    }

    func testMatchingRatesUseOnlyClockedLookaheadWithAnAlreadySeenPredecessor() throws {
        var frames = PlaybackFrames()
        frames.append(try frame(1))
        frames.append(try frame(2))
        let tick = 2.0 / 60 - 0.001
        XCTAssertEqual(frames.due(at: tick, after: 1, rate: 1, scheduledSource: true)?.serial, 1)
        var timed = try frame(2)
        timed.hasTarget = true
        frames.append(timed)
        XCTAssertEqual(frames.due(at: tick - 0.002, after: 1, rate: 1, scheduledSource: true)?.serial, 1)
        XCTAssertEqual(frames.due(at: tick, after: 0, rate: 1, scheduledSource: true)?.serial, 1)
        XCTAssertEqual(frames.due(at: tick, after: 1, rate: 1)?.serial, 1)
        XCTAssertEqual(frames.due(at: tick, after: 1, rate: 1, scheduledSource: true)?.serial, 2)
        XCTAssertEqual(frames.paused(at: tick)?.serial, 1)
    }

    func testSaturatedDisplayResynchronizesAfterMissingADraw() throws {
        var frames = PlaybackFrames()
        frames.append(try frame(1))
        frames.append(try frame(2))
        var last: UInt64 = 1
        for serial: UInt64 in 3...8 {
            frames.append(try frame(serial))
            let tick = Double(serial) / 60 + 0.001
            let taken = try XCTUnwrap(frames.due(at: tick, after: last, rate: 1, displayHz: 60))
            XCTAssertEqual(taken.inputSerial, serial)
            last = taken.inputSerial
        }
    }

    func testWindowRetainsOnlyThreeFramesAndSkipsNonadjacentInputs() throws {
        var frames = PlaybackFrames()
        weak var retired: AnyObject?
        try autoreleasepool {
            let first = try frame(1)
            retired = first.pixelBuffer
            frames.append(first)
        }
        for i: UInt64 in 2...12 { frames.append(try frame(i)) }
        XCTAssertNil(retired)
        let next = try frame(13)
        XCTAssertTrue(next.follows(try XCTUnwrap(frames.latest), rate: 1))
        XCTAssertFalse(next.follows(try frame(11), rate: 1))
        XCTAssertFalse(next.follows(try frame(12, generation: 3), rate: 1))
        XCTAssertFalse(next.follows(try frame(12, time: 0.1), rate: 1))
        XCTAssertFalse(try frame(13, redraw: true).follows(frame(12), rate: 1))
    }

    func testSceneCutRejectsColorAndLevelChangesNotSmallCaption() throws {
        let a = try buffer(), b = try buffer(0xffff0000)
        XCTAssertTrue(SceneChange.isCut(a, b))
        XCTAssertTrue(try SceneChange.isCut(buffer(0xff040404), buffer(0xffeeeeee)))
        XCTAssertFalse(try SceneChange.isCut(a, buffer(patch: true)))
        XCTAssertFalse(try SceneChange.isCut(a, buffer(0xff0907f0)))
    }

    func testFlowAdmissionReservesTimeForTheNextPair() {
        var cost = FlowCost()
        let span = 1.0 / 60
        XCTAssertFalse(cost.canStart(wait: 0, remaining: 0, span: span))
        XCTAssertTrue(cost.canStart(wait: 0, remaining: 0.020, span: span))
        for _ in 0..<5 { cost.record(0.017) }
        XCTAssertFalse(cost.canStart(wait: 0.012, remaining: 0.012, span: span))
        XCTAssertTrue(cost.canStart(wait: 0, remaining: 0.022, span: span))
        cost.record(0.9)
        XCTAssertTrue(cost.canStart(wait: 0, remaining: 0.016, span: span))
        for _ in 0..<12 { cost.record(0.006) }
        XCTAssertTrue(cost.canStart(wait: 0.003, remaining: 0.011, span: span))
        XCTAssertTrue(cost.canStart(wait: 2, remaining: .infinity, span: 1))
    }

    func testBoundedQueueKeepsNewestPairAndRejectsExpiredAndRetiredResults() async throws {
        let target = DispatchQueue(label: "test.motion.deadlines")
        let estimator = OpticalFlowEstimator(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()), targetQueue: target)
        let a = try buffer(), b = try buffer(0xffff0000)
        func request(_ serial: UInt64, deadline: Double = .infinity, cut: Bool = false) {
            estimator.requestFlow(previous: a, current: cut ? b : a, previousTime: Double(serial) - 1,
                                  currentTime: Double(serial), serial: serial, deadline: deadline)
        }
        func drain() async {
            await withCheckedContinuation { done in estimator.afterPending { done.resume() } }
        }
        target.suspend()
        for i: UInt64 in 1...60 { request(i, cut: true) }
        target.resume()
        await drain()
        XCTAssertNil(estimator.outcome(serial: 59))
        XCTAssertEqual(estimator.outcome(serial: 60)?.status, .cut)
        XCTAssertLessThanOrEqual(estimator.takeMeasurements().attempts, 2)
        request(61, deadline: CACurrentMediaTime() - 0.1)
        await drain()
        XCTAssertEqual(estimator.outcome(serial: 61)?.status, .expired)
        XCTAssertNil(estimator.latestResult)
        target.suspend()
        request(62, cut: true)
        estimator.reset(releaseBuffers: true)
        request(63, cut: true)
        target.resume()
        await drain()
        XCTAssertNil(estimator.outcome(serial: 62))
        XCTAssertEqual(estimator.outcome(serial: 63)?.status, .cut)
        XCTAssertEqual(estimator.takeMeasurements().cuts, 1)
    }

    func testRetiredReceiverCannotPostAfterSeek() async throws {
        let estimator = OpticalFlowEstimator(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()))
        let feed = estimator.makeFeed(generation: 1, plan: .init(mode: .x2, nominalFPS: 60, displayHz: 120),
                                      rate: 1, load: 0)
        estimator.reset()
        feed.receive(previous: try frame(1), current: try frame(2))
        await withCheckedContinuation { done in estimator.afterPending { done.resume() } }
        XCTAssertEqual(estimator.takeMeasurements().requests, 0)
    }

    func testFeedbackSeparatesGPUCompletionsPresentationAndRepeats() {
        let counters = MotionFeedback()
        let real = MotionFeedback.Identity(input: 50, phase: 0)
        let mid = MotionFeedback.Identity(input: 50, phase: 0.5)
        counters.complete(real, generated: nil, gpu: 0.003, success: true)
        counters.complete(mid, generated: .metalFX, gpu: 0.005, success: true)
        counters.complete(mid, generated: nil, gpu: 0.001, success: true)
        counters.complete(.init(input: 51, phase: 0.5), generated: .warp, gpu: 0, success: false)
        XCTAssertEqual(counters.present(real, submitted: 0.99, presented: 1.0, target: 0.987), .real)
        XCTAssertEqual(counters.present(mid, submitted: 1, presented: 0, target: 1), .missing)
        XCTAssertEqual(counters.present(mid, submitted: 1.01, presented: 1.02, target: 1.013), .generated)
        XCTAssertEqual(counters.present(mid, submitted: 1.02, presented: 1.03, target: 1.013), .repeated)
        let window = counters.take()
        XCTAssertEqual(window.completed, 3)
        XCTAssertEqual(window.failures, 1)
        XCTAssertEqual(window.metalFX, 1)
        XCTAssertEqual(window.warp, 0)
        XCTAssertEqual(window.repeats, 1)
        XCTAssertEqual(window.presented, 3)
        XCTAssertEqual(window.presentedReal, 1)
        XCTAssertEqual(window.presentedSynth, 1)
        XCTAssertEqual(window.clockError.mean ?? 0, 0.010, accuracy: 0.00001)
        XCTAssertEqual(window.latePresentations, 0)
        XCTAssertEqual(window.notPresented, 1)
        XCTAssertEqual(window.gpu.mean ?? 0, 0.004, accuracy: 0.0001)
        counters.complete(mid, generated: nil, gpu: 0.001, success: true)
        XCTAssertEqual(counters.take().repeats, 1)
        XCTAssertEqual(counters.present(real, submitted: 2, presented: 2.10, target: 2), .real)
        XCTAssertEqual(counters.take().latePresentations, 1)
        _ = counters.present(mid, submitted: 2.2, presented: 2.21)
        XCTAssertNil(counters.take().clockError.mean)
    }

    func testVisibilityGapRetiresFeedbackAndDoesNotBecomeAMotionDrop() throws {
        let scheduler = MotionScheduler(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()), pressure: PicturePressure())
        var settings = Renderer.RenderSettings(display: DisplayGeometry(maximumFPS: 120), motionMode: .x2,
                                               isPlaying: true, outputDrops: 0, visibilityID: UUID())
        XCTAssertTrue(try scheduler.configure(frame(1), settings: settings, now: 1))
        let stale = scheduler.feedback
        settings.visibilityID = UUID()
        settings.outputDrops = 22
        XCTAssertTrue(try scheduler.configure(frame(301), settings: settings, now: 6))
        XCTAssertEqual(scheduler.readout?.interval, 0)
        XCTAssertFalse(stale === scheduler.feedback)
        stale.present(.init(input: 1, phase: 0), submitted: 1, presented: 6.1, target: 1)
        for index in 1...61 {
            _ = try scheduler.configure(frame(301 + UInt64(index)), settings: settings,
                                        now: 6 + Double(index) / 60)
        }
        let sample = try XCTUnwrap(scheduler.readout)
        XCTAssertEqual(sample.missed, 0)
        XCTAssertEqual(sample.mpvDrops, 0)
        XCTAssertEqual(sample.frames.presented, 0)
        XCTAssertEqual(sample.inputs, 60)
    }

    func testHiddenInputsDoNotForceAnAutoPictureReduction() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let adaptive = AdaptivePicture(device: device, library: Renderer.loadShaderLibrary(device: device))
        let motion = MotionPlan(mode: .off, nominalFPS: 60, displayHz: 120)
        let size = PixelSize(1280, 720)
        var settings = Renderer.RenderSettings(picture: PictureRequest(image: .auto, scale: .auto, strength: 0.65),
                                               isPlaying: true, outputDrops: 0)
        // A brief visible burst between long hidden intervals cannot
        // establish either of the two overload windows needed to reduce.
        var initialLevel: Int?
        for burst in 0..<4 {
            settings.visibilityID = UUID()
            settings.outputDrops = Int64(10 * burst)
            for index in 0..<3 {
                _ = adaptive.resolve(settings: settings, source: size, drawable: size, generation: 1,
                                     inputSerial: UInt64(300 * burst + index), nominalInterval: 1 / 60,
                                     metalFX: true, motion: motion, motionLevel: 0,
                                     now: Double(burst) * 5 + Double(index) / 60)
            }
            if initialLevel == nil { initialLevel = adaptive.level }
            XCTAssertEqual(adaptive.level, initialLevel)
        }
    }

    func testNativeOverrunsRetireFeedbackAndPublishTheChangedBudgetImmediately() throws {
        let scheduler = MotionScheduler(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()), pressure: PicturePressure())
        let settings = Renderer.RenderSettings(display: DisplayGeometry(maximumFPS: 120), motionMode: .x2,
                                                isPlaying: true)
        XCTAssertTrue(try scheduler.configure(frame(1), settings: settings, now: 1))
        let old = scheduler.feedback
        let id = MotionFeedback.Identity(input: 1, phase: 0.5)
        for input: UInt64 in 1...2 {
            old.complete(.init(input: input, phase: 0.5), generated: .warp, gpu: 0.025, success: true,
                         nativeBudget: 1.0 / 60)
        }
        XCTAssertTrue(try scheduler.configure(frame(2), settings: settings, now: 1.1))
        let data = try XCTUnwrap(scheduler.readout)
        XCTAssertEqual(data.level, 1)
        XCTAssertEqual(data.sampledLevel, 0)
        XCTAssertTrue(data.transitioning)
        XCTAssertEqual(data.frames.generated, 2)
        XCTAssertFalse(scheduler.feedback === old)
        old.complete(id, generated: .metalFX, gpu: 0.03, success: true)
        old.present(id, submitted: 1.1, presented: 1.13)
        XCTAssertFalse(try scheduler.configure(frame(3), settings: settings, now: 2.15))
        XCTAssertEqual(scheduler.readout?.frames.metalFX, 0)
        XCTAssertEqual(scheduler.readout?.frames.presented, 0)
        XCTAssertEqual(scheduler.readout?.frames.nativeOverruns, 0)
        XCTAssertEqual(scheduler.level, 1)
    }

    func testSlowNativeWarmupIsDetectedWithoutCountingCopiesAsGenerated() {
        let feedback = MotionFeedback()
        let id = MotionFeedback.Identity(input: 5, phase: 0.5)
        feedback.complete(id, generated: .warp, gpu: 0.028, success: true, nativeBudget: 1 / 60)
        XCTAssertFalse(feedback.nativeStalled)
        feedback.complete(.init(input: 6, phase: 0), generated: nil, gpu: 0.023, success: true)
        XCTAssertFalse(feedback.nativeStalled)
        feedback.complete(.init(input: 7, phase: 0.5), generated: .warp, gpu: 0.025,
                          success: true, nativeBudget: 1 / 60)
        XCTAssertTrue(feedback.nativeStalled)
        let sample = feedback.take()
        XCTAssertEqual(sample.nativePasses, 2)
        XCTAssertEqual(sample.nativeOverruns, 2)
        XCTAssertEqual(sample.metalFX, 0)
        XCTAssertEqual(sample.generated, 2)
        XCTAssertFalse(feedback.nativeStalled)
    }

    func testGPUAdmissionReservesTheLastAvailableSlotForSourceFrames() {
        let limit = FrameSubmissions()
        XCTAssertTrue(limit.decision(at: 0, period: 1.0 / 120).synthesize)
        limit.submitted(at: 1)
        XCTAssertTrue(limit.decision(at: 1.005, period: 1.0 / 120).synthesize)
        XCTAssertFalse(limit.decision(at: 1.014, period: 1.0 / 120).synthesize)
        limit.submitted(at: 1.015)
        XCTAssertFalse(limit.decision(at: 1.016, period: 1.0 / 120).synthesize)
        XCTAssertTrue(limit.decision(at: 1.016, period: 1.0 / 120).draw)
        limit.submitted(at: 1.017)
        XCTAssertFalse(limit.decision(at: 1.025, period: 1.0 / 120).draw)
        for i in 0..<3 { limit.finished(submittedAt: 1 + [0.015, 0, 0.017][i]) }
        XCTAssertTrue(limit.decision(at: 1.03, period: 1.0 / 120).synthesize)
    }
    func testStageTimestampsRequireAMatchingValidGPUClock() throws {
        func sample(_ a: UInt64, _ b: UInt64) -> Double? {
            GPUStageTimer.seconds(start: (100, 200), end: (1_000_100, 500_200), first: a, last: b)
        }
        XCTAssertNil(sample(0, 1200))
        XCTAssertNil(sample(300, UInt64.max))
        XCTAssertNil(sample(300, 200))
        XCTAssertNil(sample(300, 300))
        XCTAssertNil(sample(300, 600_000))
        XCTAssertNil(GPUStageTimer.seconds(start: (100, 200), end: (100, 250), first: 210, last: 230))
        XCTAssertEqual(try XCTUnwrap(sample(200, 500_200)), 0.001, accuracy: 1e-8)
    }

    func testGPUStageSamplesOnlyAfterCompletionAndRecyclesCounter() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        guard let timer = GPUStageTimer(device: device) else { throw XCTSkip("No Metal timestamp set") }
        let feedback = MotionFeedback()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let data = try XCTUnwrap(device.makeBuffer(length: 32 << 20, options: .storageModePrivate))
        for i in 0..<3 {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let ticket = try XCTUnwrap(timer.begin(on: command, now: Double(i)))
            let encoder = try XCTUnwrap(command.makeBlitCommandEncoder())
            encoder.fill(buffer: data, range: 0..<data.length, value: UInt8(i))
            encoder.endEncoding()
            timer.finish(ticket, on: command, feedback: feedback, stage: .interpolation)
            XCTAssertNil(timer.begin(on: command, now: Double(i + 1)))
            XCTAssertNil(feedback.take().interpolationGPU.mean)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let elapsed = try XCTUnwrap(feedback.take().interpolationGPU.mean)
            XCTAssertGreaterThan(elapsed, 0)
            XCTAssertLessThanOrEqual(elapsed, command.gpuEndTime - command.gpuStartTime + 0.0001)
        }
    }
    func testStageTimeIncludesActualComputePass() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        guard let timer = GPUStageTimer(device: device) else { throw XCTSkip("No Metal timestamp set") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = Renderer.loadShaderLibrary(device: device)
        let pipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "clearDepthKernel")))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 4096,
                                                                 height: 2048, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderWrite, .shaderRead]
        let output = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let feedback = MotionFeedback()
        var coverage = [Double]()
        for i in 0...4 {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let ticket = try XCTUnwrap(timer.begin(on: command, now: Double(i)))
            let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(output, index: 0)
            for _ in 0..<24 {
                encoder.dispatchThreadgroups(.init(width: 256, height: 128, depth: 1),
                                              threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
            }
            encoder.endEncoding()
            timer.finish(ticket, on: command, feedback: feedback, stage: .interpolation, output: output)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let seconds = try XCTUnwrap(feedback.take().interpolationGPU.mean)
            coverage.append(seconds / (command.gpuEndTime - command.gpuStartTime))
        }
        print("GPU compute coverage", coverage)
        XCTAssertGreaterThan(coverage.sorted()[2], 0.75)
    }
}
