import Foundation
import Metal
import SuperResCore
import XCTest
@testable import SuperResVideoPlayer

enum ColorReference {
    static func srgb(_ linear: Double) -> Double {
        linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055
    }

    static func reference(_ code: Double, pq: Bool, limit: Double) -> Double {
        let nits: Double
        if pq {
            let p = pow(code, 32 / 2523)
            nits = 10000 * pow(max(0, p - 3424 / 4096) / (2413 / 128 - p * 2392 / 128), 16384 / 2610)
        } else {
            let a = 0.17883277, b = 1 - 4 * a, c = 0.5 - a * log(4 * a)
            let scene = code <= 0.5 ? code * code / 3 : (exp((code - c) / a) + b) / 12
            nits = 1000 * pow(scene, 1.2)
        }
        let peak = (pq ? 10000.0 : 1000.0) / 203
        let linear = nits / 203
        let knee = limit * 0.70
        if linear <= knee || peak <= limit { return linear }
        let x = (linear - knee) / (peak - knee)
        let slope = (peak - knee) / (limit - knee)
        return knee + (limit - knee) * (slope * x) / (1 + (slope - 1) * x)
    }
}

/// Read the actual 10-bit drawable encoding and the float EDR encoding.
/// Independent Double precision references, no calls to the shader's math.
final class ColorPixelTests: XCTestCase {
    private func signal(_ gamma: String, _ primaries: String) throws -> VideoSignal {
        let source = MPVPlayer.ColorInfo(gamma: gamma, primaries: primaries, maxLuminance: 0,
                                         bitDepth: 10, matrix: "bt.2020-ncl", range: "limited", signalPreserved: true)
        return try XCTUnwrap(VideoSignal(source))
    }

    private func render(_ colors: [SIMD3<Double>], signal: VideoSignal?, to target: DisplayColor,
                        comparison: ComparisonMode = .enhanced) throws -> [SIMD3<Double>] {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = Renderer.loadShaderLibrary(device: device)
        let pass = try XCTUnwrap(VideoPresentation(device: device, library: library, format: target.target.format))
        let width = colors.count
        func texture(_ format: MTLPixelFormat) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                      height: 1, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = [.shaderRead, .renderTarget]
            return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }
        let input = try texture(.rgba16Unorm), output = try texture(target.target.format)
        let area = MTLRegionMake2D(0, 0, width, 1)
        let pixels = colors.map { v -> SIMD4<UInt16> in
            func code(_ x: Double) -> UInt16 { UInt16((x * 65535).rounded()) }
            return SIMD4(code(v.x), code(v.y), code(v.z), 0)
        }
        pixels.withUnsafeBytes {
            input.replace(region: area, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = output
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(commands.makeRenderCommandEncoder(descriptor: descriptor))
        pass.draw(encoder: encoder, original: input, enhanced: input, canvas: CGSize(width: width, height: 1),
                  comparison: PictureComparison(mode: comparison), signal: signal, display: target)
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertEqual(commands.status, .completed)
        if output.pixelFormat == .rgba16Float {
            var values = [SIMD4<Float16>](repeating: .zero, count: width)
            values.withUnsafeMutableBytes {
                output.getBytes($0.baseAddress!, bytesPerRow: width * 8, from: area, mipmapLevel: 0)
            }
            return values.map {
                XCTAssertEqual($0.w, 1)
                return SIMD3(Double($0.x), Double($0.y), Double($0.z))
            }
        }
        var values = [UInt32](repeating: 0, count: width)
        values.withUnsafeMutableBytes {
            output.getBytes($0.baseAddress!, bytesPerRow: width * 4, from: area, mipmapLevel: 0)
        }
        return values.map { raw in
            XCTAssertEqual(raw >> 30, 3)
            return SIMD3(Double(raw & 1023), Double((raw >> 10) & 1023), Double((raw >> 20) & 1023)) / 1023
        }
    }

    func testHDRGrayRampsAreMonotonicAndRecoverHighlightsOnSDRAndEDR() throws {
        let codes = [0.0, 0.10, 0.25, 0.5, 0.580689, 0.75, 0.9, 1]
        let gray = codes.map { SIMD3<Double>(repeating: $0) }
        for transfer in ["pq", "hlg"] {
            let encoding = try signal(transfer, "bt.2020")
            for target in [DisplayColor.sdr, DisplayColor(target: .displayP3, headroom: 1),
                           DisplayColor(target: .linearP3, headroom: 1), DisplayColor(target: .linearP3, headroom: 4),
                           DisplayColor(target: .linearP3, headroom: 8)] {
                let actual = try render(gray, signal: encoding, to: target)
                let split = try render(gray, signal: encoding, to: target, comparison: .leftRight)
                XCTAssertEqual(actual, split)
                var last = -1.0
                for (code, value) in zip(codes, actual) {
                    let linear = ColorReference.reference(code, pq: transfer == "pq", limit: target.headroom)
                    let expected = target.target == .linearP3 ? linear : ColorReference.srgb(linear)
                    for i in 0..<3 {
                        XCTAssertEqual(value[i], expected, accuracy: 0.001 + 0.002 * expected, "\(transfer) \(code)")
                        XCTAssertLessThanOrEqual(value[i], target.headroom + 0.001)
                    }
                    XCTAssertGreaterThan(value.x, last)
                    last = value.x
                }
                if target.extended { XCTAssertGreaterThan(last, 3.9) }
                print("RAMP \(transfer) \(target.target) headroom=\(target.headroom) values=\(actual.map(\.x))")
            }
        }
    }

    func testPrimaryConversionAndSDRTransfer() throws {
        let middle = [SIMD3<Double>(repeating: 0.5)]
        let value = try render(middle, signal: signal("bt.1886", "bt.709"), to: .sdr)[0]
        XCTAssertEqual(value.x, ColorReference.srgb(pow(0.5, 2.4)), accuracy: 0.001)
        let colors = [SIMD3<Double>(0.75, 0.5, 0.5)]
        let p3 = DisplayColor(target: .displayP3, headroom: 1)
        let native = try render(colors, signal: signal("srgb", "display-p3"), to: p3)[0]
        XCTAssertEqual(native.x, 0.75, accuracy: 0.001)
        let red = pow((0.75 + 0.055) / 1.055, 2.4)
        let other = pow((0.5 + 0.055) / 1.055, 2.4)
        for (primaries, destination, column) in [
            ("bt.2020", p3, SIMD3(1.343578, -0.065298, 0.002822)),
            ("bt.2020", .sdr, SIMD3(1.660491, -0.12455, -0.018151)),
            ("display-p3", .sdr, SIMD3(1.22494, -0.04206, -0.019638))] {
            let result = try render(colors, signal: signal("srgb", primaries), to: destination)[0]
            for channel in 0..<3 {
                XCTAssertEqual(result[channel], ColorReference.srgb(other + column[channel] * (red - other)), accuracy: 0.001)
            }
        }
    }
}
