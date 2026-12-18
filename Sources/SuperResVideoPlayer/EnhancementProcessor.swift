import Metal
import SuperResCore

/// The "AI Image Enhancer": cleans and sharpens a frame **without changing
/// its resolution**. Two engines:
///
///  - **Classic** — one compute pass: edge-aware denoise + contrast-adaptive
///    sharpening (`enhanceKernel` in Shaders.metal). Cheapest, predictable.
///  - **Neural** uses MetalFX spatial scaling at 2x and area averaging
///    back to native size before lighter adaptive sharpening. Falls back
///    to Classic when MetalFX is unavailable.
///
/// Shared by the realtime `Renderer` and the offline `VideoExporter`.
final class EnhancementProcessor {

    struct EnhanceParams {
        var sharpness: Float
        var denoise: Float
        var amount: Float
    }

    private let device: MTLDevice
    private let pixelFormat: MTLPixelFormat
    private let enhancePipeline: MTLComputePipelineState
    private let blendPipeline: MTLComputePipelineState

    private var casOutput: MTLTexture?
    private var neuralScaler: SpatialPass?
    private var lastSize: (width: Int, height: Int) = (0, 0)
    private(set) var neuralSupported = true
    private(set) var usedNeural = false

    init?(device: MTLDevice, library: MTLLibrary,
          pixelFormat: MTLPixelFormat = .bgra8Unorm) {
        guard let enhanceFn = library.makeFunction(name: "enhanceKernel"),
              let enhance = try? device.makeComputePipelineState(function: enhanceFn),
              let blendFn = library.makeFunction(name: "blendEnhancementKernel"),
              let blend = try? device.makeComputePipelineState(function: blendFn) else {
            return nil
        }
        self.device = device
        self.pixelFormat = pixelFormat
        self.enhancePipeline = enhance
        self.blendPipeline = blend
    }

    /// Private intermediate textures owned here, excluding MetalFX internals.
    var textureBytes: Int { (neuralScaler?.output.allocatedSize ?? 0) + (casOutput?.allocatedSize ?? 0) }

    /// Drop per-video resources on the encoding thread, keeping pipelines.
    func releaseTextures() {
        lastSize = (0, 0)
        neuralScaler = nil
        casOutput = nil
    }

    /// Enhances `input` at its own resolution. Not thread-safe — call from
    /// a single thread per instance (each owner creates its own).
    func process(_ input: MTLTexture, neural: Bool, strength: Double,
                 upscaling: Bool = false, lineArt: Bool = false,
                 commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        usedNeural = false
        guard strength.isFinite, strength > 0 else { return input }
        let amount = Float(min(1, strength))
        ensureResources(width: input.width, height: input.height, wantNeural: neural)

        // MetalFX scaling already accentuates edges. Back off the CAS pass
        // when a second scaler will run, especially on high-contrast drawings.
        let sharpness: Float = (upscaling ? 0.48 : 1) * (lineArt ? 0.50 : 1)
        var reconstructed = input
        if neural, neuralSupported,
           let upscaled = neuralScaler?.encode(input, on: commandBuffer) {
            // The scaler produces exactly 2x. A linear sample at each block
            // center performs the 2×2 average in the CAS pass.
            reconstructed = upscaled
            usedNeural = true
        }

        // Blend the complete result against the pre-reconstruction input,
        // in the same dispatch. This also makes zero strength a true bypass.
        return applyCAS(to: reconstructed, original: input,
                        params: EnhanceParams(sharpness: sharpness * (usedNeural ? 0.46 : 1),
                                              denoise: lineArt ? 0.12 : (usedNeural ? 0.46 : 0.72),
                                              amount: amount),
                        commandBuffer: commandBuffer)
    }

    /// Mix model output with the source so Max honors the same strength
    /// slider as the realtime engines.
    func blend(original: MTLTexture, enhanced: MTLTexture, strength: Double,
               commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        guard strength > 0 else { return original }
        guard strength < 1 else { return enhanced }
        ensureResources(width: original.width, height: original.height, wantNeural: false)
        guard let output = casOutput,
              let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(blendPipeline)
        encoder.setTexture(original, index: 0)
        encoder.setTexture(enhanced, index: 1)
        encoder.setTexture(output, index: 2)
        var amount = Float(strength)
        encoder.setBytes(&amount, length: MemoryLayout<Float>.size, index: 0)
        encoder.dispatchThreadgroups(
            MTLSize(width: (original.width + 15) / 16, height: (original.height + 15) / 16, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        return output
    }

    // MARK: Internals

    private func ensureResources(width: Int, height: Int, wantNeural: Bool) {
        if lastSize != (width, height) {
            releaseTextures()
            lastSize = (width, height)
            neuralSupported = true
            casOutput = makeTexture(width: width, height: height)
        }
        guard wantNeural else {
            neuralScaler = nil
            return
        }
        if neuralSupported, neuralScaler == nil {
            guard let pass = SpatialPass(device: device, input: PixelSize(width, height),
                                         factor: 2, format: pixelFormat, hdr: false),
                  pass.output.width == 2 * width, pass.output.height == 2 * height else {
                neuralSupported = false
                return
            }
            neuralScaler = pass
        }
    }

    private func makeTexture(width: Int, height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat, width: width, height: height, mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)
    }

    private func applyCAS(to input: MTLTexture, original: MTLTexture,
                          params: EnhanceParams, commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        guard let output = casOutput,
              let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(enhancePipeline)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setTexture(original, index: 2)
        var params = params
        encoder.setBytes(&params, length: MemoryLayout<EnhanceParams>.size, index: 0)
        let group = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: (output.width + 15) / 16,
                           height: (output.height + 15) / 16,
                           depth: 1)
        encoder.dispatchThreadgroups(grid, threadsPerThreadgroup: group)
        encoder.endEncoding()
        return output
    }
}
