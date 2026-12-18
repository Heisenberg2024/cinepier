import XCTest
import CoreVideo
import Metal
import SuperResCore
@testable import SuperResVideoPlayer

final class VideoStorageTests: XCTestCase {
    func testDrawRateForSDRAndHDRMatchesEffectiveCadence() {
        for screen in [60, 120, 180] {
            for mode in [MotionMode.auto, .x2, .x3, .fps120, .off] {
                XCTAssertEqual(DisplayTiming.drawRate(screenHz: screen, sourceFPS: 60, mode: mode, bypass: true), 60)
                XCTAssertEqual(DisplayTiming.drawRate(screenHz: screen, sourceFPS: 60, mode: mode, bypass: false),
                               mode == .off ? 60 : min(screen, 120))
                XCTAssertEqual(DisplayTiming.drawRate(screenHz: screen, sourceFPS: 90, mode: mode, bypass: true),
                               min(screen, 120))
            }
        }
        XCTAssertEqual(DisplayTiming.drawRate(screenHz: 48, sourceFPS: 60, mode: .auto, bypass: true), 48)
    }

    func testPoolDistinguishesBackpressureFromPermanentErrors() throws {
        XCTAssertNil(try PlaybackSurfacePool.check(kCVReturnWouldExceedAllocationThreshold, nil))
        for status in [kCVReturnAllocationFailed, kCVReturnInvalidArgument, kCVReturnSuccess] {
            XCTAssertThrowsError(try PlaybackSurfacePool.check(status, nil))
        }
        XCTAssertEqual(PlaybackSurfacePool.retryDelay(after: 0), 50)
        XCTAssertEqual(PlaybackSurfacePool.retryDelay(after: 6), 400)
        XCTAssertNil(PlaybackSurfacePool.retryDelay(after: 12))
    }

    func testDrawableBudgetKeepsRoomForFullRateRendering() {
        let uhd = PixelSize(3840, 2160)
        for hz in [0, 60, 75, 90, 120, 144, 179] {
            XCTAssertEqual(DisplayTiming.drawableCount(screenHz: hz, source: uhd), 3)
        }
        for hz in [180, 240] {
            XCTAssertEqual(DisplayTiming.drawableCount(screenHz: hz, source: uhd), 2)
            XCTAssertEqual(DisplayTiming.drawableCount(screenHz: hz, source: PixelSize(2160, 3840)), 2)
            for size in [nil, PixelSize(1920, 1080), PixelSize(2560, 1440), PixelSize(3839, 2160),
                         PixelSize(Int.max, Int.max)] {
                XCTAssertEqual(DisplayTiming.drawableCount(screenHz: hz, source: size), 3)
            }
        }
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
            XCTAssertNil(try pool.acquire())
            leased.removeFirst()
            XCTAssertNotNil(try pool.acquire())
            withExtendedLifetime(leased) {}
        }
        XCTAssertNil(PlaybackSurfacePool(size: PixelSize(Int.max, 1), storage: .rgba16))
    }
}

extension NetworkPlaybackTests {
    func testPausedSeekWhilePoolIsLeasedRetriesWithoutInflatingDropCount() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/sixty.mp4"), remember: false)
        var leases: [MPVPlayer.Frame] = []
        try await waitFor("eight retained frames") {
            guard let frame = model.mpv.latestFrame else { return false }
            if leases.last?.serial != frame.serial { leases.append(frame) }
            return leases.count == 8
        }
        let initial = try XCTUnwrap(leases.last)
        model.togglePlayPause()
        try await waitFor("paused") { model.playbackState == .paused }
        model.seek(toSeconds: 2)
        try await waitFor("seek completes despite pool pressure") {
            model.playbackState == .paused && model.mpv.latestFrame == nil
        }
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertNil(model.mpv.latestFrame)
        leases.removeAll()
        try await waitFor("deferred paused redraw") { model.mpv.latestFrame != nil }
        let recovered = try XCTUnwrap(model.mpv.latestFrame)
        XCTAssertNotEqual(recovered.generation, initial.generation)
        XCTAssertLessThanOrEqual(recovered.surfaceDrops - initial.surfaceDrops, 4)
        XCTAssertEqual(model.playbackState, .paused)
        XCTAssertEqual(model.mpv.playbackTime, 2, accuracy: 0.1)
        XCTAssertNil(model.playbackErrorMessage)
    }
}
