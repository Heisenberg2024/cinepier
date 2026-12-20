import CoreVideo
import IOSurface
import MetalKit
import CinePierCore
import XCTest
@testable import CinePier

extension NetworkPlaybackTests {
    func testSoftwareSurfaceSwitchesPrecisionWithoutExtraColorCopy() async throws {
        let base = try server()
        let player = MPVPlayer()
        defer { player.shutdown() }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let cache = PlaybackTextures(device: device)
        for file in ["sixty", "pq", "hlg", "sixty"] {
            let packed = file == "sixty"
            player.load(try MediaSource(network: base + "/" + file + ".mp4"))
            try await waitFor("a decoded \(file) surface") { player.latestFrame != nil }
            let frame = try XCTUnwrap(player.latestFrame)
            let image = frame.pixelBuffer
            let format = packed ? PipelineFormat.Fallback.coreVideo : PipelineFormat.coreVideo
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(image), format, file)
            let bytes = CVPixelBufferGetBytesPerRow(image)
            XCTAssertEqual(bytes, CVPixelBufferGetWidth(image) * (packed ? 4 : 8))
            XCTAssertEqual(bytes % 64, 0)
            let texture = try XCTUnwrap(cache.texture(for: image, format: player.renderSource.format))
            let surface = try XCTUnwrap(CVPixelBufferGetIOSurface(image)?.takeUnretainedValue())
            XCTAssertTrue(try XCTUnwrap(texture.iosurface) === surface)
            XCTAssertEqual(texture.pixelFormat, packed ? .bgra8Unorm : .rgba16Unorm)
        }
    }

    func testSoftwarePoolBackpressureRecoversAfterConsumersReleaseFrames() async throws {
        let base = try server()
        let player = MPVPlayer()
        defer { player.shutdown() }
        player.load(try MediaSource(network: base + "/sixty.mp4"))
        var held: [MPVPlayer.Frame] = []
        try await waitFor("eight distinct retained frames") {
            if let frame = player.latestFrame, frame.serial != held.last?.serial { held.append(frame) }
            return held.count == 8
        }
        let last = try XCTUnwrap(held.last?.serial)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(player.latestFrame?.serial, last)
        held.removeAll()
        try await waitFor("a new publish after a bounded allocation stall") {
            (player.latestFrame?.serial ?? 0) > last
        }
    }
}
