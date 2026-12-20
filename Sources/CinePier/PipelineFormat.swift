import CoreVideo
import Metal
import CinePierCore

/// Playback still uses mpv's CPU-visible software target. The Core Video
/// and Metal formats in a row describe the same bytes, without a swizzle.
enum PipelineFormat {
    static let coreVideo = kCVPixelFormatType_64RGBALE
    static let metal: MTLPixelFormat = .rgba16Unorm
    static let drawable: MTLPixelFormat = .rgb10a2Unorm

    enum Fallback {
        static let coreVideo = kCVPixelFormatType_32BGRA
        static let metal: MTLPixelFormat = .bgra8Unorm
    }

    enum Storage: String {
        case rgba16 = "rgba64le"
        case bgra8 = "bgra"
        // libmpv guarantees bgr0. Its unused fourth byte is not alpha.
        case bgr0

        var pixelType: OSType { self == .rgba16 ? PipelineFormat.coreVideo : Fallback.coreVideo }
        var metal: MTLPixelFormat { self == .rgba16 ? PipelineFormat.metal : Fallback.metal }
        var bytesPerPixel: Int { self == .rgba16 ? 8 : 4 }
    }

    /// Never infer 8 bits from a missing or novel format. The high precision
    /// path is retained for wide gamut, HDR and all higher depth inputs.
    static func storage(for source: MPVPlayer.ColorInfo?) -> Storage {
        guard let source, !source.isHDR, source.bitDepth == 8,
              let gamma = source.gamma, let primaries = source.primaries,
              let format = source.pixelFormat,
              ["bt.1886", "srgb", "gamma2.2", "gamma2.4"].contains(gamma),
              ["bt.709", "bt.601-525", "bt.601-625"].contains(primaries),
              ["nv12", "nv21", "yuv420p", "yuv422p", "yuv444p", "yuvj420p", "yuvj422p",
               "yuvj444p", "rgb24", "bgr24", "bgra", "rgba", "gbrp"].contains(format) else {
            return .rgba16
        }
        return .bgra8
    }
}

/// Only the serial mpv render queue allocates here. Three queued pictures,
/// an in-flight pair and a Vision request can overlap. The upper bound also
/// covers stalled clients that retain frames. Core Video only recycles a
/// buffer after the last consumer (including GPU callbacks) lets go.
final class PlaybackSurfacePool {
    let size: PixelSize
    let storage: PipelineFormat.Storage
    private let pool: CVPixelBufferPool
    private let limits: CFDictionary

    init?(size: PixelSize, storage: PipelineFormat.Storage) {
        guard VideoMath.canAllocatePlaybackFrame(width: size.width, height: size.height) else { return nil }
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
            kCVPixelBufferPixelFormatTypeKey as String: storage.pixelType,
            kCVPixelBufferBytesPerRowAlignmentKey as String: 64,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var result: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &result) == kCVReturnSuccess,
              let result else { return nil }
        self.pool = result
        self.size = size
        self.storage = storage
        let frameBytes = ((size.width * storage.bytesPerPixel + 63) & ~63) * size.height
        let capacity = max(5, min(8, (512 * 1024 * 1024) / frameBytes))
        limits = [kCVPixelBufferPoolAllocationThresholdKey as String: capacity] as CFDictionary
    }

    struct AllocationError: Error {
        let status: CVReturn
    }

    static func check(_ status: CVReturn, _ pixel: CVPixelBuffer?) throws -> CVPixelBuffer? {
        if status == kCVReturnWouldExceedAllocationThreshold { return nil }
        guard status == kCVReturnSuccess, let pixel else { throw AllocationError(status: status) }
        return pixel
    }

    func acquire() throws -> CVPixelBuffer? {
        var pixel: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &pixel)
        return try Self.check(status, pixel)
    }

    /// Paused VO redraws have no subsequent playback tick. Allow the GPU
    /// and Vision to retire their leases, without polling indefinitely.
    static func retryDelay(after attempts: Int) -> Int? {
        guard (0..<12).contains(attempts) else { return nil }
        return 50 << min(3, attempts)
    }
}
