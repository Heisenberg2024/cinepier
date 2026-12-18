import XCTest
import CoreVideo
import Metal
import SuperResCore
@testable import SuperResVideoPlayer

final class VideoStorageTests: XCTestCase {
    func testDrawableBudgetKeepsRoomForFullRateRendering() {
        for hz in [0, 60, 75, 90, 120, 144] {
            XCTAssertEqual(DisplayTiming.drawableCount(screenHz: hz), 3)
        }
        XCTAssertEqual(DisplayTiming.drawableCount(screenHz: 180), 2)
        XCTAssertEqual(DisplayTiming.drawableCount(screenHz: 240), 2)
    }

    func testPresentationLeadNeedsRealPresentationsAndValidTargets() {
        var feedback = MotionFeedback.Window()
        let midpoint = MotionPlan(mode: .auto, nominalFPS: 60, displayHz: 120)
        var tuning = DisplayTiming()
        tuning.observe(feedback, plan: midpoint)
        XCTAssertEqual(tuning.lead, 0)
        feedback.presented = 120
        feedback.submitToPresent.add(0.024)
        // Repeated redraws without usable media timestamps don't qualify.
        tuning.observe(feedback, plan: midpoint)
        XCTAssertEqual(tuning.lead, 0)
        feedback.clockError.add(0.028)
        tuning.observe(feedback, plan: midpoint)
        XCTAssertGreaterThan(tuning.lead, 0)
        XCTAssertLessThan(tuning.lead, 1 / 120)
        feedback.notPresented = 12
        tuning.observe(feedback, plan: midpoint)
        XCTAssertEqual(tuning.lead, 0)
        feedback.notPresented = 0
        tuning.observe(feedback, plan: MotionPlan(mode: .x3, nominalFPS: 24, displayHz: 120))
        XCTAssertEqual(tuning.lead, 0)
    }

    func testCompactOutputRequiresKnownEightBitSDR() {
        func choose(_ format: String?, gamma: String? = "bt.1886", primaries: String? = "bt.709",
                    peak: Double = 0) -> PipelineFormat.Storage {
            let source = MPVPlayer.ColorInfo(gamma: gamma, primaries: primaries, maxLuminance: peak,
                                            bitDepth: VideoMath.bitDepth(fromPixelFormat: format),
                                            pixelFormat: format)
            return PipelineFormat.storage(for: source)
        }
        XCTAssertEqual(choose("nv12"), .bgra8)
        XCTAssertEqual(choose("yuv420p", primaries: "bt.601-625"), .bgra8)
        XCTAssertEqual(choose("yuv420p", gamma: "srgb"), .bgra8)
        for format in [nil, "new-format", "p010", "yuv420p10le", "yuv422p12", "rgb48"] {
            XCTAssertEqual(choose(format), .rgba16)
        }
        for gamma in [nil, "pq", "hlg", "log", "linear"] {
            XCTAssertEqual(choose("nv12", gamma: gamma), .rgba16)
        }
        XCTAssertEqual(choose("nv12", primaries: "bt.2020"), .rgba16)
        XCTAssertEqual(choose("nv12", primaries: "display-p3"), .rgba16)
        XCTAssertEqual(choose("nv12", peak: 1000), .rgba16)
        XCTAssertEqual(PipelineFormat.storage(for: nil), .rgba16)
    }

    func testPoolIsBoundedAndPadsOddWidthForMPV() throws {
        for format in [PipelineFormat.Storage.bgra8, .rgba16, .bgr0] {
            let pool = try XCTUnwrap(PlaybackSurfacePool(size: PixelSize(643, 357), storage: format))
            var leased: [CVPixelBuffer] = []
            for _ in 0..<8 {
                let pixel = try XCTUnwrap(pool.acquire())
                XCTAssertEqual(CVPixelBufferGetBytesPerRow(pixel) % 64, 0)
                XCTAssertNotNil(CVPixelBufferGetIOSurface(pixel))
                XCTAssertEqual(CVPixelBufferLockBaseAddress(pixel, []), kCVReturnSuccess)
                let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel))
                XCTAssertEqual(Int(bitPattern: bytes) % 64, 0)
                CVPixelBufferUnlockBaseAddress(pixel, [])
                leased.append(pixel)
            }
            XCTAssertNil(pool.acquire())
            leased.removeFirst()
            XCTAssertNotNil(pool.acquire())
            withExtendedLifetime(leased) {}
        }
        XCTAssertNil(PlaybackSurfacePool(size: PixelSize(Int.max, 1), storage: .rgba16))
    }
}
