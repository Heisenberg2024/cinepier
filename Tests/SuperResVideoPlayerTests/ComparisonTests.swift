import XCTest
import AppKit
import Metal
import SuperResCore
@testable import SuperResVideoPlayer

final class ComparisonTests: XCTestCase {
    func testComparisonPixelsMatchBothFullViewsAndPreserveBlackBars() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Needs Metal") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let pipeline = try XCTUnwrap(VideoPresentation(device: device, library: Renderer.loadShaderLibrary(device: device),
                                                       format: PipelineFormat.drawable))
        func texture(_ width: Int, _ height: Int, _ format: MTLPixelFormat) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                 height: height, mipmapped: false)
            desc.storageMode = .shared
            desc.usage = [.shaderRead, .renderTarget]
            return try XCTUnwrap(device.makeTexture(descriptor: desc))
        }
        let canvas = CGSize(width: 240, height: 180)
        let output = try texture(240, 180, PipelineFormat.drawable)
        for size in [PixelSize(128,64), PixelSize(64,128)] {
            let first = try texture(size.width, size.height, .rgba16Unorm)
            // Deliberately different aspect after odd-size alignment.
            let second = try texture(size.width * 2 - 2, size.height * 2, .rgba16Unorm)
            for (index, image) in [first, second].enumerated() {
                var pixels = [UInt16]()
                for y in 0..<image.height {
                    for x in 0..<image.width {
                        pixels.append(contentsOf: [UInt16(index * 50000), UInt16(x * 192), UInt16(y * 192), .max])
                    }
                }
                pixels.withUnsafeBytes {
                    image.replace(region: MTLRegionMake2D(0,0,image.width,image.height), mipmapLevel: 0,
                                  withBytes: $0.baseAddress!, bytesPerRow: 8 * image.width)
                }
            }
            func render(_ mode: ComparisonMode, at position: Double = 0.5) throws -> [UInt32] {
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = output
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                pass.colorAttachments[0].clearColor = MTLClearColorMake(0,0,0,1)
                let commands = try XCTUnwrap(queue.makeCommandBuffer())
                let encoder = try XCTUnwrap(commands.makeRenderCommandEncoder(descriptor: pass))
                pipeline.draw(encoder: encoder, original: first, enhanced: second, canvas: canvas,
                              comparison: PictureComparison(mode: mode, position: position))
                encoder.endEncoding()
                commands.commit()
                commands.waitUntilCompleted()
                XCTAssertEqual(commands.status, .completed)
                var bytes = [UInt32](repeating: 0, count: 240 * 180)
                bytes.withUnsafeMutableBytes {
                    output.getBytes($0.baseAddress!, bytesPerRow: 240 * 4, from: MTLRegionMake2D(0,0,240,180), mipmapLevel: 0)
                }
                return bytes
            }
            let before = try render(.original), after = try render(.enhanced)
            let fit = size.width > size.height ? CGRect(x: 0, y: 30, width: 240, height: 120)
                                                : CGRect(x: 75, y: 0, width: 90, height: 180)
            XCTAssertEqual(VideoPresentation.rect(source: size, canvas: canvas), fit)
            for mode in [ComparisonMode.leftRight, .topBottom] {
                for position in [0.24, 0.5, 0.77] {
                    let shown = try render(mode, at: position)
                    var mismatch = 0, originalPixels = 0, enhancedPixels = 0
                    for i in shown.indices {
                        let point = CGPoint(x: Double(i % 240) + 0.5, y: Double(i / 240) + 0.5)
                        if !fit.contains(point) {
                            if shown[i] & 0x3fffffff != 0 { mismatch += 1 }
                            continue
                        }
                        let fraction = mode == .leftRight ? (point.x - fit.minX) / fit.width
                                                           : (point.y - fit.minY) / fit.height
                        if fraction < position { originalPixels += 1 } else { enhancedPixels += 1 }
                        if shown[i] != (fraction < position ? before[i] : after[i]) || before[i] == after[i] {
                            mismatch += 1
                        }
                    }
                    XCTAssertEqual(mismatch, 0, "\(size) \(mode) \(position)")
                    XCTAssertGreaterThan(originalPixels, 0)
                    XCTAssertGreaterThan(enhancedPixels, 0)
                }
            }
        }
    }

    @MainActor
    func testOriginalKeyIgnoresTextEntryModifiersAndStrayRepeatsAndReleasesAcrossFocusChanges() throws {
        func event(_ type: NSEvent.EventType = .keyDown, flags: NSEvent.ModifierFlags = [],
                   repeated: Bool = false, code: UInt16 = 9) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                            timestamp: 1, windowNumber: 0, context: nil,
                                            characters: "v", charactersIgnoringModifiers: "v",
                                            isARepeat: repeated, keyCode: code))
        }
        var key = OriginalKey()
        for flags in [NSEvent.ModifierFlags.command, .shift, .control, .option] {
            XCTAssertFalse(key.consume(try event(flags: flags), allowed: true))
        }
        XCTAssertFalse(key.consume(try event(), allowed: false))
        XCTAssertFalse(key.consume(try event(repeated: true), allowed: true))
        XCTAssertFalse(key.held)
        XCTAssertTrue(key.consume(try event(), allowed: true))
        XCTAssertTrue(key.consume(try event(repeated: true), allowed: true))
        XCTAssertFalse(key.consume(try event(.keyUp, code: 1), allowed: true))
        XCTAssertTrue(key.held)
        XCTAssertTrue(key.consume(try event(.keyUp, flags: .option), allowed: false))
        XCTAssertFalse(key.held)
    }

    func testDividerMapsOnlyThePictureAndCannotLeaveTheImage() {
        let fit = CGRect(x: 75, y: 30, width: 90, height: 120)
        XCTAssertEqual(PictureComparison.position(at: CGPoint(x: 111,y: 60), in: fit, mode: .leftRight), 0.4)
        XCTAssertEqual(PictureComparison.position(at: CGPoint(x: 111,y: 60), in: fit, mode: .topBottom), 0.25)
        XCTAssertEqual(PictureComparison.position(at: .zero, in: fit, mode: .topBottom), 0.02)
        XCTAssertEqual(PictureComparison.position(at: CGPoint(x: 200,y: 0), in: fit, mode: .leftRight), 0.98)
        XCTAssertEqual(PictureComparison.position(at: .zero, in: .zero, mode: .leftRight), 0.5)
    }

    @MainActor
    func testPressReleaseSplitAndAllOffDoNotMutateSourceOrOriginalPreferences() async throws {
        let key = "srv-compare-\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { store.removePersistentDomain(forName: key) }
        let model = PlayerViewModel(store: store)
        defer { model.mpv.shutdown() }
        model.imageMode = .neural
        model.enhancementStrength = 0.84
        model.resolutionMode = .x2
        model.frameInterpolationMultiplier = 3
        model.compareMode = .topBottom
        model.dividerPosition = 0.34
        let settings = model.pictureRequest
        model.previewOriginal = true
        XCTAssertEqual(model.comparison.mode, .original)
        model.previewOriginal = false
        XCTAssertEqual(model.comparison, PictureComparison(mode: .topBottom, position: 0.34))
        XCTAssertEqual(model.pictureRequest, settings)
        XCTAssertEqual(model.frameInterpolationMultiplier, 3)
        XCTAssertEqual(PictureComparison(mode: .leftRight, position: .nan).position, 0.5)
        model.disableAllEffects()
        XCTAssertEqual(model.comparison.mode, .enhanced)
        XCTAssertEqual(model.imageMode, .off)
        XCTAssertEqual(model.resolutionMode, .off)
        XCTAssertEqual(model.frameInterpolationMultiplier, 1)
        XCTAssertEqual(model.enhancementStrength, 0.84)
        XCTAssertEqual(model.playbackState, .idle)
    }
}
