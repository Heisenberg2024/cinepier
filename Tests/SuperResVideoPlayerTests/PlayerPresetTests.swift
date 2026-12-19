import XCTest
import SuperResCore
@testable import SuperResVideoPlayer

@MainActor
final class PlayerPresetTests: XCTestCase {
    private func makeStore() throws -> UserDefaults {
        let key = "srv-presets-\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        addTeardownBlock { store.removePersistentDomain(forName: key) }
        return store
    }

    func testFactorySettingsAreRestorableWithoutChangingPlaybackOrColorPreferences() async throws {
        let store = try makeStore()
        let model = PlayerViewModel(store: store)
        defer { model.mpv.shutdown() }
        XCTAssertEqual(model.preset, .auto)
        XCTAssertEqual(model.motionMode, .auto)
        model.hdrPreference = .sdr
        model.volume = 17
        model.selectPreset(.balanced)
        XCTAssertEqual(model.imageMode, .neural)
        XCTAssertEqual(model.enhancementStrength, 0.75)
        XCTAssertEqual(model.resolutionMode, .auto)
        XCTAssertEqual(model.motionMode, .auto)
        model.selectPreset(.quality)
        XCTAssertEqual(model.imageMode, .neural)
        XCTAssertEqual(model.enhancementStrength, 0.90)
        XCTAssertEqual(model.motionMode, .off)
        model.selectPreset(.smoothMotion)
        XCTAssertEqual(model.motionMode, .auto)
        XCTAssertEqual(model.resolutionMode, .off)
        model.selectPreset(.lowPower)
        XCTAssertEqual(model.imageMode, .classic)
        XCTAssertEqual(model.motionMode, .off)
        XCTAssertEqual(model.resolutionMode, .off)
        model.resetPresets()
        XCTAssertEqual(model.preset, .auto)
        XCTAssertEqual(model.imageMode, .auto)
        XCTAssertEqual(model.enhancementStrength, 0.65)
        XCTAssertEqual(model.motionMode, .auto)
        XCTAssertEqual(model.resolutionMode, .auto)
        XCTAssertEqual(model.hdrPreference, .sdr)
        XCTAssertEqual(model.volume, 17)
        XCTAssertEqual(model.playbackState, .idle)
    }

    func testManualChoicesBecomeCustomAndSurviveOtherPresetsAndRelaunch() async throws {
        let store = try makeStore()
        do {
            let model = PlayerViewModel(store: store)
            defer { model.mpv.shutdown() }
            XCTAssertFalse(model.hasCustomPreset)
            model.selectPreset(.custom)
            XCTAssertEqual(model.preset, .auto)
            model.enhancementStrength = 0.49
            XCTAssertEqual(model.preset, .custom)
            model.imageMode = .classic
            model.resolutionMode = .x13
            model.motionMode = .fps90
            model.selectPreset(.quality)
            XCTAssertEqual(model.preset, .quality)
            model.compareMode = .leftRight
            model.previewOriginal = true
            model.toggleEffects()
            XCTAssertEqual(model.preset, .original)
            XCTAssertFalse(model.hasEffects)
            XCTAssertEqual(model.compareMode, .enhanced)
            XCTAssertFalse(model.previewOriginal)
            model.toggleEffects()
            XCTAssertEqual(model.preset, .quality)
        }
        let restored = PlayerViewModel(store: store)
        defer { restored.mpv.shutdown() }
        XCTAssertEqual(restored.preset, .quality)
        XCTAssertTrue(restored.hasCustomPreset)
        restored.selectPreset(.custom)
        XCTAssertEqual(restored.enhancementStrength, 0.49)
        XCTAssertEqual(restored.motionMode, .fps90)
        XCTAssertEqual(restored.imageMode, .classic)
        XCTAssertEqual(restored.resolutionMode, .x13)
        restored.toggleEffects()
        restored.toggleEffects()
        XCTAssertEqual(restored.preset, .custom)
        XCTAssertEqual(restored.motionMode, .fps90)
        restored.resetPresets()
        XCTAssertFalse(restored.hasCustomPreset)
    }

    func testEveryManualControlMarksCustomButTransientComparisonAndHDRDoNot() async throws {
        let model = PlayerViewModel(store: try makeStore())
        defer { model.mpv.shutdown() }
        let changes: [(PlayerViewModel) -> Void] = [
            { $0.imageMode = .off }, { $0.resolutionMode = .x15 }, { $0.motionMode = .x3 },
            { $0.enhancementStrength = 0.37 }, { $0.superResolutionEnabled = false },
            { $0.upscaleFactor = 2 }, { $0.frameInterpolationMultiplier = 1 }
        ]
        for change in changes {
            model.selectPreset(.balanced)
            model.previewOriginal.toggle()
            model.compareMode = .topBottom
            model.hdrPreference = .sdr
            model.enhancementStrength = 0.75
            XCTAssertEqual(model.preset, .balanced)
            change(model)
            XCTAssertEqual(model.preset, .custom)
        }
    }

    func testPrePresetUsersKeepTheirManualTiersAndMotionPreference() async throws {
        let store = try makeStore()
        store.set(1.5, forKey: "upscaleFactor")
        store.set("classic", forKey: "enhancementEngine")
        store.set(0.27, forKey: "enhancementStrength")
        let model = PlayerViewModel(store: store)
        defer { model.mpv.shutdown() }
        XCTAssertEqual(model.preset, .custom)
        XCTAssertEqual(model.motionMode, .off)
        model.selectPreset(.balanced)
        model.selectPreset(.custom)
        XCTAssertEqual(model.resolutionMode, .x15)
        XCTAssertEqual(model.motionMode, .off)
        XCTAssertEqual(model.imageMode, .classic)
        XCTAssertEqual(model.enhancementStrength, 0.27)
    }
}

extension NetworkPlaybackTests {
    func testChangingPresetsAndOpeningHUDDoesNotReloadOrSeekAPausedMovie() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/clip.mp4"), remember: false, startPaused: true)
        try await waitFor("paused frame") { model.playbackState == .paused && model.mpv.latestFrame != nil }
        let frame = try XCTUnwrap(model.mpv.latestFrame)
        let position = model.currentTime
        let source = model.mediaSource
        for preset in QualityPreset.allCases {
            model.selectPreset(preset)
            model.showsHUD.toggle()
            await Task.yield()
        }
        XCTAssertEqual(model.mpv.latestFrame?.generation, frame.generation)
        XCTAssertEqual(model.mediaSource, source)
        XCTAssertEqual(model.currentTime, position, accuracy: 0.02)
        XCTAssertEqual(model.playbackState, .paused)
    }
}
