import CoreVideo
import Metal
import IOSurface
import XCTest
@testable import SuperResVideoPlayer

final class PlaybackTextureTests: XCTestCase {
    private func image(_ format: OSType, surface: Bool, seed: UInt8) throws -> CVPixelBuffer {
        let attributes: [String: Any] = surface
            ? [kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true]
            : [:]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 256, 144, format, attributes as CFDictionary, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        try populate(pixel, seed: seed)
        return pixel
    }

    private func populate(_ pixel: CVPixelBuffer, seed: UInt8) throws {
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixel, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to: UInt8.self)
        for j in 0..<8 { bytes[j] = seed &+ UInt8(j) }
    }

    func testReadbackAfterReuseEvictionAndReleaseDuringGPUWork() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Needs Metal") }
        let textures = PlaybackTextures(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        for (format, metal, stride) in [(PipelineFormat.coreVideo, PipelineFormat.metal, 8),
                                       (PipelineFormat.Fallback.coreVideo, PipelineFormat.Fallback.metal, 4),
                                       (kCVPixelFormatType_TwoComponent32Float, .rg32Float, 8)] {
            for surface in [true, false] {
                let pixels = try (0..<6).map { try image(format, surface: surface, seed: UInt8($0)) }
                let first = try XCTUnwrap(textures.texture(for: pixels[0], format: metal))
                XCTAssertEqual(first.iosurface != nil, surface)
                if surface {
                    XCTAssertTrue(first === textures.texture(for: pixels[0], format: metal))
                }
                try populate(pixels[0], seed: 80)
                let commands = try XCTUnwrap(queue.makeCommandBuffer())
                let output = try XCTUnwrap(device.makeBuffer(length: 256 * pixels.count, options: .storageModeShared))
                let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
                for (index, pixel) in pixels.enumerated() {
                    let texture = try XCTUnwrap(textures.texture(for: pixel, format: metal))
                    blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                              sourceSize: .init(width: 1, height: 1, depth: 1), to: output, destinationOffset: index * 256,
                              destinationBytesPerRow: 256, destinationBytesPerImage: 256)
                }
                blit.endEncoding()
                commands.commit()
                let next = try XCTUnwrap(textures.texture(for: pixels[0], format: metal))
                XCTAssertFalse(next === first)
                textures.removeAll()
                XCTAssertFalse(next === textures.texture(for: pixels[0], format: metal))
                commands.waitUntilCompleted()
                withExtendedLifetime(pixels) {}
                XCTAssertEqual(commands.status, .completed)
                for index in pixels.indices {
                    for j in 0..<stride {
                        let value = output.contents().load(fromByteOffset: index * 256 + j, as: UInt8.self)
                        XCTAssertEqual(value, UInt8((index == 0 ? 80 : index) + j))
                    }
                }
            }
        }
    }

    func testSingleBufferPoolCannotRecycleAFrameBeforeGPUCompletion() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Needs Metal") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let event = try XCTUnwrap(device.makeSharedEvent())
        let attrs: [String: Any] = [
            kCVPixelBufferWidthKey as String: 256, kCVPixelBufferHeightKey as String: 144,
            kCVPixelBufferPixelFormatTypeKey as String: PipelineFormat.coreVideo,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var pool: CVPixelBufferPool?
        XCTAssertEqual(CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool), kCVReturnSuccess)
        let source = try XCTUnwrap(pool)
        let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: 1] as CFDictionary
        let output = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        let textures = PlaybackTextures(device: device)
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        commands.encodeWaitForEvent(event, value: 1)
        let surfaceID = try autoreleasepool { () throws -> UInt32 in
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, source, limit, &buffer), kCVReturnSuccess)
            let pixel = try XCTUnwrap(buffer)
            try populate(pixel, seed: 70)
            let binding = try XCTUnwrap(textures.texture(for: pixel, format: .rgba16Unorm))
            let surface = try XCTUnwrap(binding.iosurface)
            let encoder = try XCTUnwrap(commands.makeBlitCommandEncoder())
            encoder.copy(from: binding, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                         sourceSize: .init(width: 1, height: 1, depth: 1), to: output, destinationOffset: 0,
                         destinationBytesPerRow: 256, destinationBytesPerImage: 256)
            encoder.endEncoding()
            PlaybackTextures.retainUntilCompleted(pixel, by: commands)
            commands.commit()
            textures.removeAll()
            return IOSurfaceGetID(surface)
        }
        var other: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, source, limit, &other)
        event.signaledValue = 1
        commands.waitUntilCompleted()
        XCTAssertEqual(status, kCVReturnWouldExceedAllocationThreshold)
        XCTAssertNil(other)
        XCTAssertEqual(commands.status, .completed)
        for j in 0..<8 {
            XCTAssertEqual(output.contents().load(fromByteOffset: j, as: UInt8.self), UInt8(70 + j))
        }
        XCTAssertEqual(CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, source, limit, &other), kCVReturnSuccess)
        let reused = try XCTUnwrap(CVPixelBufferGetIOSurface(other)?.takeUnretainedValue())
        XCTAssertEqual(IOSurfaceGetID(reused), surfaceID)
    }

    func testRefusesMismatchedPixelFormat() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Needs Metal") }
        let textures = PlaybackTextures(device: device)
        let pixel = try image(kCVPixelFormatType_32BGRA, surface: true, seed: 1)
        XCTAssertNil(textures.texture(for: pixel, format: .rgba16Unorm))
        XCTAssertNil(textures.texture(for: pixel, format: .rg32Float))
    }
}
