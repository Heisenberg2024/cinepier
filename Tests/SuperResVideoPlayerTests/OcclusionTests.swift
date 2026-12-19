import CoreVideo
import Metal
import XCTest
@testable import SuperResVideoPlayer

/// A textured plane slides behind an opaque post and stationary glyph.
/// Compare the actual Vision + Metal reconstruction with known intermediate
/// positions, including the newly revealed and covered strips.
final class OcclusionTests: XCTestCase {
    let width = 960, height = 540

    /// BGRA. The red marker and the green occluder cannot be confused
    /// with the grayscale moving background or the fixed white glyph.
    private func pixel(x: Int, y: Int, offset: Int) -> SIMD4<UInt8> {
        if (458..<502).contains(x) && (48..<472).contains(y) { return SIMD4(16, 228, 12, 255) }
        if (260..<266).contains(x) && (430..<468).contains(y) { return SIMD4(repeating: 255) }
        let u = x - offset
        if (272..<302).contains(u) && (138..<226).contains(y) { return SIMD4(12, 20, 232, 255) }
        let level = UInt8(20 + ((u / 9 &* 71 ^ y / 11 &* 33) & 127))
        return SIMD4(level, level, level, 255)
    }

    private func frame(_ offset: Int) throws -> CVPixelBuffer {
        var value: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                                          kCVPixelBufferMetalCompatibilityKey as String: true]
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                            attributes as CFDictionary, &value), kCVReturnSuccess)
        let buffer = try XCTUnwrap(value)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        for y in 0..<height {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: SIMD4<UInt8>.self)
            for x in 0..<width { row[x] = pixel(x: x, y: y, offset: offset) }
        }
        return buffer
    }

    func testMeasuredMotionAcrossOccluderAndBackgroundReveal() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = Renderer.loadShaderLibrary(device: device)
        let kernel = try await device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "warpBlendKernel")))
        let textures = PlaybackTextures(device: device)
        let estimator = OpticalFlowEstimator(device: device)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .shaderWrite]
        let result = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let endpoints = try [frame(0), frame(12)]
        defer { withExtendedLifetime(endpoints) {} }
        for reverse in [false, true] {
            let a = endpoints[reverse ? 1 : 0], b = endpoints[reverse ? 0 : 1]
            estimator.reset()
            estimator.requestFlow(previous: a, current: b, previousTime: 0, currentTime: 1,
                                  highRate: reverse, serial: 1)
            await withCheckedContinuation { done in estimator.afterPending { done.resume() } }
            let flow = try XCTUnwrap(estimator.outcome(serial: 1)?.flow)
            XCTAssertEqual(flow.motionTexture.width, reverse ? 640 : width)
            let first = try XCTUnwrap(textures.texture(for: a, format: .bgra8Unorm))
            let last = try XCTUnwrap(textures.texture(for: b, format: .bgra8Unorm))
            for phase in [Float(1) / 3, 0.5, Float(2) / 3] {
                let command = try XCTUnwrap(queue.makeCommandBuffer())
                let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
                encoder.setComputePipelineState(kernel)
                for (slot, image) in [first, last, flow.motionTexture, result].enumerated() {
                    encoder.setTexture(image, index: slot)
                }
                var t = phase
                encoder.setBytes(&t, length: MemoryLayout<Float>.stride, index: 0)
                encoder.dispatchThreads(.init(width: width, height: height, depth: 1),
                                        threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
                encoder.endEncoding()
                command.commit()
                await command.completed()
                XCTAssertEqual(command.status, .completed)
                let offset = Int((12 * (reverse ? 1 - phase : phase)).rounded())
                try check(result, offset: offset, field: flow.motionTexture.width)
            }
        }
    }

    private func check(_ image: MTLTexture, offset: Int, field: Int) throws {
        var output = [SIMD4<UInt8>](repeating: .zero, count: width * height)
        output.withUnsafeMutableBytes {
            image.getBytes($0.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height),
                           mipmapLevel: 0)
        }
        var marker = [Int]()
        var errors = 0, reference = 0, occluded = 0, spill = 0, caption = 0
        for y in 96..<460 {
            for x in 160..<800 {
                let p = output[y * width + x]
                if (148..<216).contains(y), p.z > 185, p.y < 64 { marker.append(x) }
                if (460..<500).contains(x), p.y < 210 { occluded += 1 }
                if (444..<456).contains(x) || (504..<516).contains(x) {
                    if p.y > 182 && p.z < 85 { spill += 1 }
                }
                if (260..<266).contains(x), y >= 430, p.z < 230 { caption += 1 }
                if (570..<800).contains(x), y.isMultiple(of: 3) {
                    let expected = Int(pixel(x: x, y: y, offset: offset).z)
                    let anchor = Int(pixel(x: x, y: y, offset: offset <= 6 ? 0 : 12).z)
                    errors += abs(Int(p.z) - expected)
                    reference += abs(anchor - expected)
                }
            }
        }
        let center = Double(marker.reduce(0, +)) / Double(max(1, marker.count))
        let relative = Double(errors) / Double(reference)
        print("OCCLUSION field=\(field) offset=\(offset) center=\(center) relativeError=\(relative) " +
              "postErrors=\(occluded) spill=\(spill) captionErrors=\(caption)")
        XCTAssertEqual(center, 286.5 + Double(offset), accuracy: 2)
        XCTAssertLessThan(relative, 0.55, "Reconstruction must outperform the nearest source frame")
        XCTAssertEqual(occluded, 0)
        XCTAssertEqual(spill, 0)
        XCTAssertEqual(caption, 0)
    }
}
