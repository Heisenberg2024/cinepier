import MetalFX
import XCTest
@testable import SuperResVideoPlayer

final class ReconstructionTests: XCTestCase {
    /// The fused path samples at the centers of the original 2×2 blocks.
    /// Check the corners too: clamping to the enlarged image's outermost
    /// texel instead of the first/last block would shift the CAS border.
    func testNeuralBlockSamplingMatchesSeparateDownsampleAtEdges() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = Renderer.loadShaderLibrary(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let w = 65, h = 37
        func texture(_ scale: Int) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm,
                                                                width: w * scale, height: h * scale, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .shared
            return try XCTUnwrap(device.makeTexture(descriptor: desc))
        }
        let big = try texture(2), small = try texture(1), reference = try texture(1), fused = try texture(1)
        var pixels: [SIMD4<UInt16>] = []
        for y in 0..<(2 * h) {
            for x in 0..<(2 * w) {
                let v = UInt16(25000 + (x * 37 + y * 17) % 5000 + (x % 2 - y % 2) * 6000)
                pixels.append(SIMD4(v, .max - v, v, .max))
            }
        }
        pixels.withUnsafeBytes {
            big.replace(region: MTLRegionMake2D(0,0,2*w,2*h), mipmapLevel: 0,
                        withBytes: $0.baseAddress!, bytesPerRow: w * 16)
        }
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        func run(_ name: String, from input: MTLTexture, to output: MTLTexture) throws {
            let kernel = try XCTUnwrap(library.makeFunction(name: name))
            let encoder = try XCTUnwrap(commands.makeComputeCommandEncoder())
            encoder.setComputePipelineState(try device.makeComputePipelineState(function: kernel))
            encoder.setTexture(input, index: 0)
            encoder.setTexture(output, index: 1)
            if name == "enhanceKernel" {
                encoder.setTexture(small, index: 2)
                var params: [Float] = [0.46, 0.46, 1]
                encoder.setBytes(&params, length: 12, index: 0)
            }
            encoder.dispatchThreads(.init(width: w, height: h, depth: 1),
                                    threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
            encoder.endEncoding()
        }
        try run("downsampleKernel", from: big, to: small)
        try run("enhanceKernel", from: small, to: reference)
        try run("enhanceKernel", from: big, to: fused)
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertEqual(commands.status, .completed)
        func read(_ texture: MTLTexture) -> [UInt16] {
            var result = [UInt16](repeating: 0, count: w * h * 4)
            result.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: w * 8, from: MTLRegionMake2D(0,0,w,h), mipmapLevel: 0)
            }
            return result
        }
        let delta = zip(read(reference), read(fused)).map { abs(Int($0) - Int($1)) }.max()
        XCTAssertLessThanOrEqual(try XCTUnwrap(delta), 3)
    }
}
