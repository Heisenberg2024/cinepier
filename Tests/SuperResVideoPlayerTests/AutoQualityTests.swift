import XCTest
import MetalFX
import SuperResCore
@testable import SuperResVideoPlayer

final class AutoQualityTests: XCTestCase {
    func testGPUSamplesSeparateLineArtFromTextureAndUniformFrames() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let probe = try XCTUnwrap(DetailProbe(device: device, library: Renderer.loadShaderLibrary(device: device)))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                   width: 640, height: 360, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead]
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        for kind in ["lines", "textured", "flat"] {
            var pixels = [UInt8]()
            for y in 0..<360 {
                for x in 0..<640 {
                    let level: UInt8
                    switch kind {
                    case "lines": level = (x + y / 3) % 47 < 5 ? 20 : 235
                    case "textured": level = UInt8(60 + (x * 13 + y * 17 + (x * y) % 53) % 85)
                    default: level = 128
                    }
                    pixels.append(contentsOf: [level, level, level, 255])
                }
            }
            pixels.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0,0,640,360), mipmapLevel: 0,
                                withBytes: $0.baseAddress!, bytesPerRow: 640 * 4)
            }
            let commands = try XCTUnwrap(queue.makeCommandBuffer())
            let sample = try XCTUnwrap(probe.encode(texture, on: commands))
            commands.commit()
            commands.waitUntilCompleted()
            XCTAssertEqual(commands.status, .completed)
            XCTAssertEqual(DetailProbe.isLineArt(sample), kind == "lines")
        }
    }

    func testScalerAcceptsAllTiersAndRejectsInvalidTextures() throws {
        guard let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device)
        else { throw XCTSkip("No MetalFX scaler") }
        let source = PixelSize(640,360)
        for factor in [1.3, 1.5, 2] {
            let scale = try XCTUnwrap(SpatialPass(device: device, input: source, factor: factor,
                                                  format: .rgba16Unorm, hdr: false))
            XCTAssertEqual(PixelSize(scale.output.width,scale.output.height), source.upscaled(by: factor))
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                      width: 640, height: 360, mipmapped: false)
            let wrong = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            let queue = try XCTUnwrap(device.makeCommandQueue())
            let commands = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertNil(scale.encode(wrong, on: commands))
        }
        XCTAssertNil(SpatialPass(device: device, input: PixelSize(7680,4320), factor: 2,
                                 format: .rgba16Unorm, hdr: false))
        XCTAssertNil(SpatialPass(device: device, input: source, factor: 1.5, format: .invalid, hdr: false))
    }

    func testFrameSerialCountsContentAndRedrawsSeparately() {
        var clock = MPVPlayer.FrameSequence()
        clock.publish(redraw: false)
        let first = clock.input
        for _ in 0..<2 { clock.publish(redraw: true) }
        XCTAssertEqual(clock.publication, 3)
        XCTAssertEqual(clock.input, first)
        clock.publish(redraw: false)
        XCTAssertEqual(clock.input, first + 1)
        let seen = clock.input
        // Two unseen inputs and a redraw of the third new picture. The
        // renderer must still observe exactly two missed input frames.
        for _ in 0..<3 { clock.publish(redraw: false) }
        clock.publish(redraw: true)
        XCTAssertEqual(clock.input - seen - 1, 2)
        XCTAssertEqual(clock.publication, 8)
    }

    func testMetalCallbacksCannotRepopulateRetiredPictureFeedback() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        var mailbox = RenderFeedback()
        for _ in 0..<128 {
            let retired = mailbox
            let commands = try XCTUnwrap(queue.makeCommandBuffer())
            commands.onPlaybackCompletion { _ in
                retired.record(milliseconds: 90, processed: true, lineArt: true, success: true)
                retired.record(milliseconds: 0, processed: true, lineArt: nil, success: false)
            }
            // Model a close or seek during encoding. A retired copy can
            // neither write to nor drain the new window after completion.
            mailbox.reset()
            let active = mailbox
            commands.onPlaybackCompletion { _ in
                active.record(milliseconds: 4, processed: true, lineArt: false, success: true)
            }
            commands.commit()
            commands.waitUntilCompleted()
            XCTAssertEqual(commands.status, .completed)
            let old = retired.take()
            XCTAssertNil(old.meanGPU)
            XCTAssertNil(old.lineArt)
            XCTAssertFalse(old.failed)
            let result = mailbox.take()
            XCTAssertEqual(result.meanGPU, 4)
            XCTAssertEqual(result.lineArt, false)
            XCTAssertFalse(result.failed)
            XCTAssertNil(active.take().meanGPU)
        }
    }

    func testMetalCallbackConsumesItsCaptureOnce() {
        let feedback = MotionFeedback()
        let pending = MetalCallback<Int> { value in
            feedback.complete(.init(input: UInt64(value), phase: 0), generated: nil, gpu: 0.001, success: true)
        }
        DispatchQueue.concurrentPerform(iterations: 128) { pending.deliver($0) }
        XCTAssertEqual(feedback.take().completed, 1)
    }

    func testResetWhileMetalFeedbackIsInFlight() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        var mailbox = RenderFeedback()
        for _ in 0..<128 {
            let snapshot = mailbox
            let motion = MotionFeedback()
            let commands = try XCTUnwrap(queue.makeCommandBuffer())
            commands.onPlaybackCompletion { _ in
                snapshot.record(milliseconds: 20, processed: true, lineArt: true, success: true)
                motion.record(.interpolation, seconds: 0.002)
            }
            commands.commit()
            // Race the completion. Regardless of order, the next generation
            // starts empty and the motion sample reaches its original owner.
            mailbox.reset()
            commands.waitUntilCompleted()
            XCTAssertEqual(commands.status, .completed)
            XCTAssertEqual(motion.take().interpolationGPU.mean, 0.002)
            XCTAssertNil(mailbox.take().meanGPU)
            XCTAssertNil(snapshot.take().lineArt)
        }
    }

    func testFrameFeedbackIgnoresRedrawsAndLateSamples() {
        let first = RenderFeedback()
        let second = RenderFeedback()
        first.record(milliseconds: 120, processed: false, lineArt: nil, success: true)
        XCTAssertNil(first.take().meanGPU)
        DispatchQueue.concurrentPerform(iterations: 128) { i in
            first.record(milliseconds: 5, processed: true, lineArt: nil, success: true)
            second.record(milliseconds: 1, processed: true, lineArt: nil, success: i > 0)
        }
        XCTAssertEqual(first.take().meanGPU, 5)
        let result = second.take()
        XCTAssertEqual(result.meanGPU, 1)
        XCTAssertTrue(result.failed)
        XCTAssertNil(second.take().meanGPU)
    }
}
