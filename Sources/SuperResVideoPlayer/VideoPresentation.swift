import CoreGraphics
import Metal
import simd
import SuperResCore

enum ComparisonMode: Int, CaseIterable, Sendable {
    case enhanced, original, leftRight, topBottom

    var isSplit: Bool { self == .leftRight || self == .topBottom }
}

struct PictureComparison: Equatable, Sendable {
    let mode: ComparisonMode
    let position: Double

    static func position(at point: CGPoint, in rect: CGRect, mode: ComparisonMode) -> Double {
        guard !rect.isEmpty, mode.isSplit else { return 0.5 }
        let value = mode == .leftRight ? (point.x - rect.minX) / rect.width : (point.y - rect.minY) / rect.height
        return PictureComparison(mode: mode, position: value).position
    }

    init(mode: ComparisonMode = .enhanced, position: Double = 0.5) {
        self.mode = mode
        self.position = position.isFinite ? min(0.98, max(0.02, position)) : 0.5
    }
}

/// D65 RGB to XYZ. Derive the linear transforms from chromaticities once
/// and multiply on the CPU per draw, never invert a matrix per pixel.
private extension VideoSignal.Primaries {
    static func toXYZ(_ r: SIMD2<Float>, _ g: SIMD2<Float>, _ b: SIMD2<Float>) -> simd_float3x3 {
        func xyz(_ xy: SIMD2<Float>) -> SIMD3<Float> {
            SIMD3(xy.x, xy.y, 1 - xy.x - xy.y) / xy.y
        }
        let basis = simd_float3x3(columns: (xyz(r), xyz(g), xyz(b)))
        let scale = basis.inverse * xyz(SIMD2(0.3127, 0.3290))
        return basis * simd_float3x3(diagonal: scale)
    }

    static let rec709 = toXYZ([0.640, 0.330], [0.300, 0.600], [0.150, 0.060])
    static let rec2020 = toXYZ([0.708, 0.292], [0.170, 0.797], [0.131, 0.046])
    static let p3 = toXYZ([0.680, 0.320], [0.265, 0.690], [0.150, 0.060])
    static let smpte = toXYZ([0.630, 0.340], [0.310, 0.595], [0.155, 0.070])
    static let pal = toXYZ([0.640, 0.330], [0.290, 0.600], [0.150, 0.060])
    static let toSRGB = rec709.inverse
    static let toP3 = p3.inverse

    var xyz: simd_float3x3 {
        switch self {
        case .bt709: return Self.rec709
        case .bt2020: return Self.rec2020
        case .displayP3: return Self.p3
        case .smpteC: return Self.smpte
        case .ebu: return Self.pal
        }
    }
}

/// Mirrors VideoColorParameters in Shaders.metal. All members align to 16 bytes.
private struct VideoColorParameters {
    var matrix = matrix_identity_float3x3
    var sourceY = SIMD4<Float>.zero
    var outputY = SIMD4<Float>.zero
    var options = SIMD4<Float>.zero

    init(signal: VideoSignal?, display: DisplayColor) {
        guard let signal else { return }
        let target: VideoSignal.Primaries = display.target == .sRGB ? .bt709 : .displayP3
        let source = signal.primaries.xyz
        let destination = target.xyz
        if signal.primaries != target {
            matrix = (target == .bt709 ? VideoSignal.Primaries.toSRGB : VideoSignal.Primaries.toP3) * source
        } else if display.target != .linearP3 {
            if signal.transfer == .sRGB { return }
            if signal.transfer == .bt1886 {
                options.x = -1 // direct BT.1886 to sRGB for ordinary SDR
                return
            }
        }
        sourceY = SIMD4(source[0].y, source[1].y, source[2].y, 0)
        outputY = SIMD4(destination[0].y, destination[1].y, destination[2].y, 0)
        let limit = display.target == .linearP3 && signal.transfer.hdr ? Float(display.headroom) : 1
        let peak: Float = (signal.transfer == .hlg ? 1000 : 10000) / 203
        let knee = limit * 0.70
        // A rational shoulder tangent to the unclipped response at the
        // knee, mapping the signal maximum to the available display limit.
        let rolloff = peak > limit ? 1 / (limit - knee) - 1 / (peak - knee) : 0
        options = SIMD4(Float(signal.transfer.rawValue), limit, display.target == .linearP3 ? 1 : 0, rolloff)
    }
}

/// Both views of an image share one source timestamp, one viewport,
/// one shader and the same drawable color space. Only the final sample
/// changes when the user holds V or moves the divider.
struct VideoPresentation {
    private let pipeline: MTLRenderPipelineState

    init?(device: MTLDevice, library: MTLLibrary, format: MTLPixelFormat) {
        guard let vertex = library.makeFunction(name: "videoVertexShader"),
              let fragment = library.makeFunction(name: "videoFragmentShader") else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = format
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.pipeline = pipeline
    }

    /// Use source dimensions for both branches, including after even-pixel
    /// rounding of a 1.3× output. SwiftUI uses the same fit in view points.
    static func rect(source: PixelSize, canvas: CGSize) -> CGRect {
        guard source.valid, canvas.width > 0, canvas.height > 0 else { return .zero }
        let factor = min(canvas.width / Double(source.width), canvas.height / Double(source.height))
        let width = Double(source.width) * factor
        let height = Double(source.height) * factor
        return CGRect(x: (canvas.width - width) / 2, y: (canvas.height - height) / 2,
                      width: width, height: height)
    }

    func draw(encoder: MTLRenderCommandEncoder, original: MTLTexture, enhanced: MTLTexture,
              canvas: CGSize, comparison: PictureComparison,
              signal: VideoSignal? = nil, display: DisplayColor = .sdr) {
        let fit = Self.rect(source: PixelSize(original.width, original.height), canvas: canvas)
        guard !fit.isEmpty else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setViewport(MTLViewport(originX: fit.minX, originY: fit.minY, width: fit.width,
                                        height: fit.height, znear: 0, zfar: 1))
        encoder.setFragmentTexture(enhanced, index: 0)
        encoder.setFragmentTexture(original, index: 1)
        var params = SIMD2<Float>(Float(comparison.mode.rawValue), Float(comparison.position))
        encoder.setFragmentBytes(&params, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        var color = VideoColorParameters(signal: signal, display: display)
        encoder.setFragmentBytes(&color, length: MemoryLayout<VideoColorParameters>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }
}
