import QuartzCore
import XCTest
import SuperResCore
@testable import SuperResVideoPlayer

final class PerformanceHUDTests: XCTestCase {
    private func samples(presented: Bool = true) -> MotionReadout {
        let target = MotionPlan(mode: .auto, nominalFPS: 60, displayHz: 180)
        var f = MotionFeedback.Window()
        f.completed = 230
        f.repeats = 2
        f.metalFX = 100
        f.warp = 8
        f.gpu.add(0.003)
        f.interpolationGPU.add(0.0017)
        if presented {
            f.presentedReal = 118
            f.presentedSynth = 96
            f.presented = 220
        }
        return MotionReadout(sampledAt: 100, mode: .auto, nominalFPS: 60, screenHz: 180,
                             plan: target, level: 0, playing: true, sampledPlan: target, sampledLevel: 0,
                             interval: 2, inputs: 120, missed: 2, mpvDrops: 1,
                             flow: .init(), frames: f, timing: .init())
    }

    func testScreenFPSExcludesRepeatsAndSeparatesActualAIFromGeneratedWork() throws {
        let window = try XCTUnwrap(HUDWindow(samples(), playing: true, now: 100.2))
        XCTAssertEqual(window.distinctFPS, 107)
        XCTAssertEqual(window.displayedInputFPS, 59)
        XCTAssertEqual(window.displayedAIFPS, 48)
        XCTAssertEqual(window.repeats, 6)
        XCTAssertEqual(window.generatedFPS, 54)
        XCTAssertEqual(window.data.plan.targetFPS, 120)
        XCTAssertEqual(window.data.engine, "MetalFX + Warp")
        XCTAssertNil(window.flowSeconds)
        XCTAssertEqual(window.data.frames.gpu.mean, 0.003)
        XCTAssertNil(window.data.frames.scalingGPU.mean)
    }

    func testNeverSubstitutesCompletionOrScreenRateForMissingPresentation() throws {
        let window = try XCTUnwrap(HUDWindow(samples(presented: false), playing: true, now: 100))
        XCTAssertNil(window.distinctFPS)
        XCTAssertNil(window.displayedAIFPS)
        XCTAssertNil(window.displayedInputFPS)
        XCTAssertNil(window.repeats)
        XCTAssertNil(HUDWindow(samples(), playing: false, now: 100))
        XCTAssertNil(HUDWindow(samples(), playing: true, now: 115))
        XCTAssertNil(HUDWindow(nil, playing: true, now: 100))
    }
}

extension NetworkPlaybackTests {
    func testHUDReportsSelectedCodecsWithoutQueryingMPVOnEveryDraw() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.showsHUD = true
        model.load(try MediaSource(network: base + "/clip.mp4"))
        try await waitFor("selected codecs") { model.isPlaying && model.videoCodec != nil && model.audioCodec != nil }
        XCTAssertEqual(model.videoCodec, "h264")
        XCTAssertEqual(model.audioCodec, "aac")
        let hud = HUDSnapshot(model)
        XCTAssertTrue(hud.rows.contains { $0.value.lowercased().contains("h264") && $0.value.lowercased().contains("aac") })
        XCTAssertTrue(hud.rows.contains { $0.value.contains("N/A") })
        XCTAssertTrue(hud.rows.contains { $0.label == "Thermal" && !$0.value.isEmpty })
        model.closeMedia()
        XCTAssertNil(model.audioCodec)
        XCTAssertNil(model.videoCodec)
    }
}
