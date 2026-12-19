import MetalKit
import SuperResCore
import XCTest
@testable import SuperResVideoPlayer

final class DisplayColorTests: XCTestCase {
    private let pq = MPVPlayer.ColorInfo(gamma: "pq", primaries: "bt.2020", maxLuminance: 10000,
                                         bitDepth: 10, pixelFormat: "p010", matrix: "bt.2020-ncl",
                                         range: "limited", signalPreserved: true)

    func testEDRRequiresKnownSourcePrecisionAndPotentialButUsesCurrentHeadroom() {
        func result(_ current: Double, _ limit: Double = 16, _ preference: HDRPreference = .auto,
                    source: MPVPlayer.ColorInfo? = nil, highPrecision: Bool = true) -> DisplayColor {
            DisplayColor.resolve(source: source ?? pq, highPrecision: highPrecision,
                                 preference: preference, potential: limit, current: current)
        }
        let starting = result(1)
        XCTAssertEqual(starting.target, .linearP3)
        XCTAssertEqual(starting.target.format, .rgba16Float)
        XCTAssertEqual(starting.headroom, 1)
        XCTAssertFalse(starting.extended)
        XCTAssertEqual(result(2.5).headroom, 2.5)
        XCTAssertEqual(result(10, 2.5).headroom, 2.5)
        XCTAssertTrue(result(2.5).extended)
        XCTAssertEqual(result(10, 1).target, .displayP3)
        XCTAssertEqual(result(10, 16, .sdr).target, .displayP3)
        XCTAssertEqual(result(10, 16, .sdr).headroom, 1)
        XCTAssertEqual(result(5, highPrecision: false).headroom, 1)
        for value in [0, 1.05, -1, .nan, .infinity] {
            XCTAssertFalse(result(value).extended)
            XCTAssertFalse(result(5, value).extended)
        }
        var fallback = pq
        fallback.signalPreserved = false
        XCTAssertEqual(result(8, source: fallback).target, .sRGB)
        fallback = .init(gamma: "pq", primaries: "bt.2020", maxLuminance: 10000, bitDepth: 8,
                         pixelFormat: "yuv420p", matrix: pq.matrix, range: "full", signalPreserved: true)
        XCTAssertFalse(result(8, source: fallback).extended)
        XCTAssertEqual(result(8, source: fallback).target, .displayP3)
        let unknown = MPVPlayer.ColorInfo(gamma: nil, primaries: "bt.2020", maxLuminance: 1000,
                                          bitDepth: 10, matrix: "bt.2020-ncl", range: "limited", signalPreserved: true)
        XCTAssertEqual(result(8, source: unknown).target, .sRGB)
        for matrix in ["dolbyvision", "bt.2020-cl", "bt.2100-pq", "unknown"] {
            fallback = pq
            fallback.matrix = matrix
            XCTAssertFalse(result(8, source: fallback).extended)
        }
        fallback = pq
        fallback.range = nil
        XCTAssertFalse(result(8, source: fallback).extended)
    }

    func testWideSDRDoesNotRequestExtendedRange() {
        for primaries in ["bt.2020", "display-p3", "bt.709"] {
            let source = MPVPlayer.ColorInfo(gamma: "bt.1886", primaries: primaries, maxLuminance: 0,
                                            bitDepth: 10, matrix: "bt.709", range: "limited", signalPreserved: true)
            let output = DisplayColor.resolve(source: source, highPrecision: true, preference: .auto,
                                              potential: 16, current: 4)
            XCTAssertEqual(output.target, primaries == "bt.709" ? .sRGB : .displayP3)
            XCTAssertEqual(output.target.format, .rgb10a2Unorm)
            XCTAssertFalse(output.extended)
        }
    }

    func testScreenIdentitySeparatesTimingEvenWithIdenticalDisplayModes() throws {
        let state = SurfaceColorState()
        state.replace(.sdr, screen: 11) {}
        let first = try XCTUnwrap(state.snapshot)
        state.replace(.sdr, screen: 22) {}
        let second = try XCTUnwrap(state.snapshot)
        XCTAssertNotEqual(second.visibilityID, first.visibilityID)
        XCTAssertFalse(state.record(first, generation: 1, time: 3))
        XCTAssertTrue(state.record(second, generation: 1, time: 2))

        // Updating the same screen's EDR allowance must not continually
        // restart motion estimation or the presentation timing window.
        for level in [2.5, 2.75, 2.4] {
            state.replace(.init(target: .linearP3, headroom: level), screen: 22) {}
            XCTAssertEqual(try XCTUnwrap(state.snapshot).visibilityID, second.visibilityID)
        }
        state.replace(.sdr, screen: nil) {}
        let transient = try XCTUnwrap(state.snapshot)
        XCTAssertNotEqual(transient.visibilityID, second.visibilityID)
        state.replace(.sdr, screen: 22) {}
        XCTAssertNotEqual(try XCTUnwrap(state.snapshot).visibilityID, transient.visibilityID)
    }

    @MainActor
    func testPowerTransitionsImmediatelyRetireSameDisplayAndRejectLateCallbacks() throws {
        _ = NSApplication.shared
        let events = NotificationCenter()
        let view = VideoSurface(frame: NSRect(x: 0, y: 0, width: 64, height: 64),
                                device: try XCTUnwrap(MTLCreateSystemDefaultDevice()))
        view.isPaused = true
        let panel = NSPanel(contentRect: view.frame, styleMask: [.nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.contentView = view
        view.observePower(using: events)
        defer { panel.close() }
        let state = view.colorState
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification,
                     NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            state.replace(.sdr, screen: 22) {}
            let old = try XCTUnwrap(state.snapshot)
            events.post(name: name, object: nil)
            XCTAssertNil(state.snapshot, "\(name)")
            XCTAssertFalse(state.record(old, generation: 4, time: 12), "\(name)")
            state.replace(.sdr, screen: 22) {}
            XCTAssertNotEqual(try XCTUnwrap(state.snapshot).visibilityID, old.visibilityID)
        }
        // While detached from the window (but still owned by SwiftUI)
        // the view must observe the second half of a power transition.
        events.post(name: NSWorkspace.willSleepNotification, object: nil)
        panel.contentView = nil
        state.replace(.sdr, screen: 22) {}
        events.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertNil(state.snapshot)
        panel.contentView = view
        state.replace(.sdr, screen: 22) {}
        events.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertNil(state.snapshot)
        view.detach()
        state.replace(.sdr, screen: 22) {}
        let detached = state.snapshot
        events.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertEqual(state.snapshot, detached)
    }

    func testRetiredLayerCannotReportAnOldPresentation() throws {
        let state = SurfaceColorState()
        let a = DisplayColor.resolve(source: pq, highPrecision: true, preference: .auto, potential: 16, current: 3)
        state.replace(a) {}
        let first = try XCTUnwrap(state.snapshot)
        XCTAssertFalse(state.record(first, generation: 1, time: 0))
        XCTAssertTrue(state.record(first, generation: 1, time: 1))
        XCTAssertFalse(state.record(first, generation: 1, time: 1.5))
        state.requestPresentation()
        XCTAssertFalse(state.record(first, generation: 1, time: 1.4))
        XCTAssertTrue(state.record(first, generation: 1, time: 1.6))
        state.replace(.sdr) { XCTAssertNil(state.snapshot) }
        state.replace(a) {}
        let next = try XCTUnwrap(state.snapshot)
        XCTAssertEqual(next.visibilityID, first.visibilityID)
        XCTAssertFalse(state.record(first, generation: 1, time: 2))
        XCTAssertTrue(state.record(next, generation: 2, time: 3))
        XCTAssertFalse(state.record(next, generation: 1, time: 2.999))
        XCTAssertTrue(state.isCurrent(next))
        state.invalidate()
        XCTAssertFalse(state.isCurrent(next))
        XCTAssertNil(state.snapshot)
        state.replace(a) {}
        XCTAssertNotEqual(try XCTUnwrap(state.snapshot).visibilityID, first.visibilityID)
    }
}
