import AppKit
import MetalKit
import SwiftUI
import XCTest
import CinePierCore
@testable import CinePier

@MainActor
final class PlayerInterfaceTests: XCTestCase {
    func testWelcomeMarkLoadsFromPackageResources() throws {
        let mark = try XCTUnwrap(CinePierBrand.mark)
        XCTAssertTrue(mark.isValid)
        XCTAssertEqual(mark.size, NSSize(width: 512, height: 512))
        XCTAssertTrue(["Every Frame, Enhanced.", "每一帧，皆不凡。"].contains(CinePierBrand.text("tagline")))
        XCTAssertTrue(["Native AI Video Player for macOS", "专为 Apple Silicon 打造的原生 AI 视频播放器"]
            .contains(CinePierBrand.text("description")))
    }

    func testPointerActivityExtendsVisibilityAndEditingPinsControls() async throws {
        let controls = ControlsVisibility(delay: .milliseconds(250))
        controls.pin(false)
        try await Task.sleep(for: .milliseconds(140))
        controls.reveal()
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertTrue(controls.visible)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertFalse(controls.visible)
        controls.pin(true)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(controls.visible)
        controls.pin(false)
        controls.stop()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(controls.visible)
    }

    func testPresentationControlsAndQueueDoNotReplaceMetalViewOrResizeItsDrawable() async throws {
        let key = "srv-ui-\(UUID())"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: key))
        let model = PlayerViewModel(store: prefs)
        let view = ContentView(playerViewModel: model)
        let host = NSHostingView(rootView: view.playerLanguage(model.interface.strings))
        host.sizingOptions = []
        let bounds = NSRect(x: 0, y: 0, width: 720, height: 430)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
            model.closeMedia()
            model.mpv.shutdown()
            prefs.removePersistentDomain(forName: key)
        }
        window.contentView = host
        func surface(_ view: NSView) -> MTKView? {
            if let view = view as? MTKView { return view }
            for child in view.subviews {
                if let found = surface(child) { return found }
            }
            return nil
        }

        host.layoutSubtreeIfNeeded()
        let video = try XCTUnwrap(surface(host))
        let drawable = video.drawableSize
        XCTAssertGreaterThanOrEqual(video.bounds.width, 719)
        XCTAssertGreaterThanOrEqual(video.bounds.height, 429)
        for index in 0..<4 {
            model.interface.language = index.isMultiple(of: 2) ? .english : .simplifiedChinese
            model.interface.appearance = index.isMultiple(of: 2) ? .light : .dark
            window.appearance = model.interface.appearance.appKitAppearance
            host.rootView = view.playerLanguage(model.interface.strings)
            model.showingQueue.toggle()
            model.showsHUD = index >= 2
            model.selectPreset(index.isMultiple(of: 2) ? .original : .balanced)
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(surface(host) === video)
            XCTAssertEqual(video.drawableSize, drawable)
        }
    }
}
