import XCTest
import MetalFX
@testable import SuperResVideoPlayer

final class EnhancementStrengthTests: XCTestCase {
    /// A flat region with low-amplitude compression noise, a grey ramp,
    /// and a high-contrast cut. Exercise the real CAS and Neural kernels.
    private let width = 256, height = 144

    func testStrengthControlsTheWholeEffectForBothEngines() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = Renderer.loadShaderLibrary(device: device)
        for format in [MTLPixelFormat.bgra8Unorm, .rgba16Unorm] {
            let enhancer = try XCTUnwrap(EnhancementProcessor(device: device, library: library, pixelFormat: format))
            let bytes = format == .rgba16Unorm ? 8 : 4
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                       height: height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .shared
            let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            let readback = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            let pixels = (0..<(width * height)).map { i -> UInt8 in
                let x = i % width, y = i / width
                if x < 64 { return (x + y) % 2 == 0 ? 124 : 132 }
                // Unit-width steps include interior values between both neighbours.
                // On two-pixel bands every pixel is already a local min or max.
                if x < 144 {
                    let step = y < height / 4 ? x / 2 : x
                    return UInt8([48, 54, 69, 134, 175, 194, 202, 206][step % 8])
                }
                return x < 192 ? 32 : 218
            }
            var raw = [UInt8]()
            for value in pixels {
                for intensity in [value, value, value, 255] {
                    raw.append(intensity)
                    if bytes == 8 { raw.append(intensity) }
                }
            }
            let region = MTLRegionMake2D(0, 0, width, height)
            raw.withUnsafeBytes { input.replace(region: region, mipmapLevel: 0,
                                                withBytes: $0.baseAddress!, bytesPerRow: width * bytes) }
            for neural in [false, true] {
                func run(_ amount: Double, scaled: Bool = false, lineArt: Bool = false) throws -> [Double] {
                    let commands = try XCTUnwrap(queue.makeCommandBuffer())
                    let output = try XCTUnwrap(enhancer.process(input, neural: neural, strength: amount,
                                                                 upscaling: scaled, lineArt: lineArt,
                                                                 commandBuffer: commands))
                    let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
                    blit.copy(from: output, to: readback)
                    blit.endEncoding()
                    commands.commit()
                    commands.waitUntilCompleted()
                    XCTAssertEqual(commands.status, .completed)
                    var result = [UInt8](repeating: 0, count: raw.count)
                    result.withUnsafeMutableBytes {
                        readback.getBytes($0.baseAddress!, bytesPerRow: width * bytes, from: region, mipmapLevel: 0)
                    }
                    return stride(from: 0, to: result.count, by: bytes).map { i in
                        if bytes == 8 { return (Double(result[i]) + Double(result[i+1]) * 256) / 257 }
                        return Double(result[i])
                    }
                }

                let off = try run(0), quarter = try run(0.25), full = try run(1)
                let reference = pixels.map(Double.init)
                func peakError(_ lhs: [Double], _ rhs: [Double]) -> Double {
                    zip(lhs, rhs).map { abs($0 - $1) }.max()!
                }
                let difference = peakError(full, reference)
                let expected = zip(reference, full).map { $0 + 0.25 * ($1 - $0) }
                let error = peakError(quarter, expected)
                let label = "\(neural ? "Neural" : "Classic") \(bytes*8)bit"
                XCTAssertLessThan(peakError(off, reference), 0.001, label)
                XCTAssertGreaterThan(difference, 1.0, label)
                XCTAssertLessThanOrEqual(error, bytes == 8 ? 0.01 : 1.0, label)
                if neural && MTLFXSpatialScalerDescriptor.supportsDevice(device) {
                    XCTAssertTrue(enhancer.neuralSupported)
                }
                let line = Array(full[(height / 2 * width)..<(height / 2 * width + width)])
                let noise = line[4..<60].map { abs($0 - 128) }.reduce(0,+) / 56
                print("STRENGTH \(label) change=\(difference) quarterError=\(error) noise=\(noise)")
                if !neural {
                    XCTAssertLessThan(noise, 3.5, "Flat-area noise must be reduced")
                    let upscaled = try run(1, scaled: true)
                    let drawing = try run(1, scaled: true, lineArt: true)
                    let detail = (height / 2 * width + 72)..<(height / 2 * width + 136)
                    func boost(_ values: [Double]) -> Double {
                        detail.map { abs(values[$0] - reference[$0]) }.reduce(0,+)
                    }
                    print("DETAIL \(label) plain=\(boost(full)) withSR=\(boost(upscaled)) drawing=\(boost(drawing))")
                    XCTAssertLessThan(boost(upscaled), boost(full))
                    XCTAssertLessThan(boost(drawing), boost(upscaled))
                    XCTAssertLessThan(abs(drawing[12] - reference[12]), abs(full[12] - reference[12]))
                    XCTAssertGreaterThanOrEqual(line[180..<208].min()!, 31, "Dark halo")
                    XCTAssertLessThanOrEqual(line[180..<208].max()!, 219, "Bright halo")
                }
            }
        }
    }
}
