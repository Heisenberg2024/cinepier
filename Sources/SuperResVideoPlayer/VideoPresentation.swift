import CoreGraphics
import Metal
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
              canvas: CGSize, comparison: PictureComparison) {
        let fit = Self.rect(source: PixelSize(original.width, original.height), canvas: canvas)
        guard !fit.isEmpty else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setViewport(MTLViewport(originX: fit.minX, originY: fit.minY, width: fit.width,
                                        height: fit.height, znear: 0, zfar: 1))
        encoder.setFragmentTexture(enhanced, index: 0)
        encoder.setFragmentTexture(original, index: 1)
        var params = SIMD2<Float>(Float(comparison.mode.rawValue), Float(comparison.position))
        encoder.setFragmentBytes(&params, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }
}
