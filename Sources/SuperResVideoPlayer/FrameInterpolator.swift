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
    private var interpolator: (any MTLFXFrameInterpolator)?
    private var depthTexture: MTLTexture?
    private var outputTexture: MTLTexture?
    private lazy var scaleMotion = MPSImageBilinearScale(device: device)
    private var expandedMotion: MTLTexture?

    private var configuredWidth = 0
    private var configuredHeight = 0
    private var requestedGrid = SIMD2<Int>.zero
    var motionWidth: Int? { interpolator?.inputWidth }
    var textureBytes: Int {
        (depthTexture?.allocatedSize ?? 0) + (expandedMotion?.allocatedSize ?? 0) + (outputTexture?.allocatedSize ?? 0)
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

    /// Set to false the first time `MTLFXFrameInterpolatorDescriptor.supportsDevice`
    /// reports no support, so `Renderer` can stop calling into this class.
    private(set) var isSupported = true

    init(device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm) {
        self.device = device
        self.pixelFormat = pixelFormat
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
        if interpolator == nil || configuredWidth != current.width || configuredHeight != current.height ||
            grid != requestedGrid {
            resetHistory()
            let compact = grid != color && configure(width: current.width, height: current.height,
                                                      grid: grid, clearDepthPipeline: clearDepthPipeline,
                                                      commandBuffer: commandBuffer)
            guard compact || configure(width: current.width, height: current.height, grid: color,
                                        clearDepthPipeline: clearDepthPipeline, commandBuffer: commandBuffer) else {
                isSupported = false
                return nil
            }
            // Cache a rejected grid too, to avoid retrying an unsupported
            // descriptor for every pair of the same dimensions.
            requestedGrid = grid
        }

        guard let interpolator, let depthTexture, let outputTexture,
              current.usage.isEmpty || current.usage.isSuperset(of: interpolator.colorTextureUsage),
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

    private func configure(width: Int, height: Int, grid: SIMD2<Int>,
                           clearDepthPipeline: MTLComputePipelineState, commandBuffer: MTLCommandBuffer) -> Bool {
        guard MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else {
            print("SuperResVideoPlayer: MetalFX Frame Interpolator is not supported on this GPU/OS. Frame interpolation will be limited to the custom warp fallback.")
            return false
        }

        let descriptor = MTLFXFrameInterpolatorDescriptor()
        descriptor.inputWidth = grid.x
        descriptor.inputHeight = grid.y
        descriptor.outputWidth = width
        descriptor.outputHeight = height
        descriptor.colorTextureFormat = pixelFormat
        descriptor.depthTextureFormat = .r32Float
        descriptor.motionTextureFormat = .rg32Float
        descriptor.outputTextureFormat = pixelFormat

        guard let newInterpolator = descriptor.makeFrameInterpolator(device: device),
              newInterpolator.inputWidth == grid.x, newInterpolator.inputHeight == grid.y,
              newInterpolator.outputWidth == width, newInterpolator.outputHeight == height else {
            print("SuperResVideoPlayer: failed to create MTLFXFrameInterpolator.")
            return false
        }

        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float, width: grid.x, height: grid.y, mipmapped: false
        )
        depthDescriptor.usage = newInterpolator.depthTextureUsage.union(.shaderWrite)
        depthDescriptor.storageMode = .private
        guard let newDepthTexture = device.makeTexture(descriptor: depthDescriptor) else { return false }

        let outputDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat, width: width, height: height, mipmapped: false
        )
        outputDescriptor.usage = newInterpolator.outputTextureUsage.union([.shaderRead, .shaderWrite])
        outputDescriptor.storageMode = .private
        guard let newOutputTexture = device.makeTexture(descriptor: outputDescriptor) else { return false }

        // Fill the depth texture once with a flat/constant value (see the
        // class doc comment on why video has no real depth to provide).
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return false }
        do {
            encoder.setComputePipelineState(clearDepthPipeline)
            encoder.setTexture(newDepthTexture, index: 0)
            let threadsPerGroup = MTLSize(width: 16, height: 16, depth: 1)
            let groups = MTLSize(
                width: (grid.x + threadsPerGroup.width - 1) / threadsPerGroup.width,
                height: (grid.y + threadsPerGroup.height - 1) / threadsPerGroup.height,
                depth: 1
            )
            encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
            encoder.endEncoding()
        }

        interpolator = newInterpolator
        hasEncoded = false
        expandedMotion = nil
        depthTexture = newDepthTexture
        outputTexture = newOutputTexture
        configuredWidth = width
        configuredHeight = height
        return true
    }
}
