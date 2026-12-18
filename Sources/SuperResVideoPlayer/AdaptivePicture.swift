import Foundation
import Metal
import SuperResCore

/// Sent only on a plan, format or source change. GPU telemetry stays out
/// of the menu publisher and the per-frame SwiftUI invalidation path.
struct PictureReadout: Equatable, Sendable {
    let input: PixelSize
    let output: PixelSize
    let plan: PicturePlan
    let load: Int
    let scalerCreations: Int
}

/// Owned by Renderer on the draw thread. Completions capture only a
/// RenderFeedback instance and the optional per-sample GPU counters.
final class AdaptivePicture {
    private let device: MTLDevice
    let pressure = PicturePressure()
    private let probe: DetailProbe?
    private var mailbox = RenderFeedback()
    private var load = QualityLoad()
    private var stabilizer = ScaleStabilizer()
    private var lastWindow: Double = 0
    private var lastProbe = -Double.infinity
    private var lineVotes = 0
    private var lineArt = false
    private var serial: UInt64?
    private var missed = 0
    private var inputs = 0
    private var decoderDrops: Int64?, outputDrops: Int64?
    private var observedFPS: Double = 30
    private(set) var gpuMilliseconds: Double?
    private(set) var level = 0

    private struct Epoch: Equatable {
        let generation: UInt64
        let input: PixelSize
        let image: ImageMode
        let scale: ScaleMode
        let interpolation: MotionMode
        let rate: Double
        let hdr: Bool
    }
    private var epoch: Epoch?
    private var playing = false
    private var visibilityID: UUID?

    init(device: MTLDevice, library: MTLLibrary) {
        self.device = device
        probe = DetailProbe(device: device, library: library)
    }

    func reset() {
        epoch = nil
        mailbox = RenderFeedback()
        stabilizer = ScaleStabilizer()
        load = QualityLoad()
        lineArt = false
        lineVotes = 0
        lastProbe = -Double.infinity
        observedFPS = 30
        gpuMilliseconds = nil
    }

    private func countDrops(_ count: Int64?, last: Int64?) -> Int {
        guard let count, let last, count > last, last >= 0 else { return 0 }
        return Int(min(1000, count - last))
    }

    func resolve(settings: Renderer.RenderSettings, source: PixelSize, drawable: PixelSize,
                 generation: UInt64, inputSerial: UInt64, nominalInterval: Double?,
                 metalFX: Bool, motion: MotionPlan, motionLevel: Int, now: Double) -> PicturePlan {
        let request = settings.picture
        let current = Epoch(generation: generation, input: source, image: request.image, scale: request.scale,
                            interpolation: settings.motionMode, rate: settings.rate,
                            hdr: settings.hdrSource)
        let newEpoch = epoch != current
        if newEpoch {
            reset()
            epoch = current
        }
        // Retire old completion feedback and skip the hidden interval.
        // Retain the stabilized scale and the user's current quality plan.
        if newEpoch || playing != settings.isPlaying || visibilityID != settings.visibilityID {
            visibilityID = settings.visibilityID
            gpuMilliseconds = nil
            mailbox = RenderFeedback()
            playing = settings.isPlaying
            lastWindow = now
            serial = nil
            inputs = 0
            missed = 0
            decoderDrops = settings.decoderDrops
            outputDrops = settings.outputDrops
        }
        if playing && inputSerial != serial {
            if let serial, inputSerial > serial {
                missed += Int(min(1000, inputSerial - serial - 1))
            }
            inputs += 1
            serial = inputSerial
        }

        let interval = now - lastWindow
        if newEpoch || interval >= 0.8 {
            let window = mailbox.take()
            if interval >= 0.8, playing, inputs > 2 {
                observedFPS = Double(inputs) / interval / settings.rate
            }
            let sourceFPS = nominalInterval.map { 1 / $0 } ?? observedFPS
            let targetFPS = motion.targetFPS > 0 ? motion.targetFPS : sourceFPS * settings.rate
            let adjustPicture = !motion.enabled || motionLevel >= 2
            let dropped = countDrops(settings.decoderDrops, last: decoderDrops)
                + countDrops(settings.outputDrops, last: outputDrops)
            if playing { gpuMilliseconds = window.meanGPU }
            let stress = pressure.current(on: device)
            if request.automatic {
                // Keep sampling on recovery even when motion has first
                // priority for the next reduction.
                load.observe(now: now, gpuMilliseconds: playing ? window.meanGPU : nil,
                             targetFPS: targetFPS, missed: playing ? missed + dropped : 0,
                             pressure: window.failed ? .critical : stress, allowReduction: adjustPicture)
            }
            if let isLine = window.lineArt {
                // Require consecutive votes in both directions. A title
                // card or one cut must not switch the enhancement engine.
                lineVotes = isLine ? max(0, lineVotes) + 1 : min(0, lineVotes) - 1
                lineVotes = max(-3, min(2, lineVotes))
                if lineVotes == 2 { lineArt = true }
                if lineVotes == -3 { lineArt = false }
            }
            level = request.automatic ? load.level : 0
            decoderDrops = settings.decoderDrops
            outputDrops = settings.outputDrops
            inputs = 0
            missed = 0
            lastWindow = now
        }
        let fps = (nominalInterval.map { 1 / $0 } ?? observedFPS) * settings.rate
        var plan = PicturePlan.resolve(request, source: source, canvas: settings.display.canvas(drawable: drawable),
                                       fullScreen: settings.display.fullScreen, fps: fps, load: level,
                                       motionLoad: motionLevel, metalFX: metalFX, hdr: settings.hdrSource, lineArt: lineArt)
        plan.scale = stabilizer.choose(plan.scale, at: now, immediate: request.scale != .auto ||
                                       level >= 2 || !metalFX || settings.hdrSource)
        return plan
    }

    func measure(_ commands: MTLCommandBuffer, raw: MTLTexture, now: Double, processed: Bool,
                 health: CommandHealth) {
        guard let epoch else { return }
        guard playing else {
            if processed {
                commands.addCompletedHandler { command in
                    if command.status != .completed { health.markFailed() }
                }
            }
            return
        }
        var counters: MTLBuffer?
        if epoch.image == .auto, !epoch.hdr, now - lastProbe >= 0.9, processed, level < 2 {
            counters = probe?.encode(raw, on: commands)
            lastProbe = now
        }
        let sample = counters
        let feedback = mailbox
        commands.addCompletedHandler { command in
            let ok = command.status == .completed
            if !ok { health.markFailed() }
            let time = (command.gpuEndTime - command.gpuStartTime) * 1000
            feedback.record(milliseconds: time, processed: processed,
                            lineArt: ok ? sample.map(DetailProbe.isLineArt) : nil, success: ok)
        }
    }
}
