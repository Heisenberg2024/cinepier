import Foundation
import QuartzCore
import Metal
import MetalFX
import MetalPerformanceShaders

/// Wraps Apple's native MetalFX frame interpolator (`MTLFXFrameInterpolator`,
/// part of Metal 4 / macOS 26+) to generate a single intermediate frame from
/// a `previous`/`current` color pair plus a motion texture and a depth
/// texture.
///
/// IMPORTANT CAVEAT: `MTLFXFrameInterpolator` was designed for game engines,
/// which already produce per-pixel motion vectors and a depth buffer as a
/// side effect of rendering the 3D scene. Video has neither:
///  - Motion vectors here come from `OpticalFlowEstimator` (Vision), not a
///    render engine, so quality depends entirely on how well Vision's flow
///    estimate tracks the actual video content.
///  - There is no real scene depth, so this class hands the interpolator a
///    constant/flat depth texture. Depth is normally used by MetalFX to help
///    resolve disocclusion (areas newly revealed between frames); with a
///    flat depth field it can't do that, so disocclusion artifacts (ghosting
///    around fast-moving edges) are more likely than in a game.
///  - Per Apple's documentation, the interpolator produces exactly ONE
///    intermediate frame per (previous, current) pair — there's no
///    documented way to ask for an arbitrary temporal phase. That's why this
///    project only uses it for the 2x case; 3x falls back to a custom warp
///    (see `Shaders.metal` / `Renderer.swift`).
///
final class FrameInterpolator {

    private let device: MTLDevice
    /// Pixel format of the frames being interpolated (see
    /// EnhancementProcessor for why this is parameterised).
    private let pixelFormat: MTLPixelFormat
    typealias Factory = @Sendable (MTLFXFrameInterpolatorDescriptor, MTLDevice) -> (any MTLFXFrameInterpolator)?
    private let preparationQueue: DispatchQueue?
    private let buildResources: @Sendable (Shape) -> Resources?
    private var failure: (shape: Shape, retryAt: Double)?
    private var pending: Preparation?
    private var resources: Resources?
    private lazy var scaleMotion = MPSImageBilinearScale(device: device)
    private var expandedMotion: MTLTexture?

    private struct Shape: Equatable, Sendable {
        let color: SIMD2<Int>
        let grid: SIMD2<Int>
    }

    private struct Resources {
        let shape: Shape
        let effect: any MTLFXFrameInterpolator
        let depth: MTLTexture
        let output: MTLTexture
        var bytes: Int { depth.allocatedSize + output.allocatedSize }
    }

    var motionWidth: Int? { resources?.effect.inputWidth }
    var textureBytes: Int {
        (resources?.bytes ?? pending?.bytes ?? 0) + (expandedMotion?.allocatedSize ?? 0)
    }

    // The first two outputs of a new instance and three after a reset
    // were input copies on M3 Max. Both callers warp during that interval.
    private weak var lastInput: MTLTexture?
    private var lastSerial: UInt64?
    private var hasEncoded = false
    private(set) var encodedPasses: UInt64 = 0
    private var warmupRemaining = 0

    func resetHistory() {
        lastInput = nil
        lastSerial = nil
    }

    /// Hardware support is independent of a transient allocation or encoder failure.
    private(set) lazy var isSupported = MTLFXFrameInterpolatorDescriptor.supportsDevice(device)

    // Offline export needs the result for this exact pair. Playback supplies
    // a serial builder and can use Warp until the native effect is ready.
    init(device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm,
         preparationQueue: DispatchQueue? = nil,
         createEffect: @escaping Factory = { $0.makeFrameInterpolator(device: $1) }) {
        buildResources = { shape in
            Self.build(shape, format: pixelFormat, device: device, createEffect: createEffect)
        }
        self.device = device
        self.pixelFormat = pixelFormat
        self.preparationQueue = preparationQueue
    }

    /// Returns the interpolated midpoint frame between `previous` and
    /// `current`, or nil if unsupported / not yet configured for this size /
    /// no motion texture is available yet.
    func interpolate(
        previous: MTLTexture,
        current: MTLTexture,
        motionTexture: MTLTexture,
        serials: (previous: UInt64, current: UInt64)? = nil,
        deltaTime: Double,
        clearDepthPipeline: MTLComputePipelineState,
        captionPipeline: MTLComputePipelineState? = nil,
        compactMotion: Bool = false,
        commandBuffer: MTLCommandBuffer
    ) -> MTLTexture? {
        guard isSupported else { return nil }

        guard previous.width == current.width, previous.height == current.height,
              previous.pixelFormat == pixelFormat, current.pixelFormat == pixelFormat,
              motionTexture.pixelFormat == .rg32Float else { return nil }
        let color = SIMD2(current.width, current.height)
        let grid = compactMotion ? SIMD2(motionTexture.width, motionTexture.height) : color
        let shape = Shape(color: color, grid: grid)
        if resources?.shape != shape {
            resetHistory()
            resources = nil
            expandedMotion = nil
            guard configure(shape, clearDepthPipeline: clearDepthPipeline, commandBuffer: commandBuffer)
            else { return nil }
        }
        guard let resources else { return nil }
        let interpolator = resources.effect
        let depthTexture = resources.depth
        let outputTexture = resources.output
        guard current.usage.isEmpty || current.usage.isSuperset(of: interpolator.colorTextureUsage),
              previous.usage.isEmpty || previous.usage.isSuperset(of: interpolator.colorTextureUsage)
        else { resetHistory(); return nil }

        interpolator.colorTexture = current
        interpolator.prevColorTexture = previous
        if motionTexture.width == interpolator.inputWidth && motionTexture.height == interpolator.inputHeight,
           motionTexture.usage.isEmpty || motionTexture.usage.isSuperset(of: interpolator.motionTextureUsage) {
            interpolator.motionTexture = motionTexture
        } else {
            // Full input grid or different required texture usage. Resample
            // on the same GPU queue, and scale the displacement units below.
            if expandedMotion == nil {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rg32Float, width: interpolator.inputWidth, height: interpolator.inputHeight,
                    mipmapped: false)
                descriptor.storageMode = .private
                descriptor.usage = interpolator.motionTextureUsage.union([.shaderRead, .shaderWrite])
                expandedMotion = device.makeTexture(descriptor: descriptor)
            }
            guard let expandedMotion else { resetHistory(); return nil }
            scaleMotion.encode(commandBuffer: commandBuffer, sourceTexture: motionTexture, destinationTexture: expandedMotion)
            interpolator.motionTexture = expandedMotion
        }
        interpolator.depthTexture = depthTexture
        interpolator.outputTexture = outputTexture

        // Vision gives forward displacement in motion-field pixels.
        // Scale to the *configured input grid*. Multiplying by the color
        // size for a smaller grid blurs narrow moving features on M3 Max.
        interpolator.motionVectorScaleX = -Float(interpolator.inputWidth) / Float(motionTexture.width)
        interpolator.motionVectorScaleY = -Float(interpolator.inputHeight) / Float(motionTexture.height)

        // If Vision missed a deadline, the last submitted color texture
        // may no longer be the previous member of this pair.
        // A pooled IOSurface can represent different pictures over time.
        // Offline export passes explicit textures without playback serials.
        let continuous = lastInput === previous && lastSerial == serials?.previous
        interpolator.shouldResetHistory = !continuous

        interpolator.deltaTime = Float(deltaTime)

        // This project has no real 3D camera/scene — see the class doc
        // comment. These are plausible placeholder values so the
        // interpolator has *something* internally consistent to reason
        // with; they don't correspond to anything in the source video.
        interpolator.nearPlane = 0.1
        interpolator.farPlane = 1000.0
        interpolator.fieldOfView = 60.0
        interpolator.aspectRatio = Float(current.width) / Float(current.height)
        interpolator.jitterOffsetX = 0
        interpolator.jitterOffsetY = 0

        // Non-reversed depth convention (0 = near, 1 = far), matching the
        // constant value clearDepthKernel writes.
        interpolator.isDepthReversed = false

        interpolator.encode(commandBuffer: commandBuffer)
        encodedPasses &+= 1
        if !continuous { warmupRemaining = hasEncoded ? 3 : 2 }
        lastInput = current
        lastSerial = serials?.current
        hasEncoded = true
        if warmupRemaining > 0 {
            warmupRemaining -= 1
            return nil
        }
        if let captionPipeline, let encoder = commandBuffer.makeComputeCommandEncoder() {
            encoder.setComputePipelineState(captionPipeline)
            encoder.setTexture(previous, index: 0)
            encoder.setTexture(current, index: 1)
            encoder.setTexture(outputTexture, index: 2)
            let rows = current.height - current.height * 60 / 100
            let groups = MTLSize(width: (current.width + 15) / 16, height: (rows + 15) / 16, depth: 1)
            encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
        }
        return outputTexture
    }

    // Only the request crosses threads. The worker sees dimensions, format
    // and device, never a decoded picture, renderer or command buffer. A
    // seek, close or size change drops the request. Queued stale jobs skip
    // construction, and an already running factory cannot attach its result
    // to a replacement, even if the new movie has exactly the same size.
    private final class Preparation: @unchecked Sendable {
        enum Outcome {
            case ready(Resources)
            case unavailable
        }

        let shape: Shape
        private let lock = NSLock()
        private var result: Outcome?

        init(shape: Shape, queue: DispatchQueue, build: @escaping @Sendable (Shape) -> Resources?) {
            self.shape = shape
            queue.async { [weak self] in
                guard self != nil else { return }
                autoreleasepool {
                    let built = build(shape)
                    self?.publish(built)
                }
            }
        }

        private func publish(_ resources: Resources?) {
            lock.lock()
            result = resources.map(Outcome.ready) ?? .unavailable
            lock.unlock()
        }

        var bytes: Int {
            lock.lock()
            defer { lock.unlock() }
            if case let .ready(resources) = result { return resources.bytes }
            return 0
        }

        // Consume once under the same lock. Only draw can subsequently
        // bind textures or encode with this mutable MetalFX instance.
        func take() -> Outcome? {
            lock.lock()
            defer { result = nil; lock.unlock() }
            return result
        }
    }

    private static func build(_ shape: Shape, format: MTLPixelFormat, device: MTLDevice,
                              createEffect: Factory) -> Resources? {
        // Keep the requested shape on a successful full-grid fallback to
        // avoid retrying an unsupported compact grid on every pair.
        if shape.grid != shape.color,
           let small = allocate(shape, grid: shape.grid, pixelFormat: format, device: device, create: createEffect) {
            return small
        }
        return allocate(shape, grid: shape.color, pixelFormat: format, device: device, create: createEffect)
    }

    private static func allocate(_ shape: Shape, grid: SIMD2<Int>, pixelFormat: MTLPixelFormat,
                                 device: MTLDevice, create: Factory) -> Resources? {
        let width = shape.color.x, height = shape.color.y
        let descriptor = MTLFXFrameInterpolatorDescriptor()
        descriptor.inputWidth = grid.x
        descriptor.inputHeight = grid.y
        descriptor.outputWidth = width
        descriptor.outputHeight = height
        descriptor.colorTextureFormat = pixelFormat
        descriptor.depthTextureFormat = .r32Float
        descriptor.motionTextureFormat = .rg32Float
        descriptor.outputTextureFormat = pixelFormat

        guard let newInterpolator = create(descriptor, device),
              newInterpolator.inputWidth == grid.x, newInterpolator.inputHeight == grid.y,
              newInterpolator.outputWidth == width, newInterpolator.outputHeight == height else {
            return nil
        }

        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float, width: grid.x, height: grid.y, mipmapped: false
        )
        depthDescriptor.usage = newInterpolator.depthTextureUsage.union(.shaderWrite)
        depthDescriptor.storageMode = .private
        guard let newDepthTexture = device.makeTexture(descriptor: depthDescriptor) else { return nil }

        let outputDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat, width: width, height: height, mipmapped: false
        )
        outputDescriptor.usage = newInterpolator.outputTextureUsage.union([.shaderRead, .shaderWrite])
        outputDescriptor.storageMode = .private
        guard let newOutputTexture = device.makeTexture(descriptor: outputDescriptor) else { return nil }

        return Resources(shape: shape, effect: newInterpolator, depth: newDepthTexture, output: newOutputTexture)
    }

    private func configure(_ shape: Shape, clearDepthPipeline: MTLComputePipelineState,
                           commandBuffer: MTLCommandBuffer) -> Bool {
        if let failure, failure.shape == shape, CACurrentMediaTime() < failure.retryAt { return false }
        failure = nil
        let candidate: Resources?
        if let preparationQueue {
            guard let request = pending, request.shape == shape else {
                pending = Preparation(shape: shape, queue: preparationQueue, build: buildResources)
                return false
            }
            guard let result = request.take() else { return false }
            pending = nil
            switch result {
            case .ready(let built): candidate = built
            case .unavailable: candidate = nil
            }
        } else {
            candidate = buildResources(shape)
        }

        // Keep depth initialization in the first submitted playback command
        // so its ordering, failure handling and lifetime remain unchanged.
        guard let candidate, let encoder = commandBuffer.makeComputeCommandEncoder() else {
            // Continue with Warp. Playback can recover at the next size or
            // after a cooldown. Export retains its fallback for this size.
            failure = (shape, preparationQueue == nil ? .infinity : CACurrentMediaTime() + 5)
            return false
        }
        encoder.setComputePipelineState(clearDepthPipeline)
        encoder.setTexture(candidate.depth, index: 0)
        let groups = MTLSize(width: (candidate.depth.width + 15) / 16,
                             height: (candidate.depth.height + 15) / 16, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        resources = candidate
        hasEncoded = false
        return true
    }
}
