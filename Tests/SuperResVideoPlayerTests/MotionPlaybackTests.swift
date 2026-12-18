import XCTest
import MetalKit
import SuperResCore
@testable import SuperResVideoPlayer

private final class InterruptedSurface: MTKView {
    var onAcquire: (() -> Void)?
    private(set) var acquired = false

    override var currentDrawable: CAMetalDrawable? {
        guard let drawable = super.currentDrawable else { return nil }
        acquired = true
        let action = onAcquire
        onAcquire = nil
        action?()
        return drawable
    }
}

private final class UnavailableSurface: MTKView {
    override var currentDrawable: CAMetalDrawable? { nil }
}

/// Keep only small scalar records, never textures, even when a test fails.
private final class MotionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var generated: [UInt64] = []
    private var errors = 0
    private var completed = 0

    func record(_ sample: Renderer.CompletedFrame) {
        lock.lock()
        defer { lock.unlock() }
        completed += 1
        if !sample.succeeded { errors += 1 }
        if sample.generated != nil && generated.count < 1000 { generated.append(sample.inputSerial) }
    }
    var snapshot: (ids: [UInt64], errors: Int, completed: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (generated, errors, completed)
    }
}

extension NetworkPlaybackTests {
    private func motionView(_ model: PlayerViewModel, _ log: MotionLog) throws -> (Renderer, MTKView) {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { log.record($0) })
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 960, height: 540), device: device)
        view.isPaused = true
        view.colorPixelFormat = PipelineFormat.drawable
        view.delegate = renderer
        return (renderer, view)
    }

    func testMotionAudioAndFrameInvalidationDuringDrawableAcquisition() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.imageMode = .off
        model.resolutionMode = .off
        model.motionMode = .auto
        let log = MotionLog()
        let (renderer, view) = try motionView(model, log)
        model.load(try MediaSource(network: base + "/clip.mp4"), remember: false)
        try await waitFor("first current frame") { model.isPlaying && model.mpv.latestFrame != nil }
        try await Task.sleep(for: .milliseconds(200))
        let generation = try XCTUnwrap(model.mpv.latestFrame).generation
        let surface = InterruptedSurface(frame: view.frame, device: view.device)
        surface.colorPixelFormat = PipelineFormat.drawable
        surface.isPaused = true
        surface.onAcquire = { model.seek(toSeconds: 2) }
        renderer.sync(with: model)
        renderer.draw(in: surface)
        XCTAssertTrue(surface.acquired)
        try await waitFor("new generation") {
            guard let frame = model.mpv.latestFrame else { return false }
            return frame.generation != generation
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(log.snapshot.completed, 0, "The invalidated frame must not be submitted")
        XCTAssertEqual(model.mpv.interpolationDelay, 0, accuracy: 0.002)
        renderer.sync(with: model)
        view.draw()
        try await waitFor("new frame is valid") { log.snapshot.completed > 0 }
    }

    func testMotionPauseWinsAgainstAnOldPlayingSnapshotWithAPrefetchedFrame() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/sixty.mp4"), remember: false)
        let player = model.mpv
        try await waitFor("running clock") { model.isPlaying && player.playbackTime > 0.3 }
        let epoch = player.renderSource.epoch
        func take(_ time: Double, playing: Bool) -> MPVPlayer.Frame? {
            player.frameForDisplay(forLoad: epoch, at: time, after: 0, rate: 1, playing: playing,
                                   acceptEarlyPair: false, displayHz: 60).frame
        }
        // A draw earlier than every retained input must hold the layer.
        // This is also the first tick after a prefetched color change.
        let beforeQueue = player.frameForDisplay(forLoad: epoch, at: CACurrentMediaTime() - 1,
                                                after: 0, rate: 1, playing: true,
                                                acceptEarlyPair: false, displayHz: 60)
        guard case .hold = beforeQueue else { return XCTFail("Do not clear before the first due frame") }
        var future: MPVPlayer.Frame?
        for _ in 0..<800 {
            let now = CACurrentMediaTime()
            _ = take(now, playing: true)
            if let next = player.latestFrame, next.hasTarget, next.timeSeconds - now > 0.006 {
                player.setPaused(true)
                future = next
                break
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        let next = try XCTUnwrap(future)
        let frozen = try XCTUnwrap(take(CACurrentMediaTime(), playing: false))
        XCTAssertLessThan(frozen.inputSerial, next.inputSerial)
        // A render that copied isPlaying before pause must not thaw the
        // hold, expose the future endpoint or reactivate the receiver.
        let after = next.timeSeconds + 0.025
        XCTAssertFalse(player.isCurrent(next, forLoad: epoch, playing: true))
        XCTAssertTrue(player.isCurrent(frozen, forLoad: epoch, playing: false))
        let estimator = OpticalFlowEstimator(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()))
        let feed = estimator.makeFeed(generation: frozen.generation,
                                      plan: .init(mode: .auto, nominalFPS: 60, displayHz: 120), rate: 1, load: 0)
        player.setInterpolationEnabled(true, receiver: feed, forLoad: epoch, generation: frozen.generation)
        XCTAssertEqual(take(after, playing: true)?.inputSerial, frozen.inputSerial)
        XCTAssertEqual(take(after, playing: false)?.inputSerial, frozen.inputSerial)
        XCTAssertEqual(player.interpolationDelay, 0)
        player.setPaused(false)
        XCTAssertTrue(player.isCurrent(next, forLoad: epoch, playing: true))
        XCTAssertGreaterThan(try XCTUnwrap(take(after, playing: true)).inputSerial, frozen.inputSerial)
        try await Task.sleep(for: .milliseconds(160))
        withExtendedLifetime(feed) {
            XCTAssertEqual(estimator.takeMeasurements().requests, 0)
            XCTAssertEqual(player.interpolationDelay, 0)
        }
    }

    func testMotionAudioCompensationExpiresWithTheDrawConsumer() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.imageMode = .off
        model.resolutionMode = .off
        model.motionMode = .auto
        let (renderer, view) = try motionView(model, MotionLog())
        model.load(try MediaSource(network: base + "/clip.mp4"), remember: false)
        try await waitFor("playing video") { model.isPlaying && model.mpv.latestFrame != nil }
        func feed() async throws {
            for _ in 0..<26 {
                renderer.sync(with: model)
                autoreleasepool { view.draw() }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(model.mpv.interpolationDelay, 1 / 24, accuracy: 0.002)
        }
        try await feed()
        // The video remains active while the display is occluded.
        let prior = try XCTUnwrap(model.mpv.latestFrame).inputSerial
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertGreaterThan(try XCTUnwrap(model.mpv.latestFrame).inputSerial, prior)
        XCTAssertEqual(model.mpv.interpolationDelay, 0, accuracy: 0.002)
        try await feed()
        let surface = UnavailableSurface(frame: view.frame, device: view.device)
        for _ in 0..<44 {
            renderer.sync(with: model)
            renderer.draw(in: surface)
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.mpv.interpolationDelay, 0, accuracy: 0.002)
        try await feed()
        model.motionMode = .off
        renderer.sync(with: model)
        try await waitFor("audio compensation removed without further drawing") {
            model.mpv.interpolationDelay == 0
        }
    }

    func testMotionHardCutNeverGeneratesBetweenActualRedAndBlueFrames() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.imageMode = .off
        model.resolutionMode = .off
        model.motionMode = .x2
        let log = MotionLog()
        let (renderer, view) = try motionView(model, log)
        model.load(try MediaSource(network: base + "/colors.mp4"), remember: false)
        try await waitFor("playing color cut") { model.isPlaying && model.mpv.latestFrame != nil }
        let until = CACurrentMediaTime() + 7
        var red: UInt64?, blue: UInt64?, previousReport: Double?
        var detected = 0
        while model.currentTime < 4.6 && CACurrentMediaTime() < until {
            if let frame = model.mpv.latestFrame, frame.inputSerial != red, blue == nil {
                let image = frame.pixelBuffer
                XCTAssertEqual(CVPixelBufferLockBaseAddress(image, .readOnly), 0)
                defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
                let p = base.assumingMemoryBound(to: UInt8.self)
                let rgba = CVPixelBufferGetPixelFormatType(image) == PipelineFormat.coreVideo
                if p[rgba ? 5 : 0] > 180 { blue = frame.inputSerial }
                else if p[rgba ? 1 : 2] > 180 { red = frame.inputSerial }
            }
            renderer.sync(with: model)
            autoreleasepool { view.draw() }
            if let sample = model.currentMotion, sample.sampledAt != previousReport {
                previousReport = sample.sampledAt
                detected += sample.flow.cuts
            }
            try await Task.sleep(for: .milliseconds(6))
        }
        let lastRed = try XCTUnwrap(red), firstBlue = try XCTUnwrap(blue)
        XCTAssertEqual(firstBlue, lastRed + 1)
        let result = log.snapshot
        XCTAssertEqual(result.errors, 0)
        XCTAssertEqual(detected, 1)
        XCTAssertFalse(result.ids.contains(firstBlue))
        XCTAssertTrue(result.ids.contains { $0 < firstBlue })
        XCTAssertTrue(result.ids.contains { $0 > firstBlue })
        print("CUT lastRed=\(lastRed) firstBlue=\(firstBlue) detected=\(detected) generatedAcrossCut=\(result.ids.contains(firstBlue))")
    }

    func testMotionFractionalRateSeekPauseAndRefreshTransitions() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.imageMode = .off
        model.resolutionMode = .off
        model.motionMode = .fps60
        let log = MotionLog()
        let (renderer, view) = try motionView(model, log)
        renderer.setDisplay(DisplayGeometry(maximumFPS: 120))
        model.load(try MediaSource(network: base + "/clip.mp4"), remember: false)
        try await waitFor("playing 24 fps") { model.isPlaying && model.mpv.latestFrame != nil }
        let initial = try XCTUnwrap(model.mpv.latestFrame)
        func draw(for seconds: Double) async throws {
            let end = CACurrentMediaTime() + seconds
            while CACurrentMediaTime() < end {
                renderer.sync(with: model)
                autoreleasepool { view.draw() }
                try await Task.sleep(for: .milliseconds(6))
            }
        }
        try await draw(for: 2.35)
        let timing = try XCTUnwrap(model.currentMotion)
        XCTAssertEqual(timing.plan.targetFPS, 60, accuracy: 0.01)
        XCTAssertEqual(timing.frames.metalFX, 0)
        XCTAssertGreaterThan(timing.frames.warp, 28)
        XCTAssertGreaterThan(log.snapshot.ids.count, Set(log.snapshot.ids).count)
        XCTAssertEqual(model.mpv.interpolationDelay, 1 / 24, accuracy: 0.003)
        XCTAssertEqual(model.mpv.latestFrame?.generation, initial.generation)
        model.togglePlayPause()
        try await waitFor("pause") { model.playbackState == .paused }
        try await draw(for: 0.2)
        let paused = log.snapshot.ids.count
        model.seek(toSeconds: 1.0)
        try await waitFor("new paused input") {
            guard let frame = model.mpv.latestFrame else { return false }
            return model.playbackState == .paused && frame.generation != initial.generation
        }
        try await draw(for: 0.15)
        XCTAssertEqual(log.snapshot.ids.count, paused)
        XCTAssertEqual(model.mpv.interpolationDelay, 0, accuracy: 0.002)
        let epoch = model.mpv.latestFrame?.generation
        model.setPlaybackRate(2)
        model.motionMode = .auto
        renderer.setDisplay(DisplayGeometry(maximumFPS: 48))
        model.togglePlayPause()
        try await waitFor("resume") { model.isPlaying }
        try await draw(for: 1.2)
        let sourceOnly = try XCTUnwrap(model.currentMotion)
        XCTAssertFalse(sourceOnly.plan.enabled)
        XCTAssertEqual(sourceOnly.flow.requests, 0)
        XCTAssertEqual(log.snapshot.ids.count, paused)
        XCTAssertEqual(model.mpv.interpolationDelay, 0, accuracy: 0.002)
        renderer.setDisplay(DisplayGeometry(maximumFPS: 120))
        try await draw(for: 1.45)
        let faster = try XCTUnwrap(model.currentMotion)
        XCTAssertEqual(faster.plan.targetFPS, 96, accuracy: 0.01)
        XCTAssertGreaterThan(log.snapshot.ids.count, paused)
        XCTAssertEqual(model.mpv.interpolationDelay, 1 / 24, accuracy: 0.003)
        XCTAssertEqual(model.mpv.latestFrame?.generation, epoch)
        XCTAssertLessThan(abs(try XCTUnwrap(model.metrics.avSync)), 0.1)
        XCTAssertEqual(log.snapshot.errors, 0)
        print("CADENCE 24→60 warp=\(timing.frames.warp) faster=\(faster.plan.targetFPS) avMs=\((model.metrics.avSync ?? 0)*1000)")
    }
}
