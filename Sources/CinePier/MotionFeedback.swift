import Foundation
import Metal
import QuartzCore
import CinePierCore

/// The renderer replaces the whole feedback object on a seek or timing
/// change. Late GPU and display callbacks only reach the retired object.
final class MotionFeedback: @unchecked Sendable {
    struct Identity: Equatable, Sendable {
        let input: UInt64
        let phase: Double
    }

    struct Average: Sendable {
        private var sum = 0.0
        private var count = 0
        var mean: Double? { count == 0 ? nil : sum / Double(count) }

        mutating func add(_ value: Double?) {
            guard let value, value.isFinite, value >= 0 else { return }
            sum += value
            count += 1
        }
    }

    enum Presentation: Sendable { case real, generated, repeated, missing }

    struct Window: Sendable {
        var completed = 0, failures = 0, repeats = 0
        var metalFX = 0, warp = 0
        var nativePasses = 0, nativeOverruns = 0
        var presented = 0, presentedReal = 0, presentedSynth = 0, notPresented = 0
        var gpu = Average(), submitToPresent = Average(), clockError = Average()
        var latePresentations = 0
        var interpolationGPU = Average(), scalingGPU = Average()
        var generated: Int { metalFX + warp }
    }

    private let lock = NSLock()
    private var completed: Identity?
    private var presented: Identity?
    private var window = Window()

    var nativeStalled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return window.nativeOverruns >= 2
    }

    func complete(_ id: Identity, generated: Renderer.FrameKind?, gpu: Double, success: Bool,
                  nativeBudget: Double? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard success else { window.failures += 1; return }
        window.completed += 1
        if let nativeBudget {
            window.nativePasses += 1
            if gpu.isFinite && gpu > nativeBudget { window.nativeOverruns += 1 }
        }
        if completed == id {
            window.repeats += 1
        } else if gpu > 0 {
            window.gpu.add(gpu)
        }
        completed = id
        if generated == .metalFX { window.metalFX += 1 }
        if generated == .warp { window.warp += 1 }
    }

    /// Only a nonzero presentedTime identifies a presentation. Keep the
    /// last identity across windows so a cached redraw is still a repeat.
    @discardableResult
    func present(_ id: Identity, submitted: Double, presented time: Double,
                 target: Double? = nil) -> Presentation {
        lock.lock()
        defer { lock.unlock() }
        guard time.isFinite, time > 0 else { window.notPresented += 1; return .missing }
        window.presented += 1
        window.submitToPresent.add(time - submitted)
        guard presented != id else { return .repeated }
        presented = id
        if let target, target.isFinite {
            window.clockError.add(abs(time - target))
            if time - target > 0.075 { window.latePresentations += 1 }
        }
        if id.phase == 0 {
            window.presentedReal += 1
            return .real
        }
        window.presentedSynth += 1
        return .generated
    }

    func record(_ stage: GPUStageTimer.Stage, seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        switch stage {
        case .interpolation: window.interpolationGPU.add(seconds)
        case .scaling: window.scalingGPU.add(seconds)
        }
    }

    func take() -> Window {
        lock.lock()
        defer { lock.unlock() }
        let result = window
        window = Window()
        return result
    }
}

struct MotionReadout: Sendable {
    let sampledAt: Double
    let mode: MotionMode
    let nominalFPS: Double
    let screenHz: Int
    let plan: MotionPlan
    let level: Int
    let playing: Bool
    // Completions belong to the window just closed. The active plan
    // can already reflect a load transition triggered by that window.
    let sampledPlan: MotionPlan
    let sampledLevel: Int
    var transitioning: Bool { level != sampledLevel || plan != sampledPlan }
    let interval: Double
    let inputs: Int
    let missed: Int
    let mpvDrops: Int
    let flow: OpticalFlowEstimator.Measurements
    let frames: MotionFeedback.Window
    let timing: MotionTimings

    var engine: String {
        if frames.metalFX > 0 && frames.warp > 0 { return "MetalFX + Warp" }
        if frames.metalFX > 0 { return "MetalFX" }
        if frames.warp > 0 { return "Warp" }
        return !playing || !sampledPlan.enabled ? "inactive" : "waiting for motion data"
    }

    func perSecond(_ count: Int) -> Double? {
        interval > 0 ? Double(count) / interval : nil
    }
}

/// All durations are in host seconds. CPU encode costs are not GPU times.
struct MotionTimings: Sendable {
    var deferredDraws = 0, skippedPhases = 0
    // Pitched RGB surfaces bound this window, and the subset copied by the
    // non-IOSurface fallback. Neither counter estimates decoder bandwidth.
    var surfaceBytes = 0, uploadBytes = 0
    var surfaceDrops: UInt64?
    var boundarySkips: UInt64?
    var intermediateBytes: Int?
    var displayLead = 0.0
    var notificationToFrame = MotionFeedback.Average()
    var softwareRender = MotionFeedback.Average()
    var submissionAge = MotionFeedback.Average()
    var interpolationEncode = MotionFeedback.Average()
    var scaleEncode = MotionFeedback.Average()
}

/// Estimate a small part of compositor latency from the previous real
/// presentation window. This never changes mpv's clock or audio offset.
/// Offline destinations and displays without presentation feedback get zero.
struct DisplayTiming {
    static let maximumLead = 0.006
    private(set) var lead = 0.0

    /// Keep MTKView, the timed-source prefetch decision and the motion
    /// scheduler on the same cadence, including saved Auto on HDR.
    static func drawRate(screenHz: Int, sourceFPS: Double, mode: MotionMode, bypass: Bool) -> Int {
        let limit = screenHz > 0 ? min(MotionPlan.renderLimit, screenHz) : MotionPlan.renderLimit
        let motion = !bypass && mode != .off
        return motion || sourceFPS > 60 * 1.0011 ? limit : min(60, limit)
    }

    /// A slow drawable can leave one more tick before the pair expires.
    /// The lead may move its midpoint earlier, but only the real playback
    /// clock can expire the pair. Never replace the last viable midpoint
    /// with an early endpoint, or resurrect a slot after the deadline.
    static func pairElapsed(at tick: Double, target: Double, span: Double, lead: Double,
                            clockedFPS: Double?) -> Double {
        let elapsed = tick - target
        // A variable-rate pair can be longer than the nominal audio
        // offset. Once its clocked endpoint is due, a fresh cursor must
        // show that original even on its very first draw. Only raw time
        // can expire the pair, never the compositor lead.
        if let fps = clockedFPS, fps.isFinite, fps > 0, elapsed >= 1 / fps {
            return max(elapsed, span)
        }
        guard lead.isFinite, lead > 0, span.isFinite, span > 0, elapsed < span else { return elapsed }
        return min(span.nextDown, elapsed + min(lead, maximumLead))
    }

    static func drawableCount(screenHz: Int, source: PixelSize?) -> Int {
        // On the 180 Hz display two buffers helped UHD, while three kept
        // lower-resolution upscaling moving. At 120 Hz two starved native FI.
        guard screenHz >= MotionPlan.renderLimit * 3 / 2, let source, source.valid,
              source.width * source.height >= 3840 * 2160 else { return 3 }
        return 2
    }

    mutating func observe(_ sample: MotionFeedback.Window, plan: MotionPlan, screenHz: Int? = nil) {
        guard (screenHz ?? plan.displayHz) >= 120, plan.uniformMidpoints || !plan.enabled,
              plan.sourceFPS > 0, plan.sourceFPS <= 60.1, sample.presented >= 12,
              sample.notPresented * 50 <= sample.presented, sample.failures == 0,
              sample.clockError.mean != nil, let latency = sample.submitToPresent.mean,
              latency >= (lead > 0 ? 0.008 : 0.010), latency < 0.075 else {
            lead = 0
            return
        }
        lead = min(Self.maximumLead, 0.75 / plan.targetFPS)
    }
}

/// Count work until the GPU signals completion, independently of how many
/// drawable objects the window server is willing to return. No CPU waits.
final class FrameSubmissions: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight: [Double] = []

    func decision(at now: Double, period: Double) -> (draw: Bool, synthesize: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let late = inFlight.first.map { now - $0 > period * 1.25 } ?? false
        return (inFlight.count < 3, inFlight.count < 2 && !late)
    }

    func submitted(at time: Double) {
        lock.lock()
        inFlight.append(time)
        lock.unlock()
    }

    func finished(submittedAt time: Double) {
        lock.lock()
        if let index = inFlight.firstIndex(of: time) { inFlight.remove(at: index) }
        lock.unlock()
    }
}
