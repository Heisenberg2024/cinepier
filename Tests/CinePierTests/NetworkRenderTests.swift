import Darwin
import os
import SwiftUI
import Combine
import MetalKit
import MetalFX
import XCTest
import CinePierCore
@testable import CinePier

/// Fixed-size counters. No frame texture or command buffer escapes its completion.
final class GPUFrames: @unchecked Sendable {
    struct Sample {
        var serial: UInt64 = 0
        var inputs = 0, metalFX = 0, warp = 0, completed = 0, errors = 0
        var timed = 0, seconds = 0.0
        var processed = 0, processedSeconds = 0.0
        var reused = 0
        var realPresentations = 0, syntheticPresentations = 0, repeatedPresentations = 0, missingPresentations = 0
        var width = 0, height = 0
    }
    private let lock = NSLock()
    private var total = Sample()

    func presented(_ kind: MotionFeedback.Presentation) {
        lock.lock()
        defer { lock.unlock() }
        switch kind {
        case .real: total.realPresentations += 1
        case .generated: total.syntheticPresentations += 1
        case .repeated: total.repeatedPresentations += 1
        case .missing: total.missingPresentations += 1
        }
    }

    func record(_ frame: Renderer.CompletedFrame) {
        lock.lock()
        defer { lock.unlock() }
        guard frame.succeeded else { total.errors += 1; return }
        total.completed += 1
        if frame.reusedProcessing {
            total.reused += 1
            if frame.generated != nil { total.errors += 1 }
        }
        if frame.inputSerial > total.serial {
            total.serial = frame.inputSerial
            total.inputs += 1
        }
        if frame.generated == .metalFX { total.metalFX += 1 }
        if frame.generated == .warp { total.warp += 1 }
        if let seconds = frame.gpuSeconds {
            total.seconds += seconds
            total.timed += 1
            if !frame.reusedProcessing {
                total.processed += 1
                total.processedSeconds += seconds
            }
        }
        total.width = frame.width
        total.height = frame.height
    }

    var snapshot: Sample {
        lock.lock()
        defer { lock.unlock() }
        return total
    }
}

private extension MotionReadout {
    // The final complete window is deliberately separate from whole-run averages.
    var diagnostics: String {
        func value(_ seconds: Double?) -> String { seconds.map { String(format: "%.3f", $0 * 1000) } ?? "N/A" }
        func rate(_ count: Int) -> String { perSecond(count).map { String(format: "%.2f", $0) } ?? "N/A" }
        let mean = flow.computed > 0 ? flow.computeSeconds / Double(flow.computed) : nil
        let queue = flow.attempts > 0 ? flow.waitSeconds / Double(flow.attempts) : nil
        return "target=\(String(format: "%.2f", plan.targetFPS)) budget=\(level) " +
            "missed=\(missed) deferred=\(timing.deferredDraws) skippedSlots=\(timing.skippedPhases) " +
            "flowMs=\(value(mean)) queueMs=\(value(queue)) requests=\(flow.requests) " +
            "late=\(flow.late) expired=\(flow.expired) replaced=\(flow.replaced) failed=\(flow.failed) cuts=\(flow.cuts) " +
            "leadMs=\(value(timing.displayLead)) intermediateBytes=\(timing.intermediateBytes.map(String.init) ?? "N/A") " +
            "boundBytes=\(timing.surfaceBytes) uploadBytes=\(timing.uploadBytes) poolDrops=\(timing.surfaceDrops.map(String.init) ?? "N/A") " +
            "sourceMs=\(value(timing.notificationToFrame.mean)) swMs=\(value(timing.softwareRender.mean)) " +
            "fiGpuMs=\(value(frames.interpolationGPU.mean)) srGpuMs=\(value(frames.scalingGPU.mean)) " +
            "fiEncodeMs=\(value(timing.interpolationEncode.mean)) srEncodeMs=\(value(timing.scaleEncode.mean)) " +
            "submitMs=\(value(timing.submissionAge.mean)) displayMs=\(value(frames.submitToPresent.mean)) " +
            "repeats=\(frames.repeats) shownReal=\(frames.presented > 0 ? rate(frames.presentedReal) : "N/A") " +
            "shownSynth=\(frames.presented > 0 ? rate(frames.presentedSynth) : "N/A") " +
            "nativePasses=\(frames.nativePasses) nativeOverruns=\(frames.nativeOverruns) " +
            "clockErrorMs=\(value(frames.clockError.mean)) latePresents=\(frames.latePresentations) " +
            "sampleTarget=\(String(format: "%.2f", sampledPlan.targetFPS)) sampleBudget=\(sampledLevel) " +
            "sampleSec=\(String(format: "%.3f", interval))"
    }
}

extension NetworkPlaybackTests {
    func testFiveKAndFourKReachTheGPUWithoutReloadingAPausedMovie() async throws {
        let base = try server()
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Needs MetalFX") }
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
        let view = makeView(device, width: 1600, height: 900)
        view.delegate = renderer
        model.imageMode = .off
        model.load(try MediaSource(network: base + "/high.mp4"), remember: false, startPaused: true)
        try await waitFor("paused 720p") { model.playbackState == .paused && model.mpv.latestFrame != nil }
        let generation = try XCTUnwrap(model.mpv.latestFrame).generation
        let panel = PixelSize(5120, 2880)
        func verify(_ mode: ScaleMode, fullScreen: Bool, expected: PixelSize) async throws {
            renderer.setDisplay(DisplayGeometry(screen: panel, fullScreen: fullScreen))
            model.resolutionMode = mode
            renderer.sync(with: model)
            let before = frames.snapshot.completed
            try await waitFor("GPU output \(expected)") {
                view.draw()
                let done = frames.snapshot
                return done.completed > before && PixelSize(done.width, done.height) == expected
                    && model.currentPicture?.output == expected
            }
            XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
            XCTAssertEqual(model.playbackState, .paused)
            XCTAssertEqual(frames.snapshot.errors, 0)
        }
        try await verify(.auto, fullScreen: true, expected: panel)
        try await verify(.auto, fullScreen: false, expected: PixelSize(1600, 900))
        try await verify(.fourK, fullScreen: false, expected: PixelSize(3840, 2160))
        try await verify(.fiveK, fullScreen: false, expected: panel)
        try await verify(.off, fullScreen: true, expected: PixelSize(1280, 720))
    }

    func testAutomaticScaleFollowsScreensWithoutReloadingOrRebuildingForEveryResize() async throws {
        let base = try server()
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Needs MetalFX") }
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let renderer = Renderer(device: device, playerViewModel: model)
        let view = makeView(device, width: 1600, height: 900)
        view.delegate = renderer
        model.imageMode = .auto
        model.resolutionMode = .auto
        model.load(try MediaSource(network: base + "/clip.mp4"), remember: false, startPaused: true)
        try await waitFor("initial paused frame") { model.mpv.latestFrame != nil && model.playbackState == .paused }
        let startup = try XCTUnwrap(model.mpv.latestFrame)
        let id = model.mediaSource?.id
        // Establish an idle baseline after mpv's first loaded and subtitle
        // redraws, without any display or renderer setting changes.
        var lastChange = CACurrentMediaTime(), serial = startup.serial
        try await waitFor("stable initial mpv image") {
            guard let frame = model.mpv.latestFrame else { return false }
            if frame.serial != serial {
                serial = frame.serial
                lastChange = CACurrentMediaTime()
                print("AUTO initial serial=\(frame.serial) redraw=\(frame.redraw) media=\(model.mpv.playbackTime)")
            }
            return CACurrentMediaTime() - lastChange >= 0.3
        }
        XCTAssertEqual(model.mpv.latestFrame?.generation, startup.generation)
        let time = model.mpv.playbackTime
        func draw() {
            renderer.sync(with: model)
            view.draw()
        }
        func waitForSize(_ width: Int) async throws {
            try await waitFor("processed size \(width)") {
                draw()
                return model.currentPicture?.output.width == width
            }
        }
        try await waitForSize(1600)
        let first = try XCTUnwrap(model.currentPicture)
        XCTAssertEqual(first.plan.engine, .classic)
        XCTAssertEqual(first.scalerCreations, 1)
        for i in 0..<12 {
            renderer.setDisplay(DisplayGeometry(screen: PixelSize(i % 2 == 0 ? 640 : 960, 540)))
            draw()
        }
        renderer.setDisplay(DisplayGeometry(screen: PixelSize(960,540)))
        try await waitForSize(960)
        XCTAssertEqual(model.currentPicture?.scalerCreations, 2)
        renderer.setDisplay(DisplayGeometry(screen: PixelSize(640,360)))
        try await waitForSize(640)
        model.resolutionMode = .x13
        try await waitForSize(832)
        XCTAssertEqual(model.currentPicture?.scalerCreations, 3)
        model.imageMode = .neural
        try await waitFor("manual Neural") {
            draw()
            return model.currentPicture?.plan.engine == .neural
        }
        XCTAssertEqual(model.currentPicture?.scalerCreations, 3)
        XCTAssertEqual(model.mpv.latestFrame?.serial, serial)
        XCTAssertEqual(model.mpv.latestFrame?.generation, startup.generation)
        XCTAssertEqual(model.mpv.playbackTime, time, accuracy: 0.001)
        XCTAssertEqual(model.mediaSource?.id, id)
        XCTAssertEqual(model.playbackState, .paused)
        model.closeMedia()
        draw()
        XCTAssertNil(model.currentPicture)
    }

    func testComparisonDoesNotSeekOrReprocessPausedPlaybackAndSharesMotionTiming() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Needs MetalFX") }
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
        let view = makeView(device, width: 1440, height: 900)
        view.delegate = renderer
        func draw() {
            renderer.sync(with: model)
            view.draw()
        }
        model.imageMode = .neural
        model.resolutionMode = .x2
        model.frameInterpolationMultiplier = 2
        model.load(try MediaSource(network: base + "/clip.mp4"), remember: false)
        try await waitFor("playing with SR") {
            draw()
            return model.isPlaying && frames.snapshot.width == 1280
        }
        let generation = try XCTUnwrap(model.mpv.latestFrame?.generation)
        let id = model.mediaSource?.id
        let start = model.mpv.playbackTime
        let initial = frames.snapshot
        var peakSync: Double?
        for step in 0..<120 {
            model.compareMode = step < 60 ? .leftRight : .topBottom
            model.previewOriginal = step % 30 < 5
            model.dividerPosition = Double(step % 30 + 1) / 31
            draw()
            if step > 30, let sync = model.metrics.avSync { peakSync = max(peakSync ?? 0, abs(sync)) }
            XCTAssertTrue(model.isPlaying)
            try await Task.sleep(for: .milliseconds(12))
        }
        let moving = frames.snapshot
        XCTAssertGreaterThan(moving.metalFX + moving.warp - initial.metalFX - initial.warp, 0)
        XCTAssertGreaterThan(model.mpv.playbackTime - start, 1)
        XCTAssertLessThan(try XCTUnwrap(peakSync), 0.1)
        XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
        XCTAssertEqual(model.mediaSource?.id, id)
        XCTAssertGreaterThan(model.mpv.interpolationDelay, 0)
        model.togglePlayPause()
        try await waitFor("paused") { draw(); return model.playbackState == .paused }
        try await Task.sleep(for: .milliseconds(300))
        draw()
        try await Task.sleep(for: .milliseconds(80))
        let paused = frames.snapshot
        let serial = model.mpv.latestFrame?.serial
        let creations = model.currentPicture?.scalerCreations
        let time = model.mpv.playbackTime
        for step in 0..<40 {
            model.compareMode = ComparisonMode.allCases[step % 4]
            model.previewOriginal = step % 5 == 0
            model.dividerPosition = Double(step + 1) / 41
            draw()
            try await Task.sleep(for: .milliseconds(8))
        }
        try await waitFor("all divider samples completed") { frames.snapshot.completed >= paused.completed + 40 }
        XCTAssertEqual(frames.snapshot.reused - paused.reused, 40)
        XCTAssertEqual(model.currentPicture?.scalerCreations, creations)
        XCTAssertEqual(model.mpv.latestFrame?.serial, serial)
        XCTAssertEqual(model.mpv.playbackTime, time, accuracy: 0.001)
        model.disableAllEffects()
        try await waitFor("AI off") {
            draw()
            return model.currentPicture?.plan.engine == .off && frames.snapshot.width == 640
        }
        XCTAssertEqual(model.playbackState, .paused)
        XCTAssertEqual(model.mpv.interpolationDelay, 0, accuracy: 0.002)
        XCTAssertEqual(model.mediaSource?.id, id)
        XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
        XCTAssertEqual(frames.snapshot.errors, 0)
        print("COMPARE played synth=\(moving.metalFX + moving.warp - initial.metalFX - initial.warp) avMs=\((peakSync ?? 0) * 1000) pausedReuse=\(frames.snapshot.reused - paused.reused)")
    }

    func testClassicWarpAndCacheResetOnNetworkSwitch() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let frames = GPUFrames()
        model.imageEnhancementEnabled = true
        model.enhancementEngine = .classic
        model.superResolutionEnabled = false
        model.frameInterpolationMultiplier = 3
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
        let view = makeView(device, width: 640, height: 360)
        view.delegate = renderer
        model.load(try MediaSource(network: base + "/clip.mp4"))
        try await waitFor("initial frame") { model.mpv.latestFrame != nil }
        try await waitFor("warp completion", timeout: 8) {
            renderer.sync(with: model)
            view.draw()
            return frames.snapshot.warp > 2 && model.pipelineStatus?.contains("Classic") == true
        }
        XCTAssertEqual(frames.snapshot.metalFX, 0)
        model.load(try MediaSource(network: base + "/clip.webm"))
        model.frameInterpolationMultiplier = 1
        try await waitFor("replacement frame on GPU") {
            renderer.sync(with: model)
            view.draw()
            return frames.snapshot.width == 320
        }
        XCTAssertEqual(frames.snapshot.errors, 0)
        XCTAssertEqual(model.mpv.interpolationDelay, 0, accuracy: 0.002)
    }

    func testReplacingMediaWithoutAnotherDrawReleasesThePreviousWorkingSet() async throws {
        let base = try server()
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Needs MetalFX") }
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
        let view = makeView(device, width: 1280, height: 720)
        view.delegate = renderer
        model.imageMode = .neural
        model.resolutionMode = .x15
        model.motionMode = .x2
        model.load(try MediaSource(network: base + "/high.mp4"), remember: false)
        try await waitFor("a resident 720p working set", timeout: 8) {
            renderer.sync(with: model)
            view.draw()
            let sample = frames.snapshot
            return sample.height == 1080 && sample.metalFX + sample.warp > 4
        }
        model.togglePlayPause()
        try await waitFor("paused frame before hiding") { model.playbackState == .paused }
        try await Task.sleep(for: .milliseconds(200))
        renderer.sync(with: model)
        let count = frames.snapshot.completed
        view.draw()
        try await waitFor("last drawable before hiding") { frames.snapshot.completed > count }
        let released = { [weak displayed = model.mpv.latestFrame?.pixelBuffer] in displayed == nil }
        XCTAssertFalse(released())
        let used = device.currentAllocatedSize
        model.load(try MediaSource(network: base + "/sixty.mp4"), remember: false)
        renderer.sync(with: model)
        try await waitFor("replacement while the view is hidden") { model.isPlaying && model.mpv.latestFrame != nil }
        renderer.sync(with: model)
        // No delegate draw after replacement. The same renderer stays alive.
        try await waitFor("retire the old frame and scaler without a new draw", timeout: 2) {
            released() && Int(used) - Int(device.currentAllocatedSize) > 40 * 1_048_576
        }
        XCTAssertEqual(frames.snapshot.errors, 0)
        withExtendedLifetime((renderer, view)) {}
    }

    func testReleaseWorkingSetOnCloseAndReopen() async throws {
        let base = try server()
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Needs MetalFX") }
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
        let view = makeView(device, width: 1280, height: 720)
        view.delegate = renderer
        model.imageEnhancementEnabled = true
        model.enhancementEngine = .neural
        model.enhancementStrength = 0.6
        model.superResolutionEnabled = true
        model.upscaleFactor = 1.5
        model.frameInterpolationMultiplier = 2
        let source = try MediaSource(network: base + "/high.mp4")
        for _ in 0..<2 {
            let initial = frames.snapshot
            model.load(source, remember: false)
            try await waitFor("720p to 1080p with interpolation", timeout: 8) {
                renderer.sync(with: model)
                view.draw()
                view.draw() // redrawing the same phase should reuse the processed picture
                let now = frames.snapshot
                return now.height == 1080 && now.metalFX + now.warp > initial.metalFX + initial.warp + 4
            }
            XCTAssertGreaterThan(frames.snapshot.reused, initial.reused)
            let active = device.currentAllocatedSize
            model.closeMedia()
            renderer.sync(with: model)
            view.draw()
            // The 2x RGBA16 neural target and 1.5x SR target alone
            // consume over 40 MiB. Keep the same renderer and drawable.
            try await Task.sleep(for: .milliseconds(500))
            let released = active - device.currentAllocatedSize
            print("RELEASE after closing 720p \(released / 1_048_576) MiB")
            XCTAssertGreaterThan(released, 40 * 1_048_576)
            XCTAssertNil(model.mpv.latestFrame)
            XCTAssertEqual(frames.snapshot.errors, 0)
        }
    }

    // Generic polling sleeps for 20 ms. Use the player's requested tick
    // cadence to exercise consecutive phases during native warm-up.
    @nonobjc func waitForMotion(_ description: String, timeout: Double = 5,
                                draw: () -> Void, until ready: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + timeout
        var next = CACurrentMediaTime()
        while !ready() {
            guard CACurrentMediaTime() < deadline else {
                XCTFail("Timed out waiting for \(description)")
                throw CancellationError()
            }
            draw()
            next = max(next + 1 / 120.0, CACurrentMediaTime() + 0.0005)
            try await Task.sleep(for: .seconds(max(0.0005, next - CACurrentMediaTime())))
        }
    }

    func testTurningMotionOffAndDismantlingLastViewReleaseResourcesWithoutAnotherDraw() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        guard let device = MTLCreateSystemDefaultDevice(), MTLFXFrameInterpolatorDescriptor.supportsDevice(device)
        else { throw XCTSkip("Needs native frame interpolation") }
        let store = RendererStore()
        weak var liveRenderer: Renderer?
        let view = makeView(device, width: 1280, height: 720)
        model.imageMode = .off
        model.resolutionMode = .off
        model.frameInterpolationMultiplier = 2
        model.load(try MediaSource(network: base + "/high.mp4"), remember: false)
        try await waitFor("loaded") { model.mpv.latestFrame != nil && model.isPlaying }
        do {
            let renderer = store.renderer(for: model)
            liveRenderer = renderer
            XCTAssertTrue(store.renderer(for: model) === renderer)
            view.delegate = renderer
            func draw() {
                renderer.sync(with: model)
                view.draw()
            }
            try await waitForMotion("native interpolation visible", timeout: 8, draw: draw) {
                model.pipelineStatus?.contains("MetalFX") == true
            }
            model.togglePlayPause()
            try await waitFor("paused with allocated interpolation resources") {
                draw()
                return model.playbackState == .paused
            }
            try await Task.sleep(for: .milliseconds(300))
            draw()
            let before = device.currentAllocatedSize
            let generation = model.mpv.latestFrame?.generation
            model.disableAllEffects()
            draw()
            try await Task.sleep(for: .milliseconds(400))
            let released = before - device.currentAllocatedSize
            print("RELEASE interpolation off \(released / 1_048_576) MiB")
            // Full-resolution depth, expanded optical flow, output and history.
            XCTAssertGreaterThan(released, 10 * 1_048_576)
            XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
            model.imageMode = .neural
            model.resolutionMode = .x2
            try await waitFor("upscale while paused") {
                draw()
                return model.currentPicture?.output.width == 2560
            }
            MetalVideoView.dismantleNSView(view, coordinator: renderer)
        }
        try await waitFor("last coordinator released without another draw") { liveRenderer == nil }
    }

    func testNativePreparationDoesNotDelayWarpAndCannotCrossMedia() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        guard let device = MTLCreateSystemDefaultDevice(), MTLFXFrameInterpolatorDescriptor.supportsDevice(device)
        else { throw XCTSkip("Needs native interpolation") }
        let builder = DispatchQueue(label: "test.slow.interpolator")
        let gate = DispatchSemaphore(value: 0)
        builder.async {
            if gate.wait(timeout: .now() + 12) == .timedOut { XCTFail("Playback waited for the native factory") }
        }
        defer { gate.signal() }
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model, interpolationBuilder: builder,
                                observeFrame: { frames.record($0) })
        let view = makeView(device, width: 1280, height: 720)
        view.delegate = renderer
        func draw() { renderer.sync(with: model); view.draw() }
        model.imageMode = .off
        model.resolutionMode = .off
        model.frameInterpolationMultiplier = 2
        model.load(try MediaSource(network: base + "/high.mp4"), remember: false)
        try await waitForMotion("Warp during native setup", draw: draw) {
            frames.snapshot.warp >= 6 && frames.snapshot.inputs >= 8
        }
        XCTAssertEqual(frames.snapshot.metalFX, 0)
        XCTAssertFalse(model.nativeFrameInterpolationUnsupported)
        let prior = model.mpv.latestFrame?.generation
        model.load(try MediaSource(network: base + "/clip.mp4"), remember: false)
        let before = frames.snapshot.warp
        try await waitForMotion("new media while still preparing", draw: draw) {
            frames.snapshot.warp >= before + 4 && frames.snapshot.width == 640
        }
        XCTAssertNotEqual(prior, model.mpv.latestFrame?.generation)
        XCTAssertEqual(frames.snapshot.metalFX, 0)
        gate.signal()
        try await waitForMotion("native recovery", timeout: 8, draw: draw) { frames.snapshot.metalFX > 3 }
        XCTAssertEqual(frames.snapshot.width, 640)
        XCTAssertEqual(frames.snapshot.height, 360)
        XCTAssertEqual(frames.snapshot.errors, 0)
        XCTAssertTrue(model.isPlaying)
    }

    func testFailedMotionCommandDiscardsTargetsAndRebuildsFromValidFrames() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        guard let device = MTLCreateSystemDefaultDevice(), MTLFXFrameInterpolatorDescriptor.supportsDevice(device)
        else { throw XCTSkip("Needs native interpolation") }
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
        let view = makeView(device, width: 1280, height: 720)
        view.delegate = renderer
        func draw() { renderer.sync(with: model); view.draw() }
        model.imageMode = .off
        model.resolutionMode = .off
        model.frameInterpolationMultiplier = 2
        model.load(try MediaSource(network: base + "/high.mp4"), remember: false)
        try await waitForMotion("first native frames", draw: draw) { frames.snapshot.metalFX > 3 }
        let start = frames.snapshot
        let active = device.currentAllocatedSize
        let generation = model.mpv.latestFrame?.generation
        let original = renderer.commandHealth
        original.markFailed()
        draw()
        XCTAssertFalse(renderer.commandHealth === original)
        try await Task.sleep(for: .milliseconds(250))
        // Motion targets include the once-initialized depth texture. The
        // source history and display drawable remain live.
        let released = active - device.currentAllocatedSize
        XCTAssertGreaterThan(released, 10 * 1_048_576)
        try await waitForMotion("recovered native frames", draw: draw) { frames.snapshot.metalFX > start.metalFX + 3 }
        print("RECOVER motion releasedMiB=\(released >> 20) before=\(start.metalFX) after=\(frames.snapshot.metalFX) warmup=\(frames.snapshot.warp - start.warp)")
        XCTAssertEqual(frames.snapshot.errors, 0)
        XCTAssertGreaterThan(frames.snapshot.warp, start.warp)
        XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
        XCTAssertTrue(model.isPlaying)

        // A late failure of the first command of the old generation must
        // not leave a once-initialized depth texture in a new generation.
        model.togglePlayPause()
        try await waitFor("paused before seek") { draw(); return model.playbackState == .paused }
        try await Task.sleep(for: .milliseconds(200))
        let beforeSeek = device.currentAllocatedSize
        let oldHealth = renderer.commandHealth
        model.seek(toSeconds: 6)
        try await waitFor("new paused frame after seek") {
            guard let frame = model.mpv.latestFrame else { return false }
            return frame.generation != generation && model.playbackState == .paused
        }
        draw()
        oldHealth.markFailed()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(renderer.commandHealth === oldHealth)
        XCTAssertFalse(renderer.commandHealth.hasFailed)
        let retired = beforeSeek - device.currentAllocatedSize
        XCTAssertGreaterThan(retired, 10 * 1_048_576)
        print("RECOVER seek retiredMiB=\(retired >> 20)")
    }

    func testPresetChangesReachLiveRendererAndReturnAfterQueuedHDR() async throws {
        let base = try server()
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Needs MetalFX") }
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let allFrames = GPUFrames(), pqFrames = GPUFrames()
        // This view draws only on demand. Input serials increase across loads,
        // but GPU callbacks for the last SDR draw can arrive after nextItem().
        let pqInputs = OSAllocatedUnfairLock(initialState: (after: UInt64.max, through: UInt64.max))
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frame in
            let range = pqInputs.withLock { $0 }
            if frame.inputSerial > range.after && frame.inputSerial <= range.through {
                pqFrames.record(frame)
            }
            allFrames.record(frame)
        })
        let view = makeView(device, width: 1600, height: 900)
        view.delegate = renderer
        let sdr = try MediaSource(network: base + "/clip.mp4")
        model.load(sdr, remember: false)
        model.enqueue(try MediaSource(network: base + "/pq.mp4"))
        model.enqueue(sdr)
        model.showsHUD = true
        model.showingQueue = true
        try await waitFor("playing") { model.isPlaying && model.mpv.latestFrame != nil }
        let generation = model.mpv.latestFrame?.generation
        let startTime = model.mpv.playbackTime
        model.imageMode = .classic
        model.enhancementStrength = 0.41
        model.resolutionMode = .x13
        model.motionMode = .off
        func check(_ engine: PicturePlan.Engine, _ strength: Double, _ width: Int, hdr: Bool = false) async throws {
            let frames = hdr ? pqFrames : allFrames
            let before = frames.snapshot
            try await waitFor("actual \(model.preset) output, HDR \(hdr)") {
                renderer.sync(with: model)
                view.draw()
                let after = frames.snapshot
                guard model.isPlaying, after.inputs > before.inputs + 1, after.width == width,
                      model.colorInfo?.isHDR == hdr, let picture = model.currentPicture else { return false }
                return picture.plan.engine == engine && abs(picture.plan.strength - strength) < 0.001 &&
                    picture.output.width == width
            }
            if hdr {
                XCTAssertEqual(model.currentPicture?.plan, .original)
                let pq = pqFrames.snapshot
                XCTAssertEqual(pq.metalFX + pq.warp, 0)
                XCTAssertNotNil(model.videoExportRestriction)
            }
        }
        let choices: [(QualityPreset, PicturePlan.Engine, Double, Int)] = [
            (.original, .off, 0, 640), (.balanced, .neural, 0.75, 1600),
            (.quality, .neural, 0.9, 1600), (.lowPower, .classic, 0.3, 640),
            (.smoothMotion, .classic, 0.45, 640), (.custom, .classic, 0.41, 832)
        ]
        for (preset, engine, strength, width) in choices {
            model.selectPreset(preset)
            try await check(engine, strength, width)
            XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
            XCTAssertEqual(model.mediaSource, sdr)
        }
        XCTAssertGreaterThan(model.mpv.playbackTime, startTime)
        model.selectPreset(.balanced)
        try await check(.neural, 0.75, 1600)
        let lastSDR = try XCTUnwrap(model.mpv.latestFrame?.inputSerial)
        pqInputs.withLock { $0.after = lastSDR }
        model.nextItem()
        try await check(.off, 0, 640, hdr: true)
        XCTAssertEqual(model.preset, .balanced)
        let lastPQ = try XCTUnwrap(model.mpv.latestFrame?.inputSerial)
        XCTAssertGreaterThan(lastPQ, lastSDR)
        pqInputs.withLock { $0.through = lastPQ }
        model.nextItem()
        try await check(.neural, 0.75, 1600)
        XCTAssertEqual(model.preset, .balanced)
        // Recheck all PQ callbacks observed by the time SDR output resumes.
        let pq = pqFrames.snapshot
        XCTAssertGreaterThanOrEqual(pq.inputs, 2)
        XCTAssertEqual(pq.metalFX + pq.warp, 0)
        XCTAssertEqual(allFrames.snapshot.errors, 0)
    }

    func testNetworkHDRBypassesEnhancementIncludingFirstPicture() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Needs Metal") }
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
        let view = makeView(device, width: 1600, height: 900)
        view.delegate = renderer
        model.imageMode = .neural
        model.resolutionMode = .x2
        for source in ["clip", "pq", "hlg", "clip"] {
            let hdr = source != "clip"
            let oldGeneration = model.mpv.latestFrame?.generation
            model.load(try MediaSource(network: base + "/" + source + ".mp4"), remember: false)
            if source == "pq" {
                // Force a draw of the next load before SwiftUI has synced
                // new settings. The previous SDR snapshot must be rejected.
                try await waitFor("new frame before display sync") {
                    guard let frame = model.mpv.latestFrame else { return false }
                    return frame.generation != oldGeneration && model.colorInfo?.isHDR == true
                }
                try await Task.sleep(for: .milliseconds(80))
                let previous = frames.snapshot.completed
                view.draw()
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(frames.snapshot.completed, previous, "old render settings processed a new load")
                XCTAssertNil(model.currentPicture)
            }
            let before = frames.snapshot.completed
            try await waitFor("metadata and first \(source) picture") {
                renderer.sync(with: model)
                view.draw()
                if hdr, let result = model.currentPicture { XCTAssertEqual(result.plan, .original) }
                return frames.snapshot.completed > before + 3 && model.currentPicture != nil && model.colorInfo != nil
            }
            let info = try XCTUnwrap(model.colorInfo)
            XCTAssertEqual(info.isHDR, hdr)
            let picture = try XCTUnwrap(model.currentPicture)
            if hdr {
                XCTAssertEqual(picture.input, picture.output)
                XCTAssertEqual(picture.plan, .original)
                XCTAssertEqual(picture.scalerCreations, 0)
                XCTAssertEqual(frames.snapshot.width, 640)
            } else if MTLFXSpatialScalerDescriptor.supportsDevice(device) {
                XCTAssertEqual(picture.plan.engine, .neural)
                XCTAssertEqual(picture.plan.scale, 2)
            }
            print("COLOR \(source) \(info.description) plan=\(picture.plan.engine.rawValue) scale=\(picture.plan.scale)")
        }
        XCTAssertEqual(frames.snapshot.errors, 0)
    }

    func testPausedProcessingRecoversFromCommandFailureWithoutUsingPriorGeneration() async throws {
        let base = try server()
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Needs MetalFX") }
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let renderer = Renderer(device: device, playerViewModel: model)
        let view = makeView(device, width: 1600, height: 900)
        view.delegate = renderer
        model.imageMode = .neural
        model.resolutionMode = .x2
        func draw() { renderer.sync(with: model); view.draw() }
        model.load(try MediaSource(network: base + "/clip.mp4"), remember: false, startPaused: true)
        try await waitFor("paused scaler") {
            draw()
            return model.currentPicture?.output.width == 1280 && model.playbackState == .paused
        }
        let generation = model.mpv.latestFrame?.generation
        let health = renderer.commandHealth
        // Simulate the completion signal, never cause an actual GPU reset.
        DispatchQueue.global().async { health.markFailed() }
        try await waitFor("invalidated cached texture") {
            draw()
            return model.currentPicture?.plan == .original
        }
        try await waitFor("recovered on the same frame") {
            draw()
            return model.currentPicture?.plan.engine == .neural && model.currentPicture?.scalerCreations == 2
        }
        XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
        XCTAssertEqual(model.playbackState, .paused)
        let recovered = renderer.commandHealth
        XCTAssertFalse(recovered === health)
        model.load(try MediaSource(network: base + "/clip.webm"), remember: false, startPaused: true)
        try await waitFor("new media") {
            draw()
            return model.currentPicture?.input.width == 320 && model.currentPicture?.plan.scale == 2
        }
        XCTAssertFalse(recovered === renderer.commandHealth)
        recovered.markFailed()
        for _ in 0..<10 {
            draw()
            try await Task.sleep(for: .milliseconds(8))
            XCTAssertEqual(model.currentPicture?.plan.scale, 2)
            XCTAssertEqual(model.currentPicture?.scalerCreations, 1)
        }
    }

    func testMotionSixtyOnSixtyKeepsUpAcrossJitterAtTheSourceBoundary() async throws {
        try await checkAlignedSixty(video: "sixty", screen: 60)
    }

    func testHDRSixtyOnProMotionWithAutoSavedUsesTheActualDrawRate() async throws {
        try await checkAlignedSixty(video: "pq60", screen: 120)
    }

    private func checkAlignedSixty(video: String, screen: Int) async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
        renderer.setDisplay(DisplayGeometry(maximumFPS: screen))
        let view = makeView(device, width: 1280, height: 720)
        view.delegate = renderer
        model.imageMode = .off
        model.resolutionMode = .off
        model.motionMode = .auto
        model.load(try MediaSource(network: base + "/" + video + ".mp4"), remember: false)
        try await waitFor("60 fps with a running presentation clock") {
            model.isPlaying && model.mpv.playbackTime > 0.5 && model.mpv.latestFrame?.hasTarget == true
        }
        let period = 1.0 / 60
        // Alternate around the scheduled time instead of relying on the
        // process start phase to hit this small but destructive window.
        let start = try XCTUnwrap(model.mpv.latestFrame).timeSeconds + 4 * period
        var initial = frames.snapshot
        for i in 0..<145 {
            let tick = start + Double(i) * period + (i.isMultiple(of: 2) ? -0.0011 : 0.0005)
            let delay = tick - CACurrentMediaTime()
            if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
            if i == 24 { initial = frames.snapshot }
            renderer.sync(with: model)
            autoreleasepool { view.draw() }
        }
        let last = frames.snapshot
        let count = last.inputs - initial.inputs
        let draws = last.completed - initial.completed
        let timing = try XCTUnwrap(model.currentMotion)
        XCTAssertEqual(model.colorInfo?.isHDR, video == "pq60")
        XCTAssertEqual(timing.plan.displayHz, 60)
        print("ALIGNED video=\(video) input=\(count) draws=\(draws) \(timing.diagnostics)")
        XCTAssertGreaterThanOrEqual(draws, 116)
        XCTAssertGreaterThanOrEqual(count, 114)
        XCTAssertEqual(last.errors, 0)
        XCTAssertEqual(last.warp + last.metalFX, 0)
        XCTAssertEqual(timing.flow.requests, 0)
        XCTAssertEqual(model.mpv.interpolationDelay, 0, accuracy: 0.0001)
    }

    func testContinuousNetworkPlayback() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let seconds = Int(env["SRV_NETWORK_SOAK_SECONDS"] ?? ""), (10...7200).contains(seconds) else {
            throw XCTSkip("Opt in with python3 script/test-network.py --soak 1800")
        }
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let frames = GPUFrames()
        let uhd = env["SRV_AUTO_HEIGHT"] == "2160"
        let stress = env["SRV_MOTION_LOAD"] == "1"
        let logAllSamples = seconds < 180 || env["SRV_MOTION_SAMPLES"] == "1"
        let automatic = env["SRV_AUTO_HEIGHT"] == "1080" || uhd
        let cadence = uhd ? 120.0 : 60.0
        var view: MTKView! = makeView(device, width: automatic ? 5120 : 1920, height: automatic ? 2880 : 1080)
        model.imageMode = automatic ? .auto : .neural
        model.enhancementStrength = automatic ? 0.65 : 0.6
        model.resolutionMode = automatic ? .auto : .x15
        model.motionMode = uhd ? .auto : .x2
        if stress { model.imageMode = .neural; model.resolutionMode = .x15 }
        var renderer: Renderer! = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
        renderer.setDisplay(DisplayGeometry(maximumFPS: Int(cadence)))
        view.delegate = renderer
        func memory(_ phase: String, at seconds: Double) {
            let snapshot = PlaybackMemory.snapshot(device, phase: phase, seconds: seconds)
            FileHandle.standardOutput.write(Data((snapshot + "\n").utf8))
        }
        memory("initial", at: 0)
        model.load(try MediaSource(network: base + "/continuous.mp4"), remember: false)
        try await waitFor("continuous movie", timeout: 10) { model.isPlaying && model.mpv.latestFrame != nil }
        let start = CACurrentMediaTime()
        let first = model.mpv.playbackTime
        var next = start, lastReport = start, lastSample = start
        var previous = GPUFrames.Sample()
        var maxSync = 0.0, syncCount = 0, sumSync = 0.0
        var count = 0, lastPosition = first
        var footprints = [Int]()
        var lastMotionTime: Double?
        var lastLevel: Int?
        while true {
            let now = CACurrentMediaTime()
            let elapsed = now - start
            let position = model.mpv.playbackTime
            let finished = elapsed >= Double(seconds) && position - first >= Double(seconds)
            guard elapsed < Double(seconds + 15), model.playbackState != .failed else {
                return XCTFail("Continuous playback stopped at \(position) s (\(model.playbackState))")
            }
            autoreleasepool {
                renderer.sync(with: model)
                view.draw()
            }
            if uhd, let data = model.currentMotion, data.interval > 0, data.sampledAt != lastMotionTime {
                lastMotionTime = data.sampledAt
                if logAllSamples || lastLevel != data.level {
                    // Only completed windows. A minute-end snapshot alone
                    // can miss a short burst of expired requests.
                    let gpu = data.frames.gpu.mean.map { String(format: "%.3f", $0 * 1000) } ?? "N/A"
                    let line = "LOAD t=\(Int(elapsed)) \(data.diagnostics) inputs=\(data.inputs) " +
                        "generated=\(data.frames.generated) gpuMs=\(gpu) drops=\(data.mpvDrops) " +
                        "computed=\(data.flow.computed) flowSec=\(data.flow.computeSeconds)\n"
                    FileHandle.standardOutput.write(Data(line.utf8))
                }
                lastLevel = data.level
            }
            if stress, elapsed > Double(seconds) * 0.55 && model.imageMode != .auto {
                model.imageMode = .auto
                model.resolutionMode = .auto
            }
            if now - lastSample >= 1 {
                XCTAssertGreaterThan(position, lastPosition)
                lastPosition = position
                lastSample = now
                if let value = model.metrics.avSync {
                    sumSync += abs(value)
                    maxSync = max(maxSync, abs(value))
                    syncCount += 1
                }
            }
            if finished || (now - lastReport >= (seconds >= 180 ? 60 : 5) && elapsed + 1 < Double(seconds)) {
                let sample = frames.snapshot
                let interval = now - lastReport
                let measured = sample.timed - previous.timed
                let gpu = measured > 0 ? String(format: "%.3f", (sample.seconds - previous.seconds) * 1000 / Double(measured)) : "N/A"
                let footprint = try XCTUnwrap(physicalFootprint())
                footprints.append(footprint)
                memory("playing", at: elapsed)
                let data = model.metrics
                let drops = [data.decoderDrops, data.outputDrops].map { $0.map(String.init) ?? "N/A" }.joined(separator: "/")
                let sync = syncCount > 0 ? String(format: "%.2f/%.2f", sumSync * 1000 / Double(syncCount), maxSync * 1000) : "N/A"
                let rates = String(format: "%.2f/%.2f/%.2f", Double(sample.inputs - previous.inputs) / interval,
                                   Double(sample.metalFX + sample.warp - previous.metalFX - previous.warp) / interval,
                                   Double(sample.completed - previous.completed) / interval)
                let picture = try XCTUnwrap(model.currentPicture)
                let details = "image=\(picture.plan.engine.rawValue) strength=\(picture.plan.strength) " +
                    "scale=\(picture.plan.scale) load=\(picture.load) lines=\(picture.plan.lineArt) " +
                    "scalers=\(picture.scalerCreations) output=\(sample.width)x\(sample.height)"
                let diagnostics = try XCTUnwrap(model.currentMotion).diagnostics
                let line = "SOAK t=\(Int(elapsed)) media=\(Int(position)) input/synth/submitsPerSec=\(rates) " +
                    "gpuMs=\(gpu) footprintMiB=\(footprint) metalMiB=\(device.currentAllocatedSize >> 20) " +
                    "dropsDec/Out=\(drops) avAbsMean/MaxMs=\(sync) cacheSec=\(data.bufferSeconds.map { String(format: "%.1f", $0) } ?? "N/A") " +
                    "cachedBytes=\(data.totalBytes.map(String.init) ?? "N/A") errors=\(sample.errors) \(details) \(diagnostics)\n"
                FileHandle.standardOutput.write(Data(line.utf8))
                previous = sample
                lastReport = now
                count += 1
            }
            if finished { break }
            next = max(next + 1.0 / cadence, CACurrentMediaTime() + 0.0005)
            try await Task.sleep(for: .seconds(max(0.0005, next - CACurrentMediaTime())))
        }
        let sample = frames.snapshot
        print("SOAK completed inputs=\(sample.inputs) MetalFX=\(sample.metalFX) warp=\(sample.warp) buffers=\(sample.completed) reports=\(count)")
        XCTAssertEqual(model.retryAttempt, 0)
        XCTAssertGreaterThan(syncCount, 0)
        XCTAssertGreaterThan(sample.timed, 0)
        XCTAssertGreaterThan(sample.metalFX + sample.warp, 0)
        XCTAssertEqual(sample.errors, 0)
        if uhd {
            let picture = try XCTUnwrap(model.currentPicture)
            XCTAssertEqual(picture.input, PixelSize(3840, 2160))
            XCTAssertEqual(picture.plan.engine, .off)
            XCTAssertEqual(picture.plan.scale, 1)
            XCTAssertEqual(picture.output, PixelSize(3840, 2160))
            XCTAssertGreaterThan(Double(sample.inputs) / Double(seconds), 55)
            XCTAssertLessThan(maxSync, 0.1)
            if !stress {
                XCTAssertGreaterThan(Double(sample.metalFX + sample.warp) / Double(seconds), 40)
            }
        } else if automatic {
            let picture = try XCTUnwrap(model.currentPicture)
            XCTAssertEqual(picture.input, PixelSize(1920, 1080))
            XCTAssertEqual(PixelSize(sample.width, sample.height), picture.output)
            XCTAssertEqual(picture.plan.output(for: picture.input), picture.output)
            XCTAssertLessThanOrEqual(sample.width, 5120)
            XCTAssertLessThanOrEqual(sample.height, 2880)
            if picture.load == 0 && MTLFXSpatialScalerDescriptor.supportsDevice(device) {
                XCTAssertEqual(picture.plan.engine, .neural)
                XCTAssertEqual(picture.output, PixelSize(5120, 2880))
            }
            XCTAssertLessThan(maxSync, 0.1)
        } else {
            XCTAssertEqual(sample.width, 1920)
            XCTAssertEqual(sample.height, 1080)
        }
        if footprints.count >= 10 {
            let early = footprints.dropFirst(2).prefix(3).sorted()[1]
            let late = footprints.suffix(3).sorted()[1]
            print("SOAK warm-to-end physical footprint change \(late - early) MiB")
            XCTAssertLessThan(late - early, 128, "Investigate sustained post-warm-up growth")
        }

        // Do not draw again after closing. Probe the same player and Metal
        // device so deinit or process exit cannot hide retained surfaces.
        let released = { [weak image = model.mpv.latestFrame?.pixelBuffer] in image == nil }
        XCTAssertFalse(released())
        let activeBytes = device.currentAllocatedSize
        model.closeMedia()
        renderer.sync(with: model)
        try await waitFor("final frame retirement without another draw", timeout: 4) {
            released() && model.mpv.latestFrame == nil
        }
        try await Task.sleep(for: .seconds(2))
        memory("closed", at: CACurrentMediaTime() - start)
        if uhd { XCTAssertLessThan(device.currentAllocatedSize, activeBytes) }
        // Separate the footprint while the idle 5K view is still alive
        // from the one after MetalKit is explicitly asked to trim it.
        view.delegate = nil
        view.releaseDrawables()
        try await Task.sleep(for: .milliseconds(250))
        memory("trimmed", at: CACurrentMediaTime() - start)
        XCTAssertEqual(frames.snapshot.errors, 0)
        let retiredView = { [weak original = view] in original == nil }
        let retiredRenderer = { [weak original = renderer] in original == nil }
        view = nil
        try await waitFor("offscreen view retired") { retiredView() }
        try await Task.sleep(for: .milliseconds(250))
        memory("viewReleased", at: CACurrentMediaTime() - start)
        renderer = nil
        try await waitFor("offscreen renderer retired") { retiredRenderer() }
        try await Task.sleep(for: .milliseconds(250))
        memory("rendererReleased", at: CACurrentMediaTime() - start)
        model.mpv.shutdown()
        try await Task.sleep(for: .milliseconds(250))
        memory("shutdown", at: CACurrentMediaTime() - start)
    }

    /// The loopback server makes the same bitstream available as a local
    /// file and via HTTP. Use a fixed 5K offscreen target so windows and
    /// display scaling cannot change between rows of the comparison.
    func testPlaybackMatrix() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["SRV_PLAYBACK_MATRIX"], let profiles = env["SRV_TEST_PROFILES"] else {
            throw XCTSkip("Opt in with python3 script/test-network.py --matrix full")
        }
        let base = try server()
        let directory = URL(fileURLWithPath: try XCTUnwrap(env["SRV_TEST_PLAYBACK_FILE"])).deletingLastPathComponent()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let frames = GPUFrames()
        let view = makeView(device, width: 5120, height: 2880)
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
        view.delegate = renderer
        let automatic = mode == "auto"
        let modes: [String]
        switch mode {
        case "auto": modes = ["auto", "auto+fi"]
        case "motion": modes = ["fi", "neural+sr+fi"]
        case "full": modes = ["off", "neural", "sr", "fi", "neural+sr", "neural+sr+fi"]
        default: modes = ["off", "neural+sr+fi"]
        }
        for spec in profiles.split(separator: ",") {
            let descriptor = spec.split(separator: "_").compactMap { Int($0) }
            guard descriptor.count == 2 else { return XCTFail("Malformed fixture profile") }
            let name = "profile_\(descriptor[0])_\(descriptor[1]).mp4"
            let sources = [try MediaSource(file: directory.appendingPathComponent(name)),
                           try MediaSource(network: base + "/" + name)]
            let targets: [(MotionMode, Int)]
            switch descriptor[1] {
            case 24: targets = [(.auto, 60), (.fps48, 60), (.fps60, 60), (.fps60, 64), (.fps60, 120), (.x3, 120)]
            case 30: targets = [(.auto, 60), (.fps48, 50), (.fps48, 60), (.fps60, 60), (.fps90, 120)]
            case 60: targets = [(.auto, 60), (.fps90, 90), (.fps90, 100), (.fps90, 120), (.auto, 120), (.fps120, 120)]
            default: targets = []
            }
            let cases: [(String, MotionMode, Int)] = mode == "targets"
                ? targets.map { ("fi-\($0.rawValue)-\($1)", $0, $1) }
                : modes.map { ($0, $0.contains("fi") ? automatic ? .auto : .x2 : .off,
                               mode == "motion" || (automatic && $0.contains("fi")) ? 120 : 60) }
            for source in sources {
                for (effects, selection, hz) in cases {
                    let id = "\(source.isStream ? "http" : "local") \(spec) \(effects)"
                    let cadence = Double(hz)
                    renderer.setDisplay(DisplayGeometry(screen: PixelSize(5120, 2880), maximumFPS: Int(cadence)))
                    model.imageMode = automatic ? .auto : effects.contains("neural") ? .neural : .off
                    model.enhancementStrength = automatic ? 0.65 : 0.6
                    model.resolutionMode = automatic ? .auto : effects.contains("sr") ? .x15 : .off
                    model.motionMode = selection
                    model.load(source, remember: false)
                    try await waitFor(id, timeout: 12) { model.isPlaying && model.mpv.latestFrame != nil }
                    let buffer = try XCTUnwrap(model.mpv.latestFrame?.pixelBuffer)
                    XCTAssertEqual(CVPixelBufferGetHeight(buffer), descriptor[0], id)
                    XCTAssertTrue(model.audioTracks.contains { $0.isSelected }, id)
                    XCTAssertEqual(model.canProcessLocalFile, !source.isStream, id)
                    var start = CACurrentMediaTime(), next = start
                    var initial = frames.snapshot
                    var initialDrops: Int64?
                    var peakAV: Double?
                    var warmed = false
                    var sampledAt = 0.0
                    while !warmed || CACurrentMediaTime() - start < 3 {
                        let now = CACurrentMediaTime()
                        if !warmed && now - start >= 1 {
                            warmed = true
                            start = now
                            initial = frames.snapshot
                            initialDrops = model.metrics.outputDrops
                        }
                        if warmed, let av = model.metrics.avSync { peakAV = max(peakAV ?? 0, abs(av) * 1000) }
                        autoreleasepool {
                            renderer.sync(with: model)
                            view.draw()
                        }
                        if let timing = model.currentMotion, timing.sampledAt != sampledAt {
                            sampledAt = timing.sampledAt
                            if timing.interval >= 1 {
                                let row = "BUDGET \(id) \(timing.diagnostics) inputs=\(timing.inputs) synth=\(timing.frames.generated) gpuMs=\((timing.frames.gpu.mean ?? 0) * 1000) drops=\(timing.mpvDrops)\n"
                                FileHandle.standardOutput.write(Data(row.utf8))
                            }
                        }
                        next = max(next + 1.0 / cadence, CACurrentMediaTime() + 0.0005)
                        try await Task.sleep(for: .seconds(max(0.0005, next - CACurrentMediaTime())))
                    }
                    let elapsed = CACurrentMediaTime() - start
                    let final = frames.snapshot
                    let count = final.timed - initial.timed
                    let actual = Double(final.inputs - initial.inputs) / elapsed
                    let generated = Double(final.metalFX + final.warp - initial.metalFX - initial.warp) / elapsed
                    let completed = Double(final.completed - initial.completed) / elapsed
                    let gpu = count > 0 ? (final.seconds - initial.seconds) * 1000 / Double(count) : nil
                    let drops = model.metrics.outputDrops.flatMap { end in initialDrops.map { end - $0 } }
                    func measurement(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "N/A" }
                    let picture = try XCTUnwrap(model.currentPicture, id)
                    let processed = final.processed - initial.processed
                    let cost = processed > 0 ? 1000 * (final.processedSeconds - initial.processedSeconds) / Double(processed) : nil
                    let details = "image=\(picture.plan.engine.rawValue) strength=\(measurement(picture.plan.strength)) " +
                        "lines=\(picture.plan.lineArt) scale=\(picture.plan.scale) load=\(picture.load) " +
                        "scalers=\(picture.scalerCreations) cadence=\(Int(cadence)) processingMs=\(measurement(cost))"
                    let motion = try XCTUnwrap(model.currentMotion)
                    let line = "MATRIX \(id) input=\(measurement(actual)) synth=\(measurement(generated)) " +
                        "completed=\(measurement(completed)) gpuMs=\(measurement(gpu)) avPeakMs=\(measurement(peakAV)) " +
                        "drops=\(drops.map(String.init) ?? "N/A") decoderDrops=\(model.metrics.decoderDrops.map(String.init) ?? "N/A") " +
                        "cacheSec=\(measurement(model.metrics.bufferSeconds)) footprintMiB=\(try XCTUnwrap(physicalFootprint())) " +
                        "metalMiB=\(device.currentAllocatedSize >> 20) metalFXFrames=\(final.metalFX - initial.metalFX) " +
                        "warpFrames=\(final.warp - initial.warp) output=\(final.width)x\(final.height) \(details) \(motion.diagnostics)\n"
                    FileHandle.standardOutput.write(Data(line.utf8))
                    XCTAssertGreaterThan(actual, 0, id)
                    XCTAssertGreaterThan(completed, 0, id)
                    XCTAssertEqual(final.errors, 0, id)
                    XCTAssertEqual(model.retryAttempt, 0, id)
                    XCTAssertNil(model.playbackErrorMessage, id)
                    XCTAssertGreaterThan(model.mpv.playbackTime, 2, id)
                    if descriptor[1] == 60 && (automatic || effects == "off" || effects == "fi") {
                        // The renderer must not lose a large fraction of 60 fps inputs
                        // when source and display cadences align at an unlucky phase.
                        XCTAssertGreaterThan(actual, 55, id)
                    }
                    if mode == "targets" {
                        let fps = Double(descriptor[1])
                        let expected = MotionPlan(mode: selection, nominalFPS: fps, displayHz: hz)
                        XCTAssertEqual(motion.plan.targetFPS, expected.targetFPS, accuracy: 0.2, id)
                        XCTAssertGreaterThan(actual, fps * 0.94, id)
                        XCTAssertLessThanOrEqual(generated, expected.targetFPS - fps + 1, id)
                        if expected.enabled {
                            XCTAssertGreaterThan(generated, (expected.targetFPS - fps) * 0.8, id)
                        }
                        XCTAssertLessThan(try XCTUnwrap(peakAV, id), 100, id)
                    }
                    if !effects.contains("fi") || descriptor[1] >= Int(cadence) {
                        XCTAssertEqual(generated, 0, id)
                        XCTAssertEqual(motion.flow.requests, 0, id)
                        XCTAssertEqual(model.mpv.interpolationDelay, 0, accuracy: 0.002, id)
                    }
                    if automatic {
                        let size = PixelSize(descriptor[0] * 16 / 9, descriptor[0])
                        XCTAssertEqual(picture.input, size, id)
                        XCTAssertEqual(picture.plan.output(for: size), picture.output, id)
                        XCTAssertEqual(PixelSize(final.width, final.height), picture.output, id)
                        XCTAssertLessThanOrEqual(final.width, 5120, id)
                        XCTAssertLessThanOrEqual(final.height, 2880, id)
                        XCTAssertLessThanOrEqual(picture.plan.strength, 0.65, id)
                        XCTAssertGreaterThan(processed, 0, id)
                        XCTAssertNotNil(peakAV, id)
                        if descriptor[0] == 2160 {
                            XCTAssertEqual(picture.plan.engine, .off, id)
                            XCTAssertLessThanOrEqual(picture.plan.scale, descriptor[1] == 60 ? 1 : 4.0 / 3, id)
                        } else if picture.load < 2 && MTLFXSpatialScalerDescriptor.supportsDevice(device) {
                            XCTAssertGreaterThan(picture.plan.scale, 1, id)
                            XCTAssertNotEqual(picture.plan.engine, .off, id)
                        }
                    } else {
                        let scaled = effects.contains("sr") && MTLFXSpatialScalerDescriptor.supportsDevice(device)
                        let expectedHeight = scaled ? descriptor[0] * 3 / 2 : descriptor[0]
                        XCTAssertEqual(final.height, expectedHeight, id)
                        XCTAssertEqual(final.width, expectedHeight * 16 / 9, id)
                    }
                    if effects.contains("fi") && descriptor[0] <= 1080 && descriptor[1] <= 30 {
                        XCTAssertGreaterThan(generated, 0, id)
                    }
                    model.closeMedia()
                    renderer.sync(with: model)
                    view.draw()
                    XCTAssertNil(model.mpv.latestFrame)
                }
            }
        }
    }

    private func makeView(_ device: MTLDevice, width: Int, height: Int) -> MTKView {
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: width, height: height), device: device)
        view.isPaused = true
        view.colorPixelFormat = PipelineFormat.drawable
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: width, height: height)
        return view
    }

    private func physicalFootprint() -> Int? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : nil
    }
}

/// These drawables belong to a real window. A presented callback does
/// not imply new content: app redraws are counted separately from synthesis.
private final class WindowDraws: NSObject, MTKViewDelegate {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var presented = 0, notPresented = 0
        func record(time: CFTimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            if time > 0 { presented += 1 } else { notPresented += 1 }
        }
        var counts: (shown: Int, skipped: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (presented, notPresented)
        }
    }

    let counter = Counter()
    let renderer: Renderer

    init(_ renderer: Renderer) { self.renderer = renderer }

    func draw(in view: MTKView) {
        view.currentDrawable?.addPresentedHandler { [counter] drawable in
            counter.record(time: drawable.presentedTime)
        }
        renderer.draw(in: view)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        renderer.mtkView(view, drawableSizeWillChange: size)
    }
}

@MainActor
final class DisplayTransitions: NSObject, NSWindowDelegate {
    var isFullScreen = false
    func windowDidEnterFullScreen(_ notification: Notification) { isFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { isFullScreen = false }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { XCTFail("AppKit refused fullscreen") }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { XCTFail("AppKit refused fullscreen exit") }
}

extension NetworkPlaybackTests {
    /// Use a non-activating panel except when testing native fullscreen.
    func testWindowAcrossDisplays() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let modeName = env["SRV_WINDOW_TEST"], ["window", "fullscreen", "player"].contains(modeName) else {
            throw XCTSkip("Opt in with python3 script/test-network.py --displays")
        }
        let base = try server()
        let fullscreen = modeName == "fullscreen"
        let autoHeight = env["SRV_AUTO_HEIGHT"].flatMap(Int.init)
        let automatic = autoHeight != nil
        let app = NSApplication.shared
        let originalPolicy = app.activationPolicy()
        if fullscreen {
            guard app.setActivationPolicy(.regular) else { throw XCTSkip("No interactive login session") }
        }
        // SwiftPM runs XCTest without an AppKit event loop. Both panels
        // and fullscreen windows need their visibility updates dispatched.
        let transitions = DisplayTransitions()
        var events: Task<Void, Never>?
        if !app.isRunning {
            if fullscreen { app.finishLaunching() }
            events = Task { @MainActor in
                while !Task.isCancelled {
                    while let event = app.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
                        app.sendEvent(event)
                    }
                    app.updateWindows()
                    try? await Task.sleep(for: .milliseconds(8))
                }
            }
        }
        defer {
            events?.cancel()
            if fullscreen { _ = app.setActivationPolicy(originalPolicy) }
        }
        let screens = NSScreen.screens
        guard let first = screens.first else { throw XCTSkip("No active window server") }
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        if modeName == "player" {
            return try await verifyPlayerWindow(model, base: base, screens: screens)
        }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model,
                                observePresentation: { frames.presented($0) }, observeFrame: { frames.record($0) })
        // Mirror SwiftUI's publication of changes to mpv metrics during the
        // test. Neither the native window nor the test polls on draw.
        let updates = Task { @MainActor in
            while !Task.isCancelled {
                renderer.sync(with: model)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { updates.cancel() }
        let draws = WindowDraws(renderer)
        let view = VideoSurface(frame: CGRect(x: 0, y: 0, width: 800, height: 450), device: device)
        view.renderer = renderer
        view.model = model
        view.isPaused = true
        view.delegate = draws
        view.preferredFramesPerSecond = 120
        view.colorPixelFormat = PipelineFormat.drawable
        view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        let panel: NSWindow
        if fullscreen {
            panel = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable],
                             backing: .buffered, defer: false, screen: first)
            panel.collectionBehavior = .fullScreenPrimary
            panel.delegate = transitions
        } else {
            panel = NSPanel(contentRect: view.frame, styleMask: [.nonactivatingPanel, .titled],
                            backing: .buffered, defer: false, screen: first)
            panel.ignoresMouseEvents = true
            panel.level = .floating
        }
        panel.title = "CinePier — Display test"
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = view
        defer {
            view.isPaused = true
            view.delegate = nil
            panel.orderOut(nil)
            panel.close()
        }
        model.imageMode = automatic ? .auto : .neural
        model.enhancementStrength = automatic ? 0.65 : 0.6
        model.resolutionMode = automatic ? .auto : .x15
        model.motionMode = automatic ? .auto : .x2
        let file = URL(fileURLWithPath: try XCTUnwrap(env["SRV_TEST_PLAYBACK_FILE"]))
            .deletingLastPathComponent().appendingPathComponent("continuous.mp4")
        let sources = [try MediaSource(file: file), try MediaSource(network: base + "/continuous.mp4")]
        for source in sources {
            model.load(source, remember: false)
            try await waitFor("first window frame", timeout: 10) { model.isPlaying && model.mpv.latestFrame != nil }
            renderer.sync(with: model)
            let generation = try XCTUnwrap(model.mpv.latestFrame).generation
            for screen in screens {
                let number = try XCTUnwrap(screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)
                let display = number.uint32Value
                let role = CGDisplayIsBuiltin(display) != 0 ? "internal" : "external"
                let mode = try XCTUnwrap(CGDisplayCopyDisplayMode(display))
                let bounds = screen.visibleFrame
                let frame = NSRect(x: bounds.midX - 400, y: bounds.midY - 225, width: 800, height: 450)
                panel.setFrame(panel.frameRect(forContentRect: frame), display: true)
                if fullscreen {
                    app.activate()
                    panel.makeKeyAndOrderFront(nil)
                } else {
                    panel.orderFrontRegardless()
                }
                view.isPaused = false
                try await waitFor("window on \(role) display") { panel.screen == screen && panel.isVisible }
                if fullscreen {
                    try await waitFor("visible test window") { panel.occlusionState.contains(.visible) }
                    panel.toggleFullScreen(nil)
                    try await waitFor("native fullscreen on \(role) display") {
                        transitions.isFullScreen && panel.styleMask.contains(.fullScreen) && panel.screen == screen &&
                            view.bounds.width >= screen.frame.width * 0.95
                    }
                }
                if automatic {
                    model.compareMode = source.isStream ? .topBottom : .leftRight
                    model.dividerPosition = 0.35
                    renderer.sync(with: model)
                }
                // isVisible also includes windows hidden by another Space.
                // Require a visible window and a new real presentation before
                // warm-up. Keep the independent measurement assertion below.
                func surfaceState() -> String {
                    "visible=\(panel.occlusionState.contains(.visible)) activeSpace=\(panel.isOnActiveSpace) " +
                    "sameScreen=\(panel.screen == screen) fullscreen=\(panel.styleMask.contains(.fullScreen))"
                }
                let beforeMove = draws.counter.counts
                let firstCompleted = frames.snapshot.completed
                do {
                    try await waitFor("presented drawable on " + role, timeout: 10) {
                        panel.screen == screen && panel.occlusionState.contains(.visible)
                            && draws.counter.counts.shown > beforeMove.shown
                    }
                } catch {
                    let end = draws.counter.counts
                    let completed = frames.snapshot.completed - firstCompleted
                    print("WINDOW unavailable \(role) \(surfaceState()) paused=\(view.isPaused) " +
                          "completed=\(completed) shown=\(end.shown - beforeMove.shown) zero=\(end.skipped - beforeMove.skipped)")
                    throw error
                }
                try await Task.sleep(for: .seconds(1))
                if automatic, fullscreen, screen === first, !source.isStream {
                    try await waitFor("key test window") { panel.isKeyWindow }
                    try verifyPreviewTracking(app, panel: panel, model: model)
                }
                let initial = frames.snapshot, counts = draws.counter.counts
                let start = CACurrentMediaTime(), position = model.mpv.playbackTime
                try await Task.sleep(for: .seconds(3))
                let elapsed = CACurrentMediaTime() - start
                let final = frames.snapshot, last = draws.counter.counts
                let shown = last.shown - counts.shown
                let skipped = last.skipped - counts.skipped
                let completed = final.completed - initial.completed
                let inputs = final.inputs - initial.inputs
                let synth = final.metalFX + final.warp - initial.metalFX - initial.warp
                func rate(_ count: Int) -> String { String(format: "%.2f", Double(count) / elapsed) }
                let data = model.metrics
                let timed = final.timed - initial.timed
                let gpu = timed > 0 ? String(format: "%.3f", (final.seconds - initial.seconds) * 1000 / Double(timed)) : "N/A"
                let av = data.avSync.map { String(format: "%.2f", $0 * 1000) } ?? "N/A"
                let size = view.drawableSize
                let picture = try XCTUnwrap(model.currentPicture)
                let processed = final.processed - initial.processed
                let cost = processed > 0 ? String(format: "%.3f", 1000 * (final.processedSeconds - initial.processedSeconds) / Double(processed)) : "N/A"
                let nominal = try XCTUnwrap(model.mpv.latestFrame?.nominalInterval)
                let sourceFPS = 1 / nominal
                let details = "fps=\(sourceFPS) source=\(picture.input.width)x\(picture.input.height) " +
                    "output=\(final.width)x\(final.height) image=\(picture.plan.engine.rawValue) " +
                    "strength=\(picture.plan.strength) scale=\(picture.plan.scale) load=\(picture.load) " +
                    "lines=\(picture.plan.lineArt) scalers=\(picture.scalerCreations) compare=\(model.compareMode) processingMs=\(cost)"
                let motion = try XCTUnwrap(model.currentMotion)
                XCTAssertEqual((view.layer as? CAMetalLayer)?.maximumDrawableCount,
                               DisplayTiming.drawableCount(screenHz: motion.screenHz, source: picture.input))
                let real = final.realPresentations - initial.realPresentations
                let generated = final.syntheticPresentations - initial.syntheticPresentations
                let repeated = final.repeatedPresentations - initial.repeatedPresentations
                let breakdown = "shownInputs=\(rate(real)) shownGenerated=\(rate(generated)) shownRepeats=\(rate(repeated)) " +
                    "metalFXFrames=\(final.metalFX - initial.metalFX) warpFrames=\(final.warp - initial.warp)"
                XCTAssertLessThanOrEqual(abs(shown - real - generated - repeated), 2)
                XCTAssertLessThanOrEqual(generated, synth + 3)
                print("WINDOW \(source.kind.rawValue) \(role) layout=\(modeName) mode=\(mode.pixelWidth)x\(mode.pixelHeight) maxHz=\(screen.maximumFramesPerSecond) backing=\(screen.backingScaleFactor) drawable=\(Int(size.width))x\(Int(size.height)) input=\(rate(inputs)) synth=\(rate(synth)) completed=\(rate(completed)) presented=\(rate(shown)) skippedCallbacks=\(skipped) gpuMs=\(gpu) avMs=\(av) \(details) \(breakdown) \(motion.diagnostics)")
                XCTAssertEqual(view.convertToBacking(view.bounds).size, size)
                XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
                XCTAssertEqual(model.retryAttempt, 0)
                XCTAssertEqual(final.errors, 0)
                if let autoHeight {
                    XCTAssertEqual(picture.input, PixelSize(autoHeight * 16 / 9, autoHeight))
                    let native = VideoSurface.nativePixels(for: display, active: mode)
                    let canvas = fullscreen ? native : PixelSize(min(Int(size.width), native.width),
                                                                min(Int(size.height), native.height))
                    let requestedFPS = env["SRV_AUTO_RATE"].flatMap(Double.init) ?? (autoHeight == 720 ? 24 : 30)
                    XCTAssertEqual(sourceFPS, requestedFPS, accuracy: 0.01)
                    let expected = PicturePlan.resolve(model.pictureRequest, source: picture.input, canvas: canvas,
                                                       fps: sourceFPS,
                                                       load: picture.load, motionLoad: motion.level, metalFX: MTLFXSpatialScalerDescriptor.supportsDevice(device),
                                                       lineArt: picture.plan.lineArt)
                    XCTAssertEqual(picture.plan, expected)
                    XCTAssertEqual(PixelSize(final.width, final.height), expected.output(for: picture.input))
                    let capable = MotionPlan(mode: .auto, nominalFPS: sourceFPS, displayHz: motion.screenHz)
                    if capable.enabled {
                        XCTAssertGreaterThan(synth, 0)
                    } else {
                        XCTAssertEqual(synth, 0)
                        XCTAssertEqual(motion.flow.requests, 0)
                        XCTAssertEqual(model.mpv.interpolationDelay, 0)
                    }
                    XCTAssertLessThan(abs(try XCTUnwrap(data.avSync)), 0.1)
                } else {
                    XCTAssertEqual(final.height, 1080)
                }
                XCTAssertGreaterThan(inputs, 0)
                XCTAssertGreaterThan(shown, 0, "Window visible: \(panel.occlusionState.contains(.visible)), zero timestamps: \(skipped)")
                XCTAssertGreaterThan(model.mpv.playbackTime - position, 2)
                if automatic, sourceFPS == 60, motion.screenHz >= 60 {
                    // Apply the same source-rate floor with Auto running.
                    // GPU completion alone can pass while most drawables
                    // have no presentation timestamp during a Space change.
                    let state = "Auto \(role) \(surfaceState()) zero=\(skipped) " +
                        "real=\(rate(real)) generated=\(rate(generated))"
                    XCTAssertTrue(panel.screen == screen && panel.occlusionState.contains(.visible), state)
                    XCTAssertGreaterThan(Double(inputs) / elapsed, 55, state)
                    XCTAssertGreaterThan(Double(real) / elapsed, 54, state)
                    if MotionPlan(mode: .auto, nominalFPS: sourceFPS, displayHz: motion.screenHz).enabled {
                        XCTAssertGreaterThan(generated, 0, state)
                    }

                    // The same video, screen and comparison at a 60 Hz draw
                    // cadence. Verify real 1:1 presentations after detaching
                    // the receiver. Do not change the physical display mode.
                    model.motionMode = .off
                    view.preferredFramesPerSecond = 60
                    renderer.sync(with: model)
                    // An occluded CAMetalLayer can finish 60 GPU commands
                    // per second without presenting a single frame. Recheck
                    // visibility after the refresh-rate transition as well.
                    let prior = draws.counter.counts.shown
                    do {
                        try await waitFor("visible source-only timing on \(role)", timeout: 10) {
                            model.currentMotion?.mode == .off && model.mpv.interpolationDelay == 0 &&
                            panel.screen == screen && panel.occlusionState.contains(.visible) &&
                            draws.counter.counts.shown > prior
                        }
                    } catch {
                        print("SOURCE60 unavailable \(role) \(surfaceState())")
                        throw error
                    }
                    try await Task.sleep(for: .seconds(1.15))
                    let baseline = draws.counter.counts, before = frames.snapshot, then = CACurrentMediaTime()
                    let startState = surfaceState()
                    try await Task.sleep(for: .seconds(3))
                    let after = frames.snapshot, seconds = CACurrentMediaTime() - then
                    let callbacks = draws.counter.counts
                    let shown = callbacks.shown - baseline.shown
                    let zero = callbacks.skipped - baseline.skipped
                    let accounted = after.realPresentations - before.realPresentations
                        + (after.repeatedPresentations - before.repeatedPresentations)
                        + (after.syntheticPresentations - before.syntheticPresentations)
                    let visibility = "\(startState) → \(surfaceState()), shown=\(shown), zero=\(zero)"
                    XCTAssertTrue(panel.screen == screen && panel.occlusionState.contains(.visible), visibility)
                    XCTAssertLessThanOrEqual(abs(shown - accounted), 2, visibility)
                    let real = Double(after.realPresentations - before.realPresentations) / seconds
                    let repeats = Double(after.repeatedPresentations - before.repeatedPresentations) / seconds
                    let picked = Double(after.inputs - before.inputs) / seconds
                    let synth = after.syntheticPresentations - before.syntheticPresentations
                    let clock = try XCTUnwrap(model.currentMotion)
                    func fmt(_ n: Double) -> String { String(format: "%.2f", n) }
                    let stats = "input=\(fmt(picked)) shownInputs=\(fmt(real)) repeated=\(fmt(repeats)) shownSynthCount=\(synth)"
                    print("SOURCE60 \(source.kind.rawValue) \(role) layout=\(modeName) height=\(picture.input.height) \(stats) \(clock.diagnostics) shownCount=\(shown) zeroCount=\(zero) \(surfaceState())")
                    XCTAssertGreaterThan(picked, 55, visibility)
                    XCTAssertGreaterThan(real, 54, visibility)
                    XCTAssertEqual(synth, 0)
                    XCTAssertEqual(after.errors, 0)
                    XCTAssertEqual(clock.flow.requests, 0)
                    XCTAssertEqual(model.mpv.interpolationDelay, 0)
                    XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
                    model.motionMode = .auto
                    view.preferredFramesPerSecond = 120
                    renderer.sync(with: model)
                }
                if fullscreen {
                    XCTAssertTrue(panel.styleMask.contains(.fullScreen))
                    panel.toggleFullScreen(nil)
                    try await waitFor("exit fullscreen on \(role)") {
                        !transitions.isFullScreen && !panel.styleMask.contains(.fullScreen) && view.bounds.width < screen.frame.width * 0.95
                    }
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            view.isPaused = true
            model.closeMedia()
        }
    }

    /// These events are dispatched solely within the XCTest process. No
    /// system-wide Keyboard or Accessibility control is used.
    private func verifyPreviewTracking(_ app: NSApplication, panel: NSWindow, model: PlayerViewModel) throws {
        func send(_ type: NSEvent.EventType, repeating: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                                       timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: panel.windowNumber, context: nil,
                                                       characters: "v", charactersIgnoringModifiers: "v",
                                                       isARepeat: repeating, keyCode: 9))
            app.sendEvent(event)
        }
        let original = model.comparison
        XCTAssertTrue(original.mode.isSplit)
        try send(.keyDown)
        XCTAssertTrue(model.previewOriginal)
        XCTAssertEqual(model.comparison.mode, .original)
        try send(.keyUp)
        XCTAssertEqual(model.comparison, original)
        try send(.keyDown)
        XCTAssertTrue(model.previewOriginal)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: NSMenu())
        XCTAssertEqual(model.comparison, original)
        try send(.keyDown, repeating: true)
        XCTAssertFalse(model.previewOriginal)
        try send(.keyUp)
        print("KEY V down, release, menu cancellation and repeat suppression verified")
    }

    /// An MTKView-only window cannot detect redraw storms caused by
    /// publishing unchanged mpv state to the entire SwiftUI control tree.
    private func verifyPlayerWindow(_ model: PlayerViewModel, base: String, screens: [NSScreen]) async throws {
        // Keep the full SwiftUI hierarchy visible on the selected display
        // without moving keyboard focus or following the active app's Space.
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 900),
                             styleMask: [.nonactivatingPanel, .titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.title = "CinePier — Controls test"
        panel.level = .floating
        let overlays = ProcessInfo.processInfo.environment["SRV_TEST_OVERLAYS"] ?? "off"
        model.showsHUD = overlays != "off"
        // The test owns a fixed content rect. A bare NSHostingView otherwise
        // asks for window size extrema on every slider tick, unlike the
        // window managed by SwiftUI. Exercise the actual overlay hierarchy.
        let host = NSHostingView(rootView: ContentView(playerViewModel: model))
        host.sizingOptions = []
        panel.contentView = host
        defer {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        model.imageMode = .auto
        model.resolutionMode = .auto
        model.motionMode = .auto
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"])
        let file = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("continuous.mp4")
        for source in [try MediaSource(file: file), try MediaSource(network: base + "/continuous.mp4")] {
            model.load(source, remember: false)
            model.showingQueue = overlays == "queue"
            for screen in screens {
                let number = try XCTUnwrap(screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)
                let role = CGDisplayIsBuiltin(number.uint32Value) != 0 ? "internal" : "external"
                let bounds = screen.visibleFrame
                panel.setFrameOrigin(NSPoint(x: bounds.midX - panel.frame.width / 2,
                                             y: bounds.midY - panel.frame.height / 2))
                panel.orderFrontRegardless()
                let id = "\(source.kind.rawValue) \(role)"
                let warm = CACurrentMediaTime() + 3
                try await waitFor("visible controls on \(id)", timeout: 12) {
                    model.isPlaying && panel.screen == screen && panel.occlusionState.contains(.visible)
                        && (model.currentMotion?.sampledAt ?? 0) > warm
                }
                var last = try XCTUnwrap(model.currentMotion).sampledAt
                var samples: [MotionReadout] = []
                var subtitleChanges = 0
                let subtitles = model.$embeddedSubtitleText.dropFirst().sink { _ in subtitleChanges += 1 }
                defer { subtitles.cancel() }
                try await waitFor("eight full control windows on \(id)", timeout: 12) {
                    if let sample = model.currentMotion, sample.sampledAt > last, sample.interval >= 1 {
                        samples.append(sample)
                        last = sample.sampledAt
                    }
                    return samples.count == 8
                }
                let duration = samples.reduce(0) { $0 + $1.interval }
                func sum(_ count: (MotionReadout) -> Int) -> Int {
                    samples.reduce(0) { $0 + count($1) }
                }
                func rate(_ count: Int) -> String { String(format: "%.2f", Double(count) / duration) }
                let real = sum { $0.frames.presentedReal }
                let generated = sum { $0.frames.presentedSynth }
                let repeats = sum { $0.frames.presented - $0.frames.presentedReal - $0.frames.presentedSynth }
                let lastSample = try XCTUnwrap(samples.last)
                let hz = lastSample.screenHz
                func meanMS(_ measure: (MotionReadout) -> Double?) -> String {
                    let times = samples.compactMap(measure)
                    return times.isEmpty ? "N/A" : String(format: "%.3f", times.reduce(0, +) * 1000 / Double(times.count))
                }
                let gpu = meanMS { $0.frames.gpu.mean }
                let present = meanMS { $0.frames.submitToPresent.mean }
                XCTAssertEqual(model.showsHUD, overlays != "off")
                XCTAssertEqual(model.showingQueue, overlays == "queue")
                print("PLAYER \(id) hz=\(hz) seconds=\(duration) subtitleChanges=\(subtitleChanges) " +
                      "shownInputs=\(rate(real)) shownGenerated=\(rate(generated)) shownRepeats=\(rate(repeats)) " +
                      "metalFXFrames=\(sum { $0.frames.metalFX }) warpFrames=\(sum { $0.frames.warp }) " +
                      "missed=\(sum { $0.missed }) mpvDrops=\(sum { $0.mpvDrops }) " +
                      "expired=\(sum { $0.flow.expired }) zeroCount=\(sum { $0.frames.notPresented }) " +
                      "uploadBytes=\(sum { $0.timing.uploadBytes }) poolDrops=\(lastSample.timing.surfaceDrops.map(String.init) ?? "N/A") " +
                      "overlays=\(overlays) gpuMS=\(gpu) presentMS=\(present)")
                XCTAssertEqual(model.currentPicture?.input, PixelSize(3840, 2160), id)
                XCTAssertTrue(panel.screen == screen && panel.occlusionState.contains(.visible), id)
                XCTAssertEqual(lastSample.mode, .auto, id)
                XCTAssertTrue(model.subtitleTracks.isEmpty)
                XCTAssertEqual(subtitleChanges, 0, id)
                XCTAssertEqual(sum { $0.frames.failures }, 0, id)
                XCTAssertEqual(sum { $0.timing.uploadBytes }, 0, id)
                XCTAssertEqual(lastSample.timing.surfaceDrops, 0, id)
                if hz >= 60 { XCTAssertGreaterThan(Double(real) / duration, 54, id) }
                if hz >= 120 { XCTAssertGreaterThan(Double(generated) / duration, 50, id) }
            }
        }
    }
}
