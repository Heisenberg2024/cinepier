import CoreVideo
import Metal
import QuartzCore
import CinePierCore

/// Owned exclusively by the draw delegate. The producer sees an immutable
/// feed. Neither queue ever waits on Vision or on a GPU completion.
final class MotionScheduler {
    private struct Epoch: Equatable {
        let generation: UInt64
        let mode: MotionMode
        let displayHz: Int
        let nominal: Double
        let size: PixelSize
        let rate: Double
        let playing: Bool
        let hdr: Bool
        let visibilityID: UUID?
    }

    private let device: MTLDevice
    private let pressure: PicturePressure
    let opticalFlow: OpticalFlowEstimator
    private var epoch: Epoch?
    private var budget = MotionBudget()
    private(set) var plan = MotionPlan(mode: .off, nominalFPS: 0, displayHz: 0)
    private(set) var feedback = MotionFeedback()
    private(set) var readout: MotionReadout?
    private(set) var feed: OpticalFlowEstimator.Feed?
    private var start: Double = 0
    private var inputs = 0, missed = 0
    private var previousInput: UInt64?
    private var decoderDrops: Int64?, outputDrops: Int64?
    var timing = MotionTimings()
    private(set) var displayTiming = DisplayTiming()
    var level: Int { budget.level }
    var currentVisibilityID: UUID? { epoch?.visibilityID }

    func preferNative(source: PixelSize) -> Bool {
        !budget.nativePaused && plan.preferNative(source: source, load: level)
    }

    init(device: MTLDevice, pressure: PicturePressure) {
        self.device = device
        self.pressure = pressure
        self.opticalFlow = OpticalFlowEstimator(device: device)
    }

    func reset() {
        epoch = nil
        feedback = MotionFeedback()
        readout = nil
        displayTiming = DisplayTiming()
        feed = nil
        opticalFlow.reset(releaseBuffers: true)
    }

    /// Returns true when the pair cursor and MetalFX history must be retired.
    func configure(_ frame: MPVPlayer.Frame, settings: Renderer.RenderSettings, now: Double) -> Bool {
        let hz = settings.display.maximumFPS
        let next = Epoch(generation: frame.generation, mode: settings.motionMode,
                         displayHz: hz > 0 ? hz : MotionPlan.renderLimit,
                         nominal: frame.nominalInterval.map { 1 / $0 } ?? 0,
                         size: PixelSize(CVPixelBufferGetWidth(frame.pixelBuffer), CVPixelBufferGetHeight(frame.pixelBuffer)),
                         rate: settings.rate, playing: settings.isPlaying, hdr: settings.hdrSource,
                         visibilityID: settings.visibilityID)
        let changed = epoch != next
        let previousPlan = plan
        let before = budget.level
        let nativeWasPaused = budget.nativePaused
        if changed {
            if epoch?.generation != next.generation || epoch?.mode != next.mode ||
                epoch?.displayHz != next.displayHz || epoch?.rate != next.rate ||
                epoch?.size != next.size || epoch?.nominal != next.nominal {
                budget = MotionBudget()
            }
            epoch = next
            previousInput = nil
            feedback = MotionFeedback()
            startWindow(settings, now: now)
        }
        if !changed && !budget.nativePaused && plan.uniformMidpoints && feedback.nativeStalled {
            budget.deferNative(now: now)
        }
        let interval = now - start
        // A fast native fallback can happen before the next full window.
        // Publish it now, without feeding a short sample into hysteresis.
        let sample = interval >= 1.0 || (!changed && nativeWasPaused != budget.nativePaused)
        let window = sample ? feedback.take() : MotionFeedback.Window()
        let flow = sample ? opticalFlow.takeMeasurements() : OpticalFlowEstimator.Measurements()
        let drops = increase(settings.decoderDrops, from: decoderDrops) + increase(settings.outputDrops, from: outputDrops)
        if interval >= 1.0 && next.playing && next.mode != .off && !next.hdr {
            let stress = window.failures > 0 ? .critical : pressure.current(on: device)
            // A result can arrive after the ideal phase but before the
            // actual display tick. Count lost opportunities, not that
            // harmless slack. Allow one in-flight boundary crossing.
            let expected = Int((Double(max(0, inputs - flow.cuts)) * (plan.ratio - 1)).rounded())
            let unserved = max(0, expected - window.generated - 1)
            // Cadence jitter by itself is not a compute bottleneck.
            // Only count unserved slots with corresponding evidence of
            // late Vision results, GPU admission or insufficient draws.
            let missingTicks = max(0, inputs + expected - window.completed)
            let delayed = min(unserved, flow.late + timing.skippedPhases + missingTicks)
            budget.observe(now: now, gpuSeconds: window.gpu.mean, targetFPS: plan.targetFPS,
                           inputs: inputs, missed: missed + drops + timing.deferredDraws + window.latePresentations,
                           requests: max(expected, flow.requests),
                           late: max(delayed, flow.missed), pressure: stress)
        }
        let reset = changed || before != budget.level || nativeWasPaused != budget.nativePaused
        if reset {
            displayTiming = DisplayTiming()
            if !changed { feedback = MotionFeedback() }
            let drawHz = DisplayTiming.drawRate(screenHz: next.displayHz, sourceFPS: next.nominal * next.rate,
                                                mode: next.mode, bypass: next.hdr)
            plan = MotionPlan(mode: next.hdr ? .off : next.mode, nominalFPS: next.nominal,
                              playbackRate: next.rate, displayHz: drawHz, load: budget.level)
            opticalFlow.reset(releaseBuffers: !plan.enabled)
            feed = plan.enabled && next.playing
                ? opticalFlow.makeFeed(generation: frame.generation, plan: plan, rate: next.rate, load: budget.level)
                : nil
        }
        if !reset, sample { displayTiming.observe(window, plan: plan, screenHz: next.displayHz) }
        if changed || sample {
            readout = MotionReadout(sampledAt: now, mode: next.mode, nominalFPS: next.nominal, screenHz: next.displayHz,
                                    plan: plan, level: level, playing: next.playing,
                                    sampledPlan: changed ? plan : previousPlan, sampledLevel: changed ? level : before,
                                    interval: interval, inputs: inputs, missed: missed, mpvDrops: drops,
                                    flow: flow, frames: window, timing: timing)
            startWindow(settings, now: now)
        }
        feed?.observeTick(now)
        if previousInput != frame.inputSerial {
            if let previousInput, frame.inputSerial > previousInput {
                missed += Int(min(1000, frame.inputSerial - previousInput - 1))
            }
            previousInput = frame.inputSerial
            inputs += 1
            if let notify = frame.notifiedAt { timing.notificationToFrame.add(frame.arrivalHostTime - notify) }
            if let render = frame.renderStartedAt { timing.softwareRender.add(frame.arrivalHostTime - render) }
        }
        return reset
    }

    private func startWindow(_ settings: Renderer.RenderSettings, now: Double) {
        timing = MotionTimings()
        timing.displayLead = displayTiming.lead
        start = now
        inputs = 0
        missed = 0
        decoderDrops = settings.decoderDrops
        outputDrops = settings.outputDrops
    }

    private func increase(_ value: Int64?, from last: Int64?) -> Int {
        guard let value, let last, value > last, last >= 0 else { return 0 }
        return Int(min(value - last, 1000))
    }
}
