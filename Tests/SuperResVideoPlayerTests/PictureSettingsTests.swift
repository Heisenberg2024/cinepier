import XCTest
import SuperResCore
@testable import SuperResVideoPlayer

@MainActor
final class PictureSettingsTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let key = "srv-picture-\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        addTeardownBlock { store.removePersistentDomain(forName: key) }
        return store
    }

    func testAutoRoundTripAndLegacyChoices() async throws {
        let store = try defaults()
        do {
            let model = PlayerViewModel(store: store)
            defer { model.mpv.shutdown() }
            XCTAssertEqual(model.imageMode, .auto)
            XCTAssertEqual(model.resolutionMode, .auto)
        }
        store.set("classic", forKey: "enhancementEngine")
        store.set(0.44, forKey: "enhancementStrength")
        store.set(1.3, forKey: "upscaleFactor")
        store.set(true, forKey: "imageEnhancementEnabled")
        store.set(true, forKey: "superResolutionEnabled")
        do {
            let model = PlayerViewModel(store: store)
            defer { model.mpv.shutdown() }
            XCTAssertEqual(model.imageMode, .classic)
            XCTAssertEqual(model.enhancementStrength, 0.44)
            XCTAssertEqual(model.resolutionMode, .x13)
            model.imageMode = .auto
            model.resolutionMode = .auto
            model.enhancementStrength = 0.55
        }
        do {
            let model = PlayerViewModel(store: store)
            defer { model.mpv.shutdown() }
            XCTAssertEqual(model.imageMode, .auto)
            XCTAssertEqual(model.resolutionMode, .auto)
            XCTAssertEqual(model.enhancementStrength, 0.55)
            model.imageMode = .off
            model.resolutionMode = .off
        }
        let model = PlayerViewModel(store: store)
        defer { model.mpv.shutdown() }
        XCTAssertEqual(model.imageMode, .off)
        XCTAssertEqual(model.resolutionMode, .off)
    }

    func testAutomaticExportFreezesAtSourceBasedSize() {
        var config = VideoExporter.Configuration(superResolutionEnabled: true, upscaleFactor: 1,
                                                 frameInterpolationMultiplier: 1, imageEnhancementEnabled: true,
                                                 enhancementEngine: .auto, enhancementStrength: 1, automaticScale: true)
        let small = config.resolved(for: PixelSize(1280,720))
        XCTAssertEqual(small.upscaleFactor, 2)
        XCTAssertEqual(small.enhancementEngine, .classic)
        let hd = config.resolved(for: PixelSize(1920,1080))
        XCTAssertEqual(hd.enhancementEngine, .neural)
        XCTAssertLessThan(hd.enhancementStrength, 1)
        XCTAssertEqual(hd.upscaleFactor, 2)
        let fourK = config.resolved(for: PixelSize(3840,2160))
        XCTAssertFalse(fourK.superResolutionEnabled)
        XCTAssertFalse(fourK.imageEnhancementEnabled)
        config.enhancementEngine = .max
        config.automaticScale = false
        config.upscaleFactor = 1.5
        let manual = config.resolved(for: PixelSize(3840,2160))
        XCTAssertEqual(manual.enhancementEngine, .max)
        XCTAssertEqual(manual.upscaleFactor, 1.5)
    }
}
