import AppKit
import IOKit.graphics
import XCTest
import CinePierCore
@testable import CinePier

@MainActor
final class PictureSettingsTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let key = "srv-picture-\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        addTeardownBlock { store.removePersistentDomain(forName: key) }
        return store
    }

    func testNativePixelsIgnoreScaledDesktopModes() throws {
        var checked = 0
        for screen in NSScreen.screens {
            guard let id = (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  let active = CGDisplayCopyDisplayMode(id) else { continue }
            let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
            let modes = try XCTUnwrap(CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode])
            let native = modes.filter { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 }
            let result = VideoSurface.nativePixels(for: id, active: active)
            print("DISPLAY active=\(active.pixelWidth)x\(active.pixelHeight) native=\(result.width)x\(result.height)")
            if native.isEmpty {
                XCTAssertEqual(result, PixelSize(active.pixelWidth, active.pixelHeight))
                continue
            }
            let sizes = native.map { [$0.pixelWidth, $0.pixelHeight].sorted() }
            XCTAssertTrue(sizes.contains([result.width, result.height].sorted()))
            // Check a different virtual resolution without changing the desktop.
            if let scaled = modes.first(where: { !sizes.contains([$0.pixelWidth, $0.pixelHeight].sorted()) }) {
                let panel = VideoSurface.nativePixels(for: id, active: scaled)
                XCTAssertTrue(sizes.contains([panel.width, panel.height].sorted()))
                checked += 1
            }
        }
        if checked == 0 { throw XCTSkip("No display advertises both native and scaled modes") }
    }

    func testHDRPolicyPersistsButPresentedSurfaceIsTransient() async throws {
        let store = try defaults()
        let a = SurfaceColorState()
        let b = SurfaceColorState()
        do {
            let model = PlayerViewModel(store: store)
            defer { model.mpv.shutdown() }
            XCTAssertEqual(model.hdrPreference, .auto)
            model.hdrPreference = .sdr
            model.attachDisplay(a)
            model.attachDisplay(b)
            model.updateOutput(.sdr, on: a)
            XCTAssertNil(model.actualOutput)
            model.updateOutput(.sdr, on: b)
            XCTAssertEqual(model.actualOutput, .sdr)
            model.updateOutput(nil, on: a)
            XCTAssertEqual(model.actualOutput, .sdr)
        }
        let model = PlayerViewModel(store: store)
        defer { model.mpv.shutdown() }
        XCTAssertEqual(model.hdrPreference, .sdr)
        XCTAssertNil(model.actualOutput)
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

    func testResolutionTargetsShareTheMenuAndCustomPresetAcrossLaunches() throws {
        let store = try defaults()
        let hd = PixelSize(1920, 1080)
        do {
            let model = PlayerViewModel(store: store)
            defer { model.mpv.shutdown() }
            for (label, output) in [("4K", PixelSize(3840, 2160)), ("5K", PixelSize(5120, 2880))] {
                let options = PictureOptions.scale(model)
                let choice = try XCTUnwrap(options.choices.first { $0.title == label })
                options.select(choice.value)
                let plan = PicturePlan.resolve(model.pictureRequest, source: hd, canvas: hd, fps: 60, load: 3)
                XCTAssertEqual(plan.output(for: hd), output)
                XCTAssertEqual(model.preset, .custom)
                XCTAssertEqual(PictureOptions.scale(model).selection, choice.value)
            }
            model.selectPreset(.auto)
        }
        let restored = PlayerViewModel(store: store)
        defer { restored.mpv.shutdown() }
        restored.selectPreset(.custom)
        let plan = PicturePlan.resolve(restored.pictureRequest, source: hd, canvas: hd)
        XCTAssertEqual(plan.output(for: hd), PixelSize(5120, 2880))
    }

    func testMotionMigrationTargetPersistenceAndDisabledChoices() async throws {
        let store = try defaults()
        store.set(3, forKey: "frameInterpolationMultiplier")
        do {
            let model = PlayerViewModel(store: store)
            defer { model.mpv.shutdown() }
            XCTAssertEqual(model.motionMode, .x3)
            model.motionMode = .fps90
            XCTAssertTrue(model.hasEffects)
        }
        let restored = PlayerViewModel(store: store)
        defer { restored.mpv.shutdown() }
        XCTAssertEqual(restored.motionMode, .fps90)
        restored.disableAllEffects()
        XCTAssertEqual(restored.motionMode, .off)
        XCTAssertFalse(restored.hasEffects)
        let options = PictureOptions.motion(restored, sourceFPS: 24, displayHz: 60)
        XCTAssertEqual(options.choices.filter { $0.enabled }.map(\.value), [.off, .auto, .x2, .fps48, .fps60])
        options.select(.fps120)
        XCTAssertEqual(restored.motionMode, .off)
        options.select(.fps60)
        XCTAssertEqual(restored.motionMode, .fps60)
        let capped = PictureOptions.motion(restored, sourceFPS: 60, displayHz: 60)
        XCTAssertFalse(capped.choices.contains { $0.enabled && $0.value != .off })
        XCTAssertTrue(capped.choices.filter { !$0.enabled }.allSatisfy { $0.help != nil })
    }

    func testSegmentsRejectUnavailableMaxAndFollowExternalChanges() async throws {
        let model = PlayerViewModel(store: try defaults())
        defer { model.mpv.shutdown() }
        let image = PictureOptions.image(model)
        let control = NSSegmentedControl(labels: image.choices.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
        PictureSegments(options: image).apply(to: control)
        XCTAssertEqual(control.selectedSegment, 1)
        XCTAssertFalse(control.isEnabled(forSegment: 4))
        XCTAssertTrue(try XCTUnwrap(control.toolTip(forSegment: 4)).contains("Max"))
        control.selectedSegment = 4
        PictureSegments.Coordinator(image).change(control)
        XCTAssertEqual(control.selectedSegment, 1)
        XCTAssertEqual(model.imageMode, .auto)
        model.superResolutionUnsupported = true
        PictureSegments(options: .image(model)).apply(to: control)
        XCTAssertFalse(control.isEnabled(forSegment: 3))
        XCTAssertFalse(PictureOptions.scale(model).enabled)
        XCTAssertFalse(PictureOptions.compare(model).enabled)
        model.disableAllEffects()
        PictureSegments(options: .image(model)).apply(to: control)
        XCTAssertEqual(control.selectedSegment, 0)
        XCTAssertEqual(PictureOptions.scale(model).selection, .off)
    }

    func testAutomaticExportFreezesAtSourceBasedSize() {
        var config = VideoExporter.Configuration(scaleMode: .auto,
                                                 frameInterpolationMultiplier: 1, imageEnhancementEnabled: true,
                                                 enhancementEngine: .auto, enhancementStrength: 1)
        let small = config.resolved(for: PixelSize(1280,720))
        XCTAssertEqual(small.upscaleFactor, 2)
        XCTAssertEqual(small.enhancementEngine, .classic)
        let hd = config.resolved(for: PixelSize(1920,1080))
        XCTAssertEqual(hd.enhancementEngine, .neural)
        XCTAssertLessThan(hd.enhancementStrength, 1)
        XCTAssertEqual(hd.upscaleFactor, 2)
        // Window overscan tolerance must never leak into a fixed writer.
        for size in [PixelSize(2000,1126), PixelSize(1126,2000)] {
            let oddFormat = config.resolved(for: size)
            XCTAssertEqual(oddFormat.upscaleFactor, 1.5)
            let output = size.upscaled(by: oddFormat.upscaleFactor)
            XCTAssertLessThanOrEqual(max(output?.width ?? 0, output?.height ?? 0), 3840)
            XCTAssertNotNil(output)
        }
        let fourK = config.resolved(for: PixelSize(3840,2160))
        XCTAssertEqual(fourK.upscaleFactor, 1)
        XCTAssertFalse(fourK.imageEnhancementEnabled)
        config.enhancementEngine = .max
        config.scaleMode = .x15
        let manual = config.resolved(for: PixelSize(3840,2160))
        XCTAssertEqual(manual.enhancementEngine, .max)
        XCTAssertEqual(manual.upscaleFactor, 1.5)
        config.scaleMode = .fiveK
        XCTAssertEqual(config.resolved(for: PixelSize(1080, 1920)).upscaleFactor, 8.0 / 3)
        XCTAssertEqual(config.resolved(for: PixelSize(3840, 2160)).upscaleFactor, 4.0 / 3)
        XCTAssertEqual(config.resolved(for: PixelSize(7680, 4320)).upscaleFactor, 1)
    }
}
