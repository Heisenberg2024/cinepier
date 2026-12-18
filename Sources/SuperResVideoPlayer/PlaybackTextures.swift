import CoreVideo
import IOSurface
import Metal

/// Confined to one producer (the draw loop or the serial Vision queue).
/// mpv already rendered into a pooled, packed IOSurface. Bind that storage
/// directly. Retaining a binding does not reserve a frame in the pool:
/// callers keep each CVPixelBuffer through its command buffer's completion.
final class PlaybackTextures {
    private let device: MTLDevice
    private var entries: [(surface: IOSurfaceRef, texture: MTLTexture)] = []

    init(device: MTLDevice) { self.device = device }

    /// Metal retains encoded textures, but only the Core Video references
    /// prevent the source pool from recycling a surface during a GPU read.
    static func retainUntilCompleted<T>(_ resources: T, by command: MTLCommandBuffer) {
        command.addCompletedHandler { _ in withExtendedLifetime(resources) {} }
    }

    func removeAll() { entries.removeAll(keepingCapacity: true) }

    func texture(for buffer: CVPixelBuffer, format: MTLPixelFormat) -> MTLTexture? {
        switch (CVPixelBufferGetPixelFormatType(buffer), format) {
        case (PipelineFormat.coreVideo, PipelineFormat.metal),
             (PipelineFormat.Fallback.coreVideo, PipelineFormat.Fallback.metal),
             (kCVPixelFormatType_TwoComponent32Float, .rg32Float): break
        default: return nil
        }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        if let last = entries.last?.texture,
           last.width != width || last.height != height || last.pixelFormat != format {
            removeAll()
        }
        let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
        if let surface, let match = entries.first(where: { $0.surface === surface }) {
            return match.texture
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        if let surface, let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) {
            // Cover both members of the current pair plus two in-flight
            // frames. An evicted texture can still be retained by a command.
            if entries.count >= 4 { entries.removeFirst() }
            entries.append((surface, texture))
            return texture
        }

        // A Vision backend may return packed CPU storage without an IOSurface.
        // Keep this uncommon path uncached, since the bytes must be refreshed.
        guard let texture = device.makeTexture(descriptor: descriptor),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: base, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer))
        return texture
    }
}
