import Metal
import MetalFX
import SuperResCore

/// A fixed, validated MetalFX input/output pairing. Each owner encodes on
/// one queue and never recycles the output before its previous GPU reads.
final class SpatialPass {
    let input: PixelSize
    let factor: Double
    let output: MTLTexture
    private let scaler: MTLFXSpatialScaler

    init?(device: MTLDevice, input: PixelSize, factor: Double, format: MTLPixelFormat, hdr: Bool) {
        guard format == .rgba16Unorm || format == .bgra8Unorm,
              let target = input.upscaled(by: factor),
              MTLFXSpatialScalerDescriptor.supportsDevice(device) else { return nil }
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = input.width
        descriptor.inputHeight = input.height
        descriptor.outputWidth = target.width
        descriptor.outputHeight = target.height
        descriptor.colorTextureFormat = format
        descriptor.outputTextureFormat = format
        descriptor.colorProcessingMode = hdr ? .hdr : .perceptual
        guard let effect = descriptor.makeSpatialScaler(device: device),
              effect.inputWidth == input.width, effect.inputHeight == input.height,
              effect.outputWidth == target.width, effect.outputHeight == target.height,
              effect.colorTextureFormat == format, effect.outputTextureFormat == format else { return nil }
        let texture = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: target.width,
                                                              height: target.height, mipmapped: false)
        texture.usage = effect.outputTextureUsage.union([.shaderRead, .shaderWrite, .renderTarget])
        texture.storageMode = .private
        guard let result = device.makeTexture(descriptor: texture) else { return nil }
        self.input = input
        self.factor = factor
        output = result
        scaler = effect
        scaler.inputContentWidth = input.width
        scaler.inputContentHeight = input.height
    }

    func encode(_ texture: MTLTexture, on commands: MTLCommandBuffer) -> MTLTexture? {
        guard texture.device === output.device, commands.device === output.device,
              texture.textureType == .type2D, texture.pixelFormat == scaler.colorTextureFormat,
              texture.width == input.width, texture.height == input.height,
              texture.usage.isEmpty || texture.usage.isSuperset(of: scaler.colorTextureUsage)
        else { return nil }
        scaler.colorTexture = texture
        scaler.outputTexture = output
        scaler.encode(commandBuffer: commands)
        return output
    }
}
