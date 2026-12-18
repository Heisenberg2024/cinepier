import CoreVideo
import Metal

/// The pixel format the **playback** pipeline runs at, in one place so the
/// three representations can never drift apart: what mpv is asked to write,
/// what CoreVideo allocates, and what Metal sees.
///
/// Playback attempts the higher precision software format first. Pixel
/// precision alone does not tell us how HDR was mapped. Export stays SDR.
enum PipelineFormat {

    /// What `MPV_RENDER_PARAM_SW_FORMAT` is set to. Undocumented but probed
    /// as working. Check the result of mpv_render_context_render at runtime.
    static let mpvSoftwareFormat = "rgba64le"

    /// R,G,B,A × 16-bit little-endian — the CoreVideo layout matching
    /// `mpvSoftwareFormat` byte for byte.
    static let coreVideo: OSType = kCVPixelFormatType_64RGBALE

    /// The Metal view of the same memory. Used for every *texture* in the
    /// pipeline — the frame wrap, MetalFX in/out, warp and enhance targets.
    static let metal: MTLPixelFormat = .rgba16Unorm

    /// CAMetalLayer accepts this 10-bit format, unlike rgba16Unorm.
    /// Keeping the layer format fixed avoids view and texture-cache churn.
    /// The active colorspace is sRGB. No PQ passthrough is inferred.
    static let drawable: MTLPixelFormat = .rgb10a2Unorm

    // MARK: 8-bit fallback

    /// If a machine's libmpv rejects the 16-bit format (it is undocumented,
    /// so a future build could drop it), the player falls back to these and
    /// behaves exactly as it did before.
    enum Fallback {
        static let mpvSoftwareFormat = "bgr0"
        static let coreVideo: OSType = kCVPixelFormatType_32BGRA
        static let metal: MTLPixelFormat = .bgra8Unorm
    }
}
