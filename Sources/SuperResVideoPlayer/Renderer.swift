import Metal
import MetalKit
import MetalFX
import CoreVideo
import QuartzCore
import SuperResCore

/// MTKView delegate that:
///  1. Pulls the current video frame from the libmpv engine (`MPVPlayer`)
///     as a CVPixelBuffer.
///  2. Binds the shared IOSurface as a Metal texture.
///  3. Optionally synthesizes an in-between frame ("AI Frame Interpolation")
///     from the previous/current real frames using MetalFX (2x) or a custom
///     motion-compensated warp (3x) — see FrameInterpolator.swift and the
///     warpBlendKernel in Shaders.metal.
///  4. Optionally runs the result through a MetalFX spatial scaler ("Super
///     Resolution").
///  5. Draws the final texture to the drawable with a full-screen textured
///     triangle.
final class Renderer: NSObject, MTKViewDelegate {

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var presentation: VideoPresentation!
    private var clearDepthPipelineState: MTLComputePipelineState!
    private var warpBlendPipelineState: MTLComputePipelineState!
    private let colorTextures: PlaybackTextures

    // MARK: AI Image Enhancer (shared implementation with VideoExporter)
    private var enhancementProcessor: EnhancementProcessor?
    /// Retained so the enhancer can be rebuilt if the pixel format changes.
    private var shaderLibrary: MTLLibrary?

    private weak var playerViewModel: PlayerViewModel?

    // MARK: Thread-safe snapshot of UI state
    //
    // `draw(in:)` runs on MTKView's render thread, but PlayerViewModel's
    // `@Published` properties are written on main and aren't safe to read
    // off-main. `MetalVideoView.updateNSView` (main thread) pushes a
    // snapshot via `sync(with:)`; the render thread only ever reads the
    // lock-guarded copy.
    struct RenderSettings {
        var picture = PictureRequest(image: .off, scale: .off, strength: 0)
        var display = DisplayGeometry()
        var comparison = PictureComparison()
        var frameInterpolationMultiplier = 1
        var isPlaying = false
        var rate = 1.0
        var hdrSource = false
        var decoderDrops: Int64?
        var outputDrops: Int64?
        var frameSource: MPVPlayer?
        var sourceEpoch: UInt64 = 0
        var mediaID: UUID?
        /// True while mpv is emitting PQ rather than SDR — MetalFX needs to
        /// know, because its perceptual model assumes SDR-encoded input.
        var hdrOutputActive = false
        /// Pixel format of the frames mpv is producing. Carried in the
        /// snapshot rather than read from the engine per draw: that read
        /// takes the engine's state lock, which the render queue also holds
        /// while publishing frames, so it put avoidable contention on the
        /// hot path.
        var sourcePixelFormat: MTLPixelFormat = PipelineFormat.metal
    }
    // SwiftUI can briefly overlap old and new surfaces in a transition.
    // Never let two delegates encode into the same owned targets in parallel.
    private let drawGate = NSLock()
    private let settingsLock = NSLock()
    private var _settings = RenderSettings()

    /// Call from the main thread whenever the view model's state may have
    /// changed (SwiftUI's updateNSView is the natural hook).
    func sync(with viewModel: PlayerViewModel) {
        let source = viewModel.mpv.renderSource
        var snapshot = RenderSettings(
            picture: viewModel.pictureRequest,
            comparison: viewModel.comparison,
            frameInterpolationMultiplier: viewModel.frameInterpolationMultiplier,
            isPlaying: viewModel.isPlaying,
            rate: viewModel.playbackRate,
            // Do not process an unclassified first frame as SDR while
            // waiting for mpv's video-params event.
            hdrSource: viewModel.colorInfo?.isHDR ?? true,
            decoderDrops: viewModel.metrics.decoderDrops,
            outputDrops: viewModel.metrics.outputDrops,
            frameSource: viewModel.mpv,
            sourceEpoch: source.epoch,
            mediaID: viewModel.playbackState == .failed ? nil : viewModel.mediaSource?.id,
            hdrOutputActive: viewModel.hdrOutputActive,
            sourcePixelFormat: source.format
        )
        viewModel.mpv.setInterpolationEnabled(viewModel.frameInterpolationMultiplier > 1)
        settingsLock.lock()
        snapshot.display = _settings.display
        _settings = snapshot
        settingsLock.unlock()
    }

    func setDisplay(_ display: DisplayGeometry) {
        settingsLock.lock()
        _settings.display = display
        settingsLock.unlock()
    }

    private var settings: RenderSettings {
        settingsLock.lock()
        defer { settingsLock.unlock() }
        return _settings
    }

    // MARK: Super Resolution (MetalFX spatial scaler) state
    private var spatialScaler: SpatialPass?
    private var failedScale: (size: PixelSize, factor: Double, retryAt: Double)?
    private var scalerCreations = 0
    private var lastReadout: PictureReadout?
    private(set) var commandHealth = CommandHealth()
    private var bypassUntil = -Double.infinity
    private var adaptive: AdaptivePicture!
    private var metalFXUpscaleSupported: Bool = true
    /// Whether the live scaler was built for HDR input.
    private var scalerConfiguredForHDR = false
    /// Drawable format the current render pipeline state was built for. A
    /// pipeline state whose colour attachment doesn't match the drawable
    /// fails to encode.
    private var drawablePixelFormat: MTLPixelFormat = PipelineFormat.drawable

    /// Pixel format of the frames arriving from mpv (16-bit when this build
    /// of libmpv accepts it, else 8-bit). Every texture the renderer creates
    /// must match, or MetalFX and the compute kernels reject the mismatch.
    /// Sampled per draw from the settings snapshot's frame source.
    private var pipelinePixelFormat: MTLPixelFormat = PipelineFormat.metal

    // MARK: Frame Interpolation state
    private lazy var opticalFlow = OpticalFlowEstimator(device: device)
    private var frameInterpolator: FrameInterpolator
    private var warpOutputTexture: MTLTexture?
    private var lastWarpSize: (width: Int, height: Int) = (0, 0)
    private var metalFXInterpolationUsable = true
    private var motionEnabled = false

    /// The last two *real* decoded frames, kept alive together with their
    /// CVPixelBuffers (needed by Vision), scheduled host times and arrival
    /// times (needed to interpolate one frame behind the decoder).
    private struct FrameSample {
        let pixelBuffer: CVPixelBuffer
        let texture: MTLTexture
        let serial: UInt64
        let nominalInterval: Double?
        let itemTimeSeconds: Double
        let arrivalHostTime: Double
    }
    private var previousSample: FrameSample?
    private var currentSample: FrameSample?
    private var lastFrameSerial: UInt64 = 0
    private var lastInputSerial: UInt64 = 0
    private var lastMediaGeneration: UInt64?
    private var residentMediaID: UUID?
    private var loggedFirstFrame = false

    private struct ProcessingKey: Equatable {
        let serial: UInt64
        let phase: Double?
        let plan: PicturePlan
    }
    private var processedFrame: (key: ProcessingKey, texture: MTLTexture, plan: PicturePlan)?

    /// Caches the last synthesized in-between frame, keyed on the source
    /// pair's timestamps and the temporal phase. At 120Hz refresh with
    /// 24–30fps video, the same (pair, t) is requested for many consecutive
    /// display refreshes — without this, the (expensive) MetalFX
    /// interpolator or warp kernel would re-encode identical work each time.
    private var cachedInterpolation: (previousTime: Double, currentTime: Double, t: Double, texture: MTLTexture, kind: FrameKind)?

    // MARK: Pipeline statistics (verifying SR/interpolation actually run)

    /// What kind of frame ended up on screen for a given draw.
    // Optional integration/diagnostics sink. A callback means a GPU command
    // buffer finished. It makes no claim about physical display scan-out.
    struct CompletedFrame: Sendable {
        let inputSerial: UInt64
        let generated: FrameKind?
        let reusedProcessing: Bool
        let width: Int
        let height: Int
        let gpuSeconds: Double?
        let succeeded: Bool
    }
    private let observeFrame: (@Sendable (CompletedFrame) -> Void)?

    enum FrameKind: Sendable {
        case real        // decoded frame shown as-is
        case metalFX     // synthesized by MTLFXFrameInterpolator
        case warp        // synthesized by the custom warp kernel
    }
    private var lastResolvedKind: FrameKind = .real
    private var statReal = 0
    private var statMetalFX = 0
    private var statWarp = 0
    private var lastStatsPushTime = CACurrentMediaTime()

    /// Tracks live renderer instances. Each owns Metal resources, a texture
    /// cache and an optical-flow estimator, so more than one alive at a time
    /// means SwiftUI is recreating the view and multiplying work.
    private static let instanceLock = NSLock()
    private static var activeInstanceCount = 0
    private static var nextInstanceID = 0
    private let instanceID: Int

    private static func registerInstance() -> (id: Int, active: Int) {
        instanceLock.lock()
        defer { instanceLock.unlock() }
        nextInstanceID += 1
        activeInstanceCount += 1
        return (nextInstanceID, activeInstanceCount)
    }

    private static func unregisterInstance() {
        instanceLock.lock()
        activeInstanceCount = max(0, activeInstanceCount - 1)
        instanceLock.unlock()
    }

    /// Kept as a canary: more than one renderer means SwiftUI is rebuilding
    /// the video view and multiplying Metal resources (see MetalVideoView's
    /// RendererStore, which exists to prevent exactly that).
    init(device: MTLDevice, playerViewModel: PlayerViewModel,
         observeFrame: (@Sendable (CompletedFrame) -> Void)? = nil) {
        self.observeFrame = observeFrame
        let registration = Self.registerInstance()
        self.instanceID = registration.id
        if registration.active > 1 {
            print("SuperResVideoPlayer: WARNING — renderer #\(registration.id) created while \(registration.active - 1) other renderer(s) remain alive.")
        }
        self.device = device
        self.colorTextures = PlaybackTextures(device: device)
        self.playerViewModel = playerViewModel
        guard let queue = device.makeCommandQueue() else {
            fatalError("SuperResVideoPlayer: could not create a Metal command queue.")
        }
        self.commandQueue = queue
        // Starts at the 16-bit format; draw(in:) rebuilds this and its
        // dependents if mpv reports it fell back to 8-bit.
        self.frameInterpolator = FrameInterpolator(device: device, pixelFormat: PipelineFormat.metal)
        super.init()

        buildPipelines()
        sync(with: playerViewModel) // initial snapshot (init runs on main)
    }

    deinit {
        Self.unregisterInstance()
    }

    /// Loads the shader library, handling both build systems:
    ///  - Xcode compiles the .metal resource into a default.metallib inside
    ///    the module bundle → `makeDefaultLibrary(bundle:)` finds it.
    ///  - Command-line `swift build` only *copies* Shaders.metal into the
    ///    resource bundle, so there's no metallib → read the source and
    ///    compile it at runtime with `makeLibrary(source:)`.
    /// Static so `VideoExporter` can reuse the same loader.
    static func loadShaderLibrary(device: MTLDevice) -> MTLLibrary {
        if let precompiled = try? device.makeDefaultLibrary(bundle: .module) {
            return precompiled
        }

        if let sourceURL = Bundle.module.url(forResource: "Shaders", withExtension: "metal") {
            do {
                let source = try String(contentsOf: sourceURL, encoding: .utf8)
                return try device.makeLibrary(source: source, options: nil)
            } catch {
                fatalError("SuperResVideoPlayer: failed to compile Shaders.metal at runtime: \(error)")
            }
        }

        if let fallback = device.makeDefaultLibrary() {
            return fallback
        }

        fatalError("SuperResVideoPlayer: could not load the Metal shader library from any source.")
    }

    private func buildPipelines() {
        let library = Self.loadShaderLibrary(device: device)
        self.shaderLibrary = library
        adaptive = AdaptivePicture(device: device, library: library)
        metalFXUpscaleSupported = MTLFXSpatialScalerDescriptor.supportsDevice(device)

        buildRenderPipeline()

        guard let clearDepthFn = library.makeFunction(name: "clearDepthKernel"),
              let warpBlendFn = library.makeFunction(name: "warpBlendKernel") else {
            fatalError("SuperResVideoPlayer: missing compute shader functions in Shaders.metal.")
        }

        do {
            clearDepthPipelineState = try device.makeComputePipelineState(function: clearDepthFn)
            warpBlendPipelineState = try device.makeComputePipelineState(function: warpBlendFn)
        } catch {
            fatalError("SuperResVideoPlayer: failed to build compute pipeline states: \(error)")
        }

        enhancementProcessor = EnhancementProcessor(device: device, library: library,
                                                   pixelFormat: pipelinePixelFormat)
    }

    /// Builds the render pipeline for `drawablePixelFormat`. Kept separate
    /// from `buildPipelines()` so any future drawable-format change can rebuild
    /// the colour attachment without recreating every compute pipeline.
    private func buildRenderPipeline() {
        guard let library = shaderLibrary,
              let presenter = VideoPresentation(device: device, library: library, format: drawablePixelFormat) else {
            fatalError("SuperResVideoPlayer: failed to build the video presentation pipeline.")
        }
        presentation = presenter
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Auto evaluates the actual drawable in draw(in:) and waits for a
        // stable discrete scale before replacing a scaler.
    }

    func draw(in view: MTKView) {
        guard drawGate.try() else { return }
        defer { drawGate.unlock() }
        let settings = self.settings
        guard let source = settings.frameSource else { return }
        if settings.mediaID != residentMediaID {
            if residentMediaID != nil { releaseMediaResources() }
            residentMediaID = settings.mediaID
            // A failed allocation at one size must not disable effects
            // for the next movie. Keep the hardware checks authoritative.
            let canScale = MTLFXSpatialScalerDescriptor.supportsDevice(device)
            let canInterpolate = MTLFXFrameInterpolatorDescriptor.supportsDevice(device)
            metalFXUpscaleSupported = canScale
            metalFXInterpolationUsable = canInterpolate
            reportSupportState()
        }

        // MetalFX colour-processing mode is baked into its descriptors.
        if settings.hdrOutputActive != scalerConfiguredForHDR {
            processedFrame = nil
            cachedInterpolation = nil
            scalerConfiguredForHDR = settings.hdrOutputActive
            spatialScaler = nil          // colour processing mode is baked in
            failedScale = nil
            adaptive.reset()
            // The Neural enhancer also owns a MetalFX scaler whose colour
            // processing mode is baked into its descriptor.
            if let library = shaderLibrary {
                enhancementProcessor = EnhancementProcessor(
                    device: device, library: library,
                    pixelFormat: pipelinePixelFormat,
                    hdrInput: settings.hdrOutputActive)
            }
        }

        // Rebuild textures if mpv falls back from 16-bit to 8-bit output.
        let sourceFormat = settings.sourcePixelFormat
        if sourceFormat != pipelinePixelFormat {
            processedFrame = nil
            cachedInterpolation = nil
            previousSample = nil
            currentSample = nil
            lastFrameSerial = 0
            opticalFlow.reset()
            frameInterpolator.resetHistory()
            pipelinePixelFormat = sourceFormat
            spatialScaler = nil
            failedScale = nil
            warpOutputTexture = nil
            adaptive.reset()
            lastWarpSize = (0, 0)
            // These bake the format into their MetalFX descriptors.
            frameInterpolator = FrameInterpolator(device: device, pixelFormat: sourceFormat)
            if let library = shaderLibrary {
                enhancementProcessor = EnhancementProcessor(device: device, library: library,
                                                           pixelFormat: sourceFormat,
                                                           hdrInput: settings.hdrOutputActive)
            }
        }

        let wantsMotion = settings.frameInterpolationMultiplier > 1
        if motionEnabled && !wantsMotion { releaseMotionResources() }
        motionEnabled = wantsMotion
        // A new movie may have produced its first frame before SwiftUI
        // updates the settings. Never pair it with the old SDR/HDR policy.
        let frame = settings.mediaID == nil ? nil : source.latestFrame(forLoad: settings.sourceEpoch)
        updateFrameHistory(frame: frame, interpolationEnabled: wantsMotion)

        if view.colorPixelFormat != drawablePixelFormat {
            drawablePixelFormat = view.colorPixelFormat
            buildRenderPipeline()
        }

        // Acquire presentation resources before encoding or caching GPU work.
        // Otherwise a missing drawable leaves cached textures uninitialized.
        guard let drawable = view.currentDrawable,
              let passDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        PlaybackTextures.retainUntilCompleted((previousSample, currentSample), by: commandBuffer)
        commandBuffer.label = "SuperResVideoPlayer.frame"

        let now = CACurrentMediaTime()
        if commandHealth.hasFailed {
            commandHealth = CommandHealth()
            bypassUntil = now + 1
            // The first interpolation command also initializes depth.
            // Discard all its targets, preserving only the source pair.
            discardMotionTargets()
            enhancementProcessor?.releaseTextures()
            spatialScaler = nil
        }
        let generatedBefore = statMetalFX + statWarp
        guard let frameTexture = resolveDisplayTexture(
            multiplier: settings.isPlaying ? max(1, settings.frameInterpolationMultiplier) : 1,
            commandBuffer: commandBuffer
        ) else {
            // No frame to show (startup, or a new file just loaded):
            // present a clear (black) frame so stale content doesn't linger.
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
                return
            }
            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
            return
        }

        // One source pair spans several display ticks. Cache only the
        // exact image we processed. In 3x mode the two generated phases
        // share the same warp texture, so object identity is insufficient.
        let generated = statMetalFX + statWarp > generatedBefore ? lastResolvedKind : nil
        let serial = frameTexture === previousSample?.texture ? previousSample?.serial : nil
        let input = PixelSize(frameTexture.width, frameTexture.height)
        let canvas = PixelSize(drawable.texture.width, drawable.texture.height)
        var plan = adaptive.resolve(settings: settings, source: input, drawable: canvas,
                                    generation: lastMediaGeneration ?? 0, inputSerial: lastInputSerial,
                                    nominalInterval: currentSample?.nominalInterval,
                                    metalFX: metalFXUpscaleSupported, now: now)
        if now < bypassUntil { plan = .original }
        if !prepareScaler(input: input, factor: plan.scale, now: now) { plan.scale = 1 }
        let processingKey = ProcessingKey(serial: serial ?? lastFrameSerial,
                                          phase: lastResolvedKind == .real ? nil : cachedInterpolation?.t,
                                          plan: plan)
        let cached = generated == nil && processedFrame?.key == processingKey ? processedFrame : nil
        var textureToDisplay = cached?.texture ?? frameTexture
        if let cached {
            plan = cached.plan
        } else {
            if plan.engine != .off,
               let enhanced = enhancementProcessor?.process(frameTexture, neural: plan.engine == .neural,
                                                            strength: plan.strength, upscaling: plan.scale > 1,
                                                            lineArt: plan.lineArt, commandBuffer: commandBuffer) {
                textureToDisplay = enhanced
                plan.engine = enhancementProcessor?.usedNeural == true ? .neural : .classic
            } else {
                enhancementProcessor?.releaseTextures()
                plan.engine = .off
                plan.strength = 0
                plan.lineArt = false
            }
            if let scaler = spatialScaler {
                if let scaled = scaler.encode(textureToDisplay, on: commandBuffer) {
                    textureToDisplay = scaled
                } else {
                    failedScale = (input, plan.scale, now + 5)
                    spatialScaler = nil
                    plan.scale = 1
                }
            }
        }
        adaptive.measure(commandBuffer, raw: currentSample?.texture ?? frameTexture, now: now,
                         processed: cached == nil, health: commandHealth)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            cachedInterpolation = nil
            processedFrame = nil
            commandBuffer.commit()
            return
        }
        // Hold and split never select another decoded frame or interpolation
        // phase. Keep processing warm so releasing the key is immediate.
        presentation.draw(encoder: encoder, original: frameTexture, enhanced: textureToDisplay,
                          canvas: CGSize(width: canvas.width, height: canvas.height),
                          comparison: settings.comparison)
        encoder.endEncoding()

        processedFrame = (processingKey, textureToDisplay, plan)
        let readout = PictureReadout(input: input, output: PixelSize(textureToDisplay.width, textureToDisplay.height),
                                     plan: plan, load: adaptive.level, scalerCreations: scalerCreations)
        updateStats(readout, settings: settings)
        if let observeFrame {
            let reused = cached != nil
            let serial = lastInputSerial
            let width = textureToDisplay.width, height = textureToDisplay.height
            commandBuffer.addCompletedHandler { buffer in
                let elapsed = buffer.gpuEndTime - buffer.gpuStartTime
                observeFrame(CompletedFrame(inputSerial: serial, generated: generated,
                                            reusedProcessing: reused, width: width,
                                            height: height, gpuSeconds: elapsed > 0 ? elapsed : nil,
                                            succeeded: buffer.status == .completed))
            }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    // MARK: Frame history / pull from mpv

    private func discardMotionTargets() {
        cachedInterpolation = nil
        processedFrame = nil
        frameInterpolator = FrameInterpolator(device: device, pixelFormat: pipelinePixelFormat)
        warpOutputTexture = nil
        lastWarpSize = (0, 0)
    }

    private func releaseMotionResources() {
        previousSample = nil
        discardMotionTargets()
        opticalFlow.reset(releaseBuffers: true)
        motionEnabled = false
    }

    // This renderer outlives individual media. Release on its drawing
    // thread. In-flight command buffers retain their own Metal resources
    // and the pixel buffers captured above. A seek keeps allocated targets.
    private func releaseMediaResources() {
        releaseMotionResources()
        currentSample = nil
        lastFrameSerial = 0
        lastMediaGeneration = nil
        spatialScaler = nil
        failedScale = nil
        scalerCreations = 0
        lastReadout = nil
        adaptive.reset()
        enhancementProcessor?.releaseTextures()
        colorTextures.removeAll()
    }

    private func updateFrameHistory(frame: MPVPlayer.Frame?, interpolationEnabled: Bool) {
        // mpv renders frames on its own dedicated queue; here we only pick
        // up the latest finished frame (never triggering mpv work from the
        // draw path — that caused menu-tracking deadlocks).
        guard let frame else {
            // Engine has no frame (a new file was just loaded) — drop our
            // history so the previous video's frames can't linger on screen.
            guard currentSample != nil || previousSample != nil else { return }
            previousSample = nil
            currentSample = nil
            cachedInterpolation = nil
            processedFrame = nil
            opticalFlow.reset()
            frameInterpolator.resetHistory()
            return
        }
        if lastMediaGeneration != frame.generation {
            // A seek retires the old completion token. Also retire any
            // motion targets whose depth initialization used that token.
            // The reusable spatial scaler is independent of video time.
            if lastMediaGeneration != nil { discardMotionTargets() }
            commandHealth = CommandHealth()
            bypassUntil = -Double.infinity
            previousSample = nil
            currentSample = nil
            opticalFlow.reset()
            statReal = 0
            statMetalFX = 0
            statWarp = 0
            lastStatsPushTime = CACurrentMediaTime()
            lastInputSerial = 0
            lastMediaGeneration = frame.generation
            lastReadout = nil
        }
        guard frame.serial != lastFrameSerial,
              let texture = colorTextures.texture(for: frame.pixelBuffer, format: pipelinePixelFormat) else {
            return
        }
        cachedInterpolation = nil
        lastFrameSerial = frame.serial
        // A redraw may have replaced a video frame before this draw.
        // Count its underlying input exactly once and never treat multiple
        // publications of the same input as missed frames.
        if lastInputSerial != frame.inputSerial {
            lastInputSerial = frame.inputSerial
            statReal += 1
        }

        if !loggedFirstFrame {
            loggedFirstFrame = true
            print("SuperResVideoPlayer: first video frame received (\(texture.width)x\(texture.height)) [renderer #\(instanceID)]")
        }

        let newSample = FrameSample(pixelBuffer: frame.pixelBuffer, texture: texture, serial: frame.serial, nominalInterval: frame.nominalInterval, itemTimeSeconds: frame.timeSeconds, arrivalHostTime: frame.arrivalHostTime)

        // Ignore duplicate/backwards timestamps (can happen right after a seek).
        if let current = currentSample,
           newSample.itemTimeSeconds <= current.itemTimeSeconds ||
           newSample.itemTimeSeconds - current.itemTimeSeconds > 0.5 ||
           texture.width != current.texture.width || texture.height != current.texture.height {
            opticalFlow.reset()
            frameInterpolator.resetHistory()
            previousSample = nil
            currentSample = newSample
            return
        }

        previousSample = interpolationEnabled ? currentSample : nil
        currentSample = newSample

        // Vision's optical flow is expensive (CPU/ANE); only run it when
        // Frame Interpolation is actually switched on, so leaving it "Off"
        // doesn't burn cycles for no visible benefit.
        if interpolationEnabled, let previous = previousSample, let current = currentSample {
            opticalFlow.requestFlow(
                previous: previous.pixelBuffer,
                current: current.pixelBuffer,
                previousTime: previous.itemTimeSeconds,
                currentTime: current.itemTimeSeconds,
                highRate: frame.nominalInterval.map { $0 <= 1.0 / 48 } ?? false
            )
        }
    }

    /// Decides which texture to actually display this frame: a real decoded
    /// frame, or a synthesized in-between frame, based on host time elapsed
    /// since the current sample arrived and the
    /// user's chosen interpolation multiplier.
    private func resolveDisplayTexture(multiplier: Int, commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        lastResolvedKind = .real
        guard let current = currentSample else { return nil }
        guard multiplier > 1, let previous = previousSample, current.itemTimeSeconds > previous.itemTimeSeconds else {
            return current.texture
        }

        let span = current.itemTimeSeconds - previous.itemTimeSeconds
        let phase = VideoMath.interpolationPhase(now: CACurrentMediaTime(),
            arrival: current.arrivalHostTime, interval: span, multiplier: multiplier)
        let stepIndex = Int((phase * Double(multiplier)).rounded())

        if stepIndex <= 0 { return previous.texture }
        if stepIndex >= multiplier { return current.texture }
        if CACurrentMediaTime() < bypassUntil { return previous.texture }

        let t = Double(stepIndex) / Double(multiplier)

        guard let flow = opticalFlow.latestResult,
              approximatelyEqual(flow.previousTime, previous.itemTimeSeconds),
              approximatelyEqual(flow.currentTime, current.itemTimeSeconds) else {
            // No motion field for this exact pair yet (Vision is still
            // catching up asynchronously) — hold the previous frame to
            // preserve the same one-frame delay as the audio compensation.
            return previous.texture
        }

        PlaybackTextures.retainUntilCompleted(flow, by: commandBuffer)

        // Already synthesized this exact (pair, t) on an earlier display
        // refresh? Reuse it instead of re-encoding identical GPU work.
        if let cached = cachedInterpolation,
           approximatelyEqual(cached.previousTime, previous.itemTimeSeconds),
           approximatelyEqual(cached.currentTime, current.itemTimeSeconds),
           abs(cached.t - t) < 0.0001 {
            lastResolvedKind = cached.kind
            return cached.texture
        }

        // Native MetalFX interpolator only produces a fixed midpoint frame,
        // so it's only usable for the 2x case (the sole intermediate step,
        // t == 0.5). Everything else uses the custom warp/blend kernel.
        if multiplier == 2, metalFXInterpolationUsable, abs(t - 0.5) < 0.001 {
            if let interpolated = frameInterpolator.interpolate(
                previous: previous.texture,
                current: current.texture,
                motionTexture: flow.motionTexture,
                serials: (previous.serial, current.serial),
                deltaTime: current.itemTimeSeconds - previous.itemTimeSeconds,
                clearDepthPipeline: clearDepthPipelineState,
                commandBuffer: commandBuffer
            ) {
                cachedInterpolation = (previous.itemTimeSeconds, current.itemTimeSeconds, t, interpolated, .metalFX)
                lastResolvedKind = .metalFX
                statMetalFX += 1 // counted at synthesis, not per display refresh
                return interpolated
            }
            if !frameInterpolator.isSupported {
                metalFXInterpolationUsable = false
                reportSupportState()
            }
        }

        if let warped = warpBlend(
            previous: previous.texture,
            current: current.texture,
            motionTexture: flow.motionTexture,
            t: t,
            commandBuffer: commandBuffer
        ) {
            cachedInterpolation = (previous.itemTimeSeconds, current.itemTimeSeconds, t, warped, .warp)
            lastResolvedKind = .warp
            statWarp += 1 // counted at synthesis, not per display refresh
            return warped
        }

        // Warp setup failed (e.g. texture allocation) — show the nearer
        // real frame rather than dropping the draw entirely.
        return previous.texture
    }

    // MARK: Custom warp/blend (3x fallback + non-MetalFX fallback)

    private func warpBlend(previous: MTLTexture, current: MTLTexture, motionTexture: MTLTexture, t: Double, commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        if warpOutputTexture == nil || lastWarpSize.width != current.width || lastWarpSize.height != current.height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pipelinePixelFormat, width: current.width, height: current.height, mipmapped: false
            )
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            warpOutputTexture = texture
            lastWarpSize = (current.width, current.height)
        }

        guard let output = warpOutputTexture,
              let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }

        encoder.setComputePipelineState(warpBlendPipelineState)
        encoder.setTexture(previous, index: 0)
        encoder.setTexture(current, index: 1)
        encoder.setTexture(motionTexture, index: 2)
        encoder.setTexture(output, index: 3)
        var tValue = Float(t)
        encoder.setBytes(&tValue, length: MemoryLayout<Float>.size, index: 0)

        let threadsPerGroup = MTLSize(width: 16, height: 16, depth: 1)
        let groups = MTLSize(
            width: (current.width + threadsPerGroup.width - 1) / threadsPerGroup.width,
            height: (current.height + threadsPerGroup.height - 1) / threadsPerGroup.height,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
        encoder.endEncoding()

        return output
    }

    // MARK: MetalFX Super Resolution

    private func prepareScaler(input: PixelSize, factor: Double, now: Double) -> Bool {
        guard factor > 1 else {
            spatialScaler = nil
            return false
        }
        if let scaler = spatialScaler, scaler.input == input, scaler.factor == factor { return true }
        spatialScaler = nil
        if let failure = failedScale, failure.size == input, failure.factor == factor, now < failure.retryAt {
            return false
        }
        guard let scaler = SpatialPass(device: device, input: input, factor: factor,
                                       format: pipelinePixelFormat, hdr: scalerConfiguredForHDR) else {
            // A failed size or temporary allocation failure is not a
            // permanent device capability. Avoid retrying on every draw.
            failedScale = (input, factor, now + 5)
            return false
        }
        spatialScaler = scaler
        failedScale = nil
        scalerCreations += 1
        return true
    }

    /// Unique source frames consumed and new synthesis work encoded.
    /// Presentation callbacks and repeated draws are separate measurements.
    private func updateStats(_ readout: PictureReadout, settings: RenderSettings) {
        let input = readout.input, output = readout.output
        let generation = lastMediaGeneration
        let mediaID = settings.mediaID
        let changed = lastReadout != readout
        if changed {
            lastReadout = readout
            DispatchQueue.main.async { [weak playerViewModel] in
                guard let model = playerViewModel, model.mediaSource?.id == mediaID,
                      model.mpv.latestFrame?.generation == generation else { return }
                model.currentPicture = readout
            }
        }
        let now = CACurrentMediaTime()
        let interval = now - lastStatsPushTime
        guard interval >= 1.0 || changed else { return }
        func rate(_ frames: Int) -> Int { interval >= 1.0 ? Int((Double(frames) / interval).rounded()) : 0 }
        let sr: String
        if !metalFXUpscaleSupported && settings.picture.scale != .off {
            sr = "unsupported"
        } else if output.width > input.width {
            sr = String(format: "MetalFX %.1fx", Double(output.width) / Double(input.width))
        } else if settings.picture.scale == .auto {
            sr = "native"
        } else {
            sr = settings.picture.scale == .off || settings.hdrSource ? "off" : "unavailable"
        }

        let smoothing: String
        if settings.frameInterpolationMultiplier > 1 && interval < 1 {
            smoothing = "\(settings.frameInterpolationMultiplier)x target"
        } else if settings.frameInterpolationMultiplier > 1 {
            let synth = statMetalFX + statWarp
            let engine: String
            if statMetalFX > 0 && statWarp > 0 { engine = "MetalFX + warp" }
            else if statMetalFX > 0 { engine = "MetalFX" }
            else if statWarp > 0 { engine = "warp" }
            else { engine = settings.isPlaying ? "waiting for motion data" : "inactive" }
            smoothing = "\(settings.frameInterpolationMultiplier)x target — \(rate(statReal)) real + \(rate(synth)) synth/s (\(engine))"
        } else {
            smoothing = "off"
        }

        let plan = readout.plan
        let enhance = plan.engine == .off ? "off" : String(format: "%@ %.0f%%", plan.engine.rawValue.capitalized, plan.strength * 100)
        let detail = plan.lineArt ? " (lines)" : ""
        let limit = readout.load > 0 ? " · reduced" : ""
        let gpu = adaptive.gpuMilliseconds.map { String(format: " · GPU %.1f ms", $0) } ?? ""
        let text = "\(input.width)×\(input.height) → \(output.width)×\(output.height) · Enhance: \(enhance)\(detail) · Super Res: \(sr)\(limit) · Smoothing: \(smoothing)\(gpu)"
        if interval >= 1 {
            lastStatsPushTime = now
            statReal = 0
            statMetalFX = 0
            statWarp = 0
        }

        DispatchQueue.main.async { [weak playerViewModel] in
            guard let model = playerViewModel, model.mediaSource?.id == mediaID,
                  model.mpv.latestFrame?.generation == generation else { return }
            if model.pipelineStatus != text { model.pipelineStatus = text }
        }
    }

    // MARK: Surfacing GPU-support state to the UI

    /// Without this, toggling Super Resolution or Frame Interpolation on
    /// unsupported hardware just silently does nothing — the user has no
    /// way to tell "it's off" from "it's on but unsupported". Pushes the
    /// current support flags to `PlayerViewModel` so `ContentView` can show
    /// a note. `draw(in:)` runs on MTKView's own render thread, not
    /// necessarily main, so this hops to main before touching the
    /// `@Published` properties.
    private func reportSupportState() {
        let upscaleSupported = metalFXUpscaleSupported
        let interpolationSupported = metalFXInterpolationUsable
        let mediaID = residentMediaID
        DispatchQueue.main.async { [weak playerViewModel] in
            guard playerViewModel?.mediaSource?.id == mediaID else { return }
            playerViewModel?.superResolutionUnsupported = !upscaleSupported
            playerViewModel?.nativeFrameInterpolationUnsupported = !interpolationSupported
        }
    }
}

private func approximatelyEqual(_ a: Double, _ b: Double, tolerance: Double = 0.0005) -> Bool {
    abs(a - b) <= tolerance
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
