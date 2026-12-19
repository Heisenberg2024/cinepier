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
    private var sdrPresentation: VideoPresentation!
    private var edrPresentation: VideoPresentation?
    var supportsEDR: Bool { edrPresentation != nil }
    typealias DrawableInspector = @Sendable (MTLCommandBuffer, CAMetalDrawable, SurfaceColorState.Snapshot, UInt64) -> Void
    private let inspectDrawable: DrawableInspector?
    private var captionPipelineState: MTLComputePipelineState?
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
        var motionMode: MotionMode = .off
        var isPlaying = false
        var rate = 1.0
        var hdrSource = false
        var decoderDrops: Int64?
        var outputDrops: Int64?
        var avSync: Double?
        var frameSource: MPVPlayer?
        var sourceEpoch: UInt64 = 0
        var mediaID: UUID?
        var visibilityID: UUID?
    }
    // SwiftUI can briefly overlap old and new surfaces in a transition.
    // Never let two delegates encode into the same owned targets in parallel.
    private let drawGate = NSLock()
    private let settingsLock = NSLock()
    private var _settings = RenderSettings()
    private var retirementPending = false // settingsLock

    /// Call from the main thread whenever the view model's state may have
    /// changed (SwiftUI's updateNSView is the natural hook).
    func sync(with viewModel: PlayerViewModel) {
        let source = viewModel.mpv.renderSource
        var snapshot = RenderSettings(
            picture: viewModel.pictureRequest,
            comparison: viewModel.comparison,
            motionMode: viewModel.motionMode,
            isPlaying: viewModel.isPlaying,
            rate: viewModel.playbackRate,
            // Do not process an unclassified first frame as SDR while
            // waiting for mpv's video-params event.
            hdrSource: viewModel.colorInfo?.bypassSDREffects ?? true,
            decoderDrops: viewModel.metrics.decoderDrops,
            outputDrops: viewModel.metrics.outputDrops,
            avSync: viewModel.metrics.avSync,
            frameSource: viewModel.mpv,
            sourceEpoch: source.epoch,
            mediaID: viewModel.playbackState == .failed ? nil : viewModel.mediaSource?.id
        )
        settingsLock.lock()
        if snapshot.motionMode == .off || !snapshot.isPlaying || snapshot.hdrSource || snapshot.mediaID == nil {
            viewModel.mpv.setInterpolationEnabled(false, forLoad: source.epoch)
        }
        let retiring = !retirementPending && _settings.mediaID != nil &&
            (snapshot.mediaID != _settings.mediaID || snapshot.sourceEpoch != _settings.sourceEpoch)
        if retiring { retirementPending = true }
        snapshot.display = _settings.display
        _settings = snapshot
        settingsLock.unlock()

        // MTKView can stop calling its delegate when hidden. Coalesce
        // replacements and never wait for drawable acquisition on main.
        if retiring {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                self.drawGate.lock()
                defer { self.drawGate.unlock() }
                self.settingsLock.lock()
                let latest = self._settings
                self.retirementPending = false
                self.settingsLock.unlock()
                self.retireIfReplaced(by: latest)
            }
        }
    }

    /// Called under drawGate. A delayed cleanup may find the next video
    /// already drawn. Never retire resources that belong to the current load.
    private func retireIfReplaced(by latest: RenderSettings) {
        guard residentMediaID != nil,
              latest.mediaID != residentMediaID || latest.sourceEpoch != residentSourceEpoch else { return }
        releaseMediaResources()
        residentMediaID = nil
    }

    // An old draw may finish configuring Vision after pause, disable or a
    // display change. Serialize registration against the latest snapshot.
    // The player takes only its state lock and calls no clients from here.
    private func publishFeed(for snapshot: RenderSettings, generation: UInt64) {
        settingsLock.lock()
        defer { settingsLock.unlock() }
        guard _settings.frameSource === snapshot.frameSource,
              _settings.sourceEpoch == snapshot.sourceEpoch, _settings.mediaID == snapshot.mediaID,
              _settings.isPlaying == snapshot.isPlaying, _settings.motionMode == snapshot.motionMode,
              _settings.hdrSource == snapshot.hdrSource, _settings.rate == snapshot.rate,
              _settings.display.maximumFPS == snapshot.display.maximumFPS else { return }
        snapshot.frameSource?.setInterpolationEnabled(motion.feed != nil, receiver: motion.feed,
                                                      forLoad: snapshot.sourceEpoch, generation: generation)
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
    /// Use the actual pixel buffer, never a lagging SwiftUI format snapshot.
    /// MetalFX descriptors must agree with both input and output textures.
    private var pipelinePixelFormat: MTLPixelFormat = PipelineFormat.metal

    // MARK: Frame Interpolation state
    private var motion: MotionScheduler!
    private var cursor = MotionCursor()
    private let submissions = FrameSubmissions()
    private let interpolationTimer: GPUStageTimer?
    private let scaleTimer: GPUStageTimer?
    // One serial factory per renderer, including across seeks and format
    // changes. A slow native setup must not occupy the draw thread.
    private let interpolationBuilder: DispatchQueue
    private var frameInterpolator: FrameInterpolator
    private var warpOutputTexture: MTLTexture?
    private var lastWarpSize: (width: Int, height: Int) = (0, 0)
    private var metalFXInterpolationUsable = true
    private var motionEnabled = false

    /// The last two *real* decoded frames, kept alive together with their
    /// CVPixelBuffers (needed by Vision), scheduled host times and arrival
    /// times (needed to interpolate one frame behind the decoder).
    private struct FrameSample {
        let frame: MPVPlayer.Frame
        let texture: MTLTexture
        var serial: UInt64 { frame.serial }
        var itemTimeSeconds: Double { frame.timeSeconds }
    }
    private var previousSample: FrameSample?
    private var currentSample: FrameSample?
    private var lastFrameSerial: UInt64 = 0
    private var lastInputSerial: UInt64 = 0
    private var lastMediaGeneration: UInt64?
    private var residentMediaID: UUID?
    private var residentSourceEpoch: UInt64 = 0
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
    private let observePresentation: (@Sendable (MotionFeedback.Presentation) -> Void)?

    enum FrameKind: Sendable {
        case real        // decoded frame shown as-is
        case metalFX     // synthesized by MTLFXFrameInterpolator
        case warp        // synthesized by the custom warp kernel
    }
    private var lastResolvedKind: FrameKind = .real
    private var generatedKind: FrameKind?
    private var skippedPhase: Double?
    private var lastStatsPushTime = -Double.infinity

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
         interpolationBuilder: DispatchQueue = DispatchQueue(label: "player.metal.interpolation", qos: .userInitiated),
         observePresentation: (@Sendable (MotionFeedback.Presentation) -> Void)? = nil,
         observeFrame: (@Sendable (CompletedFrame) -> Void)? = nil,
         inspectDrawable: DrawableInspector? = nil) {
        self.interpolationBuilder = interpolationBuilder
        self.inspectDrawable = inspectDrawable
        self.observeFrame = observeFrame
        self.observePresentation = observePresentation
        let registration = Self.registerInstance()
        self.instanceID = registration.id
        if registration.active > 1 {
            print("SuperResVideoPlayer: WARNING — renderer #\(registration.id) created while \(registration.active - 1) other renderer(s) remain alive.")
        }
        self.device = device
        interpolationTimer = GPUStageTimer(device: device)
        scaleTimer = GPUStageTimer(device: device)
        self.colorTextures = PlaybackTextures(device: device)
        self.playerViewModel = playerViewModel
        guard let queue = device.makeCommandQueue() else {
            fatalError("SuperResVideoPlayer: could not create a Metal command queue.")
        }
        self.commandQueue = queue
        self.frameInterpolator = FrameInterpolator(device: device, pixelFormat: PipelineFormat.metal,
                                                   preparationQueue: interpolationBuilder)
        super.init()

        buildPipelines()
        sync(with: playerViewModel) // initial snapshot (init runs on main)
    }

    deinit {
        if let feed = motion?.feed { _settings.frameSource?.detach(feed) }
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
        motion = MotionScheduler(device: device, pressure: adaptive.pressure)
        metalFXUpscaleSupported = MTLFXSpatialScalerDescriptor.supportsDevice(device)

        // Build once. Swapping displays must never compile a pipeline in
        // the draw callback or rebuild the enhancement and motion engines.
        guard let presenter = VideoPresentation(device: device, library: library, format: PipelineFormat.drawable) else {
            fatalError("SuperResVideoPlayer: failed to build the video presentation pipeline.")
        }
        sdrPresentation = presenter
        edrPresentation = VideoPresentation(device: device, library: library, format: .rgba16Float)
        if let fn = library.makeFunction(name: "protectCaptionKernel") {
            captionPipelineState = try? device.makeComputePipelineState(function: fn)
        }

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
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Auto evaluates the actual drawable in draw(in:) and waits for a
        // stable discrete scale before replacing a scaler.
    }

    func draw(in view: MTKView) {
        guard drawGate.try() else { return }
        defer { drawGate.unlock() }
        // Release on close even when a hidden layer stops supplying
        // drawables. Never renew a motion feed for an unavailable surface.
        retireIfReplaced(by: self.settings)
        let surface = view as? VideoSurface
        let colorState = surface?.colorState
        let snapshot = colorState?.snapshot
        let display = snapshot?.color ?? .sdr
        guard surface == nil || snapshot != nil,
              let drawable = view.currentDrawable,
              let passDescriptor = view.currentRenderPassDescriptor,
              let attachment = passDescriptor.colorAttachments[0].texture,
              drawable.texture.pixelFormat == display.target.format,
              attachment.pixelFormat == drawable.texture.pixelFormat,
              colorState?.snapshot == snapshot,
              let presentation = display.target == .linearP3 ? edrPresentation : sdrPresentation,
              let commandBuffer = commandQueue.makeCommandBuffer() else { return }

        // The layer can block during acquisition. Only now sample player
        // state and source clocks, which may have changed under us.
        var settings = self.settings
        guard let source = settings.frameSource else { return }
        settings.visibilityID = snapshot?.visibilityID
        retireIfReplaced(by: settings)
        if settings.mediaID != residentMediaID {
            residentMediaID = settings.mediaID
            residentSourceEpoch = settings.sourceEpoch
            // A failed allocation at one size must not disable effects
            // for the next movie. Keep the hardware checks authoritative.
            let canScale = MTLFXSpatialScalerDescriptor.supportsDevice(device)
            let canInterpolate = MTLFXFrameInterpolatorDescriptor.supportsDevice(device)
            metalFXUpscaleSupported = canScale
            metalFXInterpolationUsable = canInterpolate
            reportSupportState()
        }

        // Use one post-acquisition clock for input and phase selection.
        let tick = CACurrentMediaTime()
        let capacity = submissions.decision(at: tick, period: 1 / Double(max(1, motion.plan.displayHz)))
        if !capacity.draw, settings.mediaID != nil {
            motion.timing.deferredDraws += 1
            return
        }
        let hz = DisplayTiming.drawRate(screenHz: settings.display.maximumFPS, sourceFPS: motion.plan.sourceFPS,
                                        mode: settings.motionMode, bypass: settings.hdrSource)
        let continuous = settings.visibilityID == motion.currentVisibilityID
        let lead = continuous && settings.isPlaying && currentSample?.frame.hasTarget == true
            && motion.readout?.screenHz == settings.display.maximumFPS ? motion.displayTiming.lead : 0
        let selection: MPVPlayer.DisplaySelection = settings.mediaID == nil ? .clear : source.frameForDisplay(
            forLoad: settings.sourceEpoch, at: tick, after: lastInputSerial,
            rate: settings.rate, playing: settings.isPlaying,
            acceptEarlyPair: cursor.canAdvanceEarly, displayHz: hz, lead: lead, continuous: continuous)
        // Hold the last display result while libmpv drains a color
        // transition. Never retag the previous pixels or flash a clear.
        if case .hold = selection { return }
        let frame = selection.frame
        let inputColor = SurfaceColorState.Input(frame?.color, highPrecision: frame?.metalFormat == PipelineFormat.metal)
        if let frame {
            if let snapshot, snapshot.input != inputColor {
                // A new source or a precision fallback can reach the render
                // queue before the main-thread metadata notification.
                DispatchQueue.main.async { [weak surface] in surface?.requestColorUpdate() }
                return
            }
            if frame.metalFormat != pipelinePixelFormat {
                // Retire any format-dependent targets before the next sample.
                // In-flight commands retain their own textures and buffers.
                releaseMediaResources()
                pipelinePixelFormat = frame.metalFormat
                frameInterpolator = FrameInterpolator(device: device, pixelFormat: pipelinePixelFormat,
                                                      preparationQueue: interpolationBuilder)
                enhancementProcessor = nil
            }
            // A color change may arrive before SwiftUI publishes the new
            // settings. Do not use an SDR plan on an unknown or HDR sample.
            settings.hdrSource = settings.hdrSource || frame.color?.bypassSDREffects != false
            if motion.configure(frame, settings: settings, now: tick) {
                previousSample = nil
                cursor = MotionCursor()
                cachedInterpolation = nil
                frameInterpolator.resetHistory()
            }
            publishFeed(for: settings, generation: frame.generation)
            if motionEnabled && !motion.plan.enabled { releaseMotionResources() }
            motionEnabled = motion.plan.enabled
        }
        updateFrameHistory(frame: frame, interpolationEnabled: continuous && motionEnabled && settings.isPlaying,
                           rate: settings.rate)

        // An early pair may display only its already due predecessor.
        // Source-only playback may schedule a timed frame but must never
        // present it immediately. Discard invalid or unclocked lookahead.
        var futureTarget: Double?
        if settings.isPlaying, let current = currentSample, current.itemTimeSeconds > tick {
            if motionEnabled {
                guard previousSample != nil else { return }
            } else {
                guard current.frame.hasTarget, current.itemTimeSeconds - tick <= MotionClock.scheduledLead + DisplayTiming.maximumLead else { return }
                futureTarget = current.itemTimeSeconds
            }
        }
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
        generatedKind = nil
        let nativePasses = frameInterpolator.encodedPasses
        let inSync = abs(settings.avSync ?? 0) < 0.075
        // Advance only the phase of an already delayed, clocked pair.
        // Mixing scheduled and immediate presents for synthesized frames can
        // discard a drawable at the compositor. Keep them on display ticks.
        let phaseLead = frame?.hasTarget == true && previousSample?.frame.hasTarget == true
            ? min(lead, motion.displayTiming.lead) : 0
        guard let frameTexture = resolveDisplayTexture(at: tick, lead: phaseLead, canGenerate: capacity.synthesize && inSync,
                                                       commandBuffer: commandBuffer) else {
            // No frame to show (startup, or a new file just loaded):
            // present a clear (black) frame so stale content doesn't linger.
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
                return
            }
            encoder.endEncoding()
            if colorState?.snapshot == snapshot { commandBuffer.present(drawable) }
            commandBuffer.commit()
            return
        }

        // One source pair spans several display ticks. Cache only the
        // exact image we processed. In 3x mode the two generated phases
        // share the same warp texture, so object identity is insufficient.
        let generated = generatedKind
        // Include history preheating even when Warp provided the output.
        let nativeBudget = frameInterpolator.encodedPasses != nativePasses && motion.plan.sourceFPS > 0
            ? 1 / motion.plan.sourceFPS : nil
        if generated != nil { motion.timing.interpolationEncode.add(CACurrentMediaTime() - now) }
        let serial = frameTexture === previousSample?.texture ? previousSample?.serial : nil
        let input = PixelSize(frameTexture.width, frameTexture.height)
        let canvas = PixelSize(drawable.texture.width, drawable.texture.height)
        var plan = adaptive.resolve(settings: settings, source: input, drawable: canvas,
                                    generation: lastMediaGeneration ?? 0, inputSerial: lastInputSerial,
                                    nominalInterval: currentSample?.frame.nominalInterval,
                                    metalFX: metalFXUpscaleSupported, motion: motion.plan,
                                    motionLevel: motion.level, now: now)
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
            if plan.engine != .off, enhancementProcessor == nil, let library = shaderLibrary {
                enhancementProcessor = EnhancementProcessor(device: device, library: library, pixelFormat: pipelinePixelFormat)
            }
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
                let ticket = scaleTimer?.begin(on: commandBuffer, now: now, input: textureToDisplay)
                defer {
                    if let ticket {
                        scaleTimer?.finish(ticket, on: commandBuffer, feedback: motion.feedback, stage: .scaling,
                                           output: textureToDisplay)
                    }
                }
                let encodeStart = CACurrentMediaTime()
                if let scaled = scaler.encode(textureToDisplay, on: commandBuffer) {
                    motion.timing.scaleEncode.add(CACurrentMediaTime() - encodeStart)
                    textureToDisplay = scaled
                } else {
                    failedScale = (input, plan.scale, now + 5)
                    spatialScaler = nil
                    plan.scale = 1
                }
            }
        }
        if cached == nil || motion.timing.intermediateBytes == nil {
            motion.timing.intermediateBytes = frameInterpolator.textureBytes +
                (warpOutputTexture?.allocatedSize ?? 0) + (spatialScaler?.output.allocatedSize ?? 0) +
                (enhancementProcessor?.textureBytes ?? 0)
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
                          comparison: settings.comparison, signal: inputColor.signal, display: display)
        encoder.endEncoding()

        // A seek can also arrive during encoding. Submit already encoded
        // work so retained buffers and GPU counters retire, but never
        // present the old generation or include it in visible statistics.
        guard let frame, colorState?.snapshot == snapshot,
              source.isCurrent(frame, forLoad: settings.sourceEpoch, playing: settings.isPlaying) else {
            commandBuffer.commit()
            return
        }
        processedFrame = (processingKey, textureToDisplay, plan)
        let readout = PictureReadout(input: input, output: PixelSize(textureToDisplay.width, textureToDisplay.height),
                                     plan: plan, load: adaptive.level, scalerCreations: scalerCreations)
        updateStats(readout, settings: settings)
        let reused = cached != nil
        let inputSerial = lastInputSerial
        let width = textureToDisplay.width, height = textureToDisplay.height
        let phase = processingKey.phase ?? 0
        let real = previousSample?.frame.inputSerial
        let base = serial != nil || phase != 0 ? real ?? inputSerial : inputSerial
        let id = MotionFeedback.Identity(input: base, phase: phase)
        let feedback = motion.feedback
        let submitted = CACurrentMediaTime()
        submissions.submitted(at: submitted)
        commandBuffer.onPlaybackCompletion { [observeFrame, submissions] buffer in
            submissions.finished(submittedAt: submitted)
            let elapsed = buffer.gpuEndTime - buffer.gpuStartTime
            let success = buffer.status == .completed
            feedback.complete(id, generated: generated, gpu: elapsed, success: success, nativeBudget: nativeBudget)
            observeFrame?(CompletedFrame(inputSerial: inputSerial, generated: generated,
                                         reusedProcessing: reused, width: width, height: height,
                                         gpuSeconds: elapsed > 0 ? elapsed : nil, succeeded: success))
        }
        if !reused { motion.timing.submissionAge.add(submitted - frame.arrivalHostTime) }
        // Compare the actual presentation to mpv's scheduled picture
        // time plus our one-interval compensation. This is independent
        // of mpv's audio clock. Never substitute an arrival timestamp.
        let target = scheduledTime(for: id, settings: settings)
        let generation = frame.generation
        if let snapshot { inspectDrawable?(commandBuffer, drawable, snapshot, generation) }
        drawable.onPlaybackPresentation { [observePresentation, weak surface] item in
            let kind = feedback.present(id, submitted: submitted, presented: item.presentedTime, target: target)
            observePresentation?(kind)
            if let snapshot, colorState?.record(snapshot, generation: generation, time: item.presentedTime) == true {
                DispatchQueue.main.async { [weak surface] in surface?.didPresent(snapshot, generation: generation) }
            }
        }
        if let futureTarget, futureTarget > submitted {
            commandBuffer.present(drawable, atTime: futureTarget)
        } else {
            commandBuffer.present(drawable)
        }
        commandBuffer.commit()
    }

    private func scheduledTime(for id: MotionFeedback.Identity, settings: RenderSettings) -> Double? {
        guard settings.isPlaying, let current = currentSample?.frame, current.hasTarget else { return nil }
        guard motionEnabled else { return current.timeSeconds }
        guard let previous = previousSample?.frame, previous.hasTarget,
              let interval = current.nominalInterval, settings.rate > 0 else { return nil }
        let t = id.input == current.inputSerial ? 1 : id.phase
        return previous.timeSeconds + (current.timeSeconds - previous.timeSeconds) * t + interval / settings.rate
    }

    // MARK: Frame history / pull from mpv

    private func discardMotionTargets() {
        cachedInterpolation = nil
        processedFrame = nil
        frameInterpolator = FrameInterpolator(device: device, pixelFormat: pipelinePixelFormat,
                                              preparationQueue: interpolationBuilder)
        warpOutputTexture = nil
        lastWarpSize = (0, 0)
    }

    private func releaseMotionResources() {
        previousSample = nil
        discardMotionTargets()
        motionEnabled = false
    }

    // The renderer outlives individual media. Retire under drawGate.
    // In-flight command buffers retain their own Metal resources
    // and the pixel buffers captured above. A seek keeps allocated targets.
    private func releaseMediaResources() {
        releaseMotionResources()
        motion.reset()
        currentSample = nil
        lastFrameSerial = 0
        lastInputSerial = 0
        lastMediaGeneration = nil
        spatialScaler = nil
        failedScale = nil
        scalerCreations = 0
        lastReadout = nil
        adaptive.reset()
        enhancementProcessor?.releaseTextures()
        colorTextures.removeAll()
    }

    private func updateFrameHistory(frame: MPVPlayer.Frame?, interpolationEnabled: Bool, rate: Double) {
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
            motion.reset()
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
            lastStatsPushTime = -Double.infinity
            lastInputSerial = 0
            lastMediaGeneration = frame.generation
            lastReadout = nil
        }
        guard frame.serial != lastFrameSerial else { return }
        guard let texture = colorTextures.texture(for: frame.pixelBuffer, format: pipelinePixelFormat) else {
            // Do not label a retained picture with a newer frame's timing.
            currentSample = nil
            previousSample = nil
            processedFrame = nil
            cachedInterpolation = nil
            frameInterpolator.resetHistory()
            return
        }
        let bytes = CVPixelBufferGetBytesPerRow(frame.pixelBuffer) * CVPixelBufferGetHeight(frame.pixelBuffer)
        motion.timing.surfaceBytes += bytes
        if texture.iosurface == nil { motion.timing.uploadBytes += bytes }
        motion.timing.surfaceDrops = frame.surfaceDrops
        motion.timing.boundarySkips = frame.boundarySkips
        cachedInterpolation = nil
        lastFrameSerial = frame.serial
        // A redraw may have replaced a video frame before this draw.
        // Count its underlying input exactly once and never treat multiple
        // publications of the same input as missed frames.
        lastInputSerial = frame.inputSerial
        cursor = MotionCursor()
        skippedPhase = nil

        if !loggedFirstFrame {
            loggedFirstFrame = true
            print("SuperResVideoPlayer: first video frame received (\(texture.width)x\(texture.height)) [renderer #\(instanceID)]")
        }

        if interpolationEnabled, let current = currentSample, frame.follows(current.frame, rate: rate) {
            previousSample = current
        } else {
            previousSample = nil
            frameInterpolator.resetHistory()
        }
        currentSample = FrameSample(frame: frame, texture: texture)
    }

    /// Display one real interval behind mpv. The same delay applies when
    /// there is no synthetic slot, a cut was found, or Vision ran late.
    private func resolveDisplayTexture(at tick: Double, lead: Double, canGenerate: Bool,
                                       commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        lastResolvedKind = .real
        guard let current = currentSample else { return nil }
        guard motionEnabled, let previous = previousSample else { return current.texture }
        let span = current.itemTimeSeconds - previous.itemTimeSeconds
        let outcome = motion.opticalFlow.outcome(serial: current.serial)
        if outcome?.status == .cut { frameInterpolator.resetHistory() }
        let elapsed = DisplayTiming.pairElapsed(at: tick, target: current.itemTimeSeconds, span: span,
                                                lead: lead, clockedFPS: current.frame.hasTarget ? motion.plan.sourceFPS : nil)
        let t = cursor.phase(elapsed: elapsed, span: span, plan: motion.plan,
                             ordinal: previous.frame.inputSerial, ready: outcome?.flow != nil && tick >= bypassUntil)
        guard t < 1 else { return current.texture }
        guard t > 0, tick >= bypassUntil, let flow = outcome?.flow,
              flow.previousTime == previous.itemTimeSeconds, flow.currentTime == current.itemTimeSeconds else {
            return previous.texture
        }

        // Already synthesized this exact (pair, t) on an earlier display
        // refresh? Reuse it instead of re-encoding identical GPU work.
        if let cached = cachedInterpolation,
           approximatelyEqual(cached.previousTime, previous.itemTimeSeconds),
           approximatelyEqual(cached.currentTime, current.itemTimeSeconds),
           abs(cached.t - t) < 0.0001 {
            lastResolvedKind = cached.kind
            return cached.texture
        }

        guard canGenerate else {
            if skippedPhase != t { motion.timing.skippedPhases += 1 }
            skippedPhase = t
            // A second 3× slot can miss its budget after a successful first
            // warp. Hold it, never rewind to the beginning of the interval.
            if let cached = cachedInterpolation {
                lastResolvedKind = cached.kind
                return cached.texture
            }
            return previous.texture
        }
        PlaybackTextures.retainUntilCompleted(flow, by: commandBuffer)

        let ticket = interpolationTimer?.begin(on: commandBuffer, now: tick, input: current.texture)
        defer {
            if let ticket {
                interpolationTimer?.finish(ticket, on: commandBuffer, feedback: motion.feedback, stage: .interpolation,
                                           output: cachedInterpolation?.texture)
            }
        }
        // Native MetalFX interpolator only produces a fixed midpoint frame,
        // so it's only usable for the 2x case (the sole intermediate step,
        // t == 0.5). Everything else uses the custom warp/blend kernel.
        let size = PixelSize(current.texture.width, current.texture.height)
        if motion.preferNative(source: size),
           metalFXInterpolationUsable, abs(t - 0.5) < 0.001 {
            if let interpolated = frameInterpolator.interpolate(
                previous: previous.texture,
                current: current.texture,
                motionTexture: flow.motionTexture,
                serials: (previous.serial, current.serial),
                deltaTime: current.itemTimeSeconds - previous.itemTimeSeconds,
                clearDepthPipeline: clearDepthPipelineState,
                captionPipeline: captionPipelineState,
                compactMotion: motion.plan.sourceFPS >= 47 && size.width * size.height >= 5_500_000,
                commandBuffer: commandBuffer
            ) {
                cachedInterpolation = (previous.itemTimeSeconds, current.itemTimeSeconds, t, interpolated, .metalFX)
                lastResolvedKind = .metalFX
                generatedKind = .metalFX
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
            generatedKind = .warp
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
                                       format: pipelinePixelFormat, hdr: false) else {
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
        guard let sample = motion.readout, changed || sample.sampledAt != lastStatsPushTime else { return }
        lastStatsPushTime = sample.sampledAt
        func rate(_ frames: Int) -> Int { Int((sample.perSecond(frames) ?? 0).rounded()) }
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
        let target = String(format: "%.1f fps", sample.plan.targetFPS)
        if settings.motionMode == .off {
            smoothing = "off"
        } else if settings.hdrSource {
            smoothing = "SDR only"
        } else if sample.nominalFPS == 0 {
            smoothing = "waiting for frame rate"
        } else if !sample.plan.enabled {
            smoothing = "source only (\(sample.level >= 3 ? "budget" : "rate limit"))"
        } else if !settings.isPlaying || sample.interval == 0 {
            smoothing = "\(target) target · \(settings.isPlaying ? "starting" : "paused")"
        } else if sample.transitioning {
            smoothing = "\(target) target · adjusting"
        } else {
            let count = sample.frames.generated
            smoothing = "\(target) target · \(rate(sample.inputs)) real + \(rate(count)) synth/s (\(sample.engine))"
        }

        let plan = readout.plan
        let enhance = plan.engine == .off ? "off" : String(format: "%@ %.0f%%", plan.engine.rawValue.capitalized, plan.strength * 100)
        let detail = plan.lineArt ? " (lines)" : ""
        let limit = readout.load > 0 ? " · reduced" : ""
        let gpu = adaptive.gpuMilliseconds.map { String(format: " · GPU %.1f ms", $0) } ?? ""
        let text = "\(input.width)×\(input.height) → \(output.width)×\(output.height) · Enhance: \(enhance)\(detail) · Super Res: \(sr)\(limit) · Smoothing: \(smoothing)\(gpu)"
        DispatchQueue.main.async { [weak playerViewModel] in
            guard let model = playerViewModel, model.mediaSource?.id == mediaID,
                  model.mpv.latestFrame?.generation == generation else { return }
            model.currentMotion = sample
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
