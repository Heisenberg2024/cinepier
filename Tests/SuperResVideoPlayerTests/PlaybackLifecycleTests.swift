import MetalKit
import SuperResCore
import XCTest
@testable import SuperResVideoPlayer

extension NetworkPlaybackTests {
    /// End a seek with a replacement, cancel an in-flight network open,
    /// then close immediately after encoding. No final draw or deinit may
    /// be needed to free the replaced images or silence stale callbacks.
    func testRepeatedCloseWhileSwitchingSDRHDRAndPendingRequests() async throws {
        let base = try server()
        let sample = try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"])
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let frames = GPUFrames()
        weak var releasedRenderer: Renderer?
        weak var releasedPlayer: MPVPlayer?
        weak var releasedModel: PlayerViewModel?
        do {
            let model = try makeModel()
            releasedModel = model
            releasedPlayer = model.mpv
            defer { model.closeMedia(); model.mpv.shutdown() }
            let renderer = Renderer(device: device, playerViewModel: model, observeFrame: { frames.record($0) })
            releasedRenderer = renderer
            renderer.setDisplay(DisplayGeometry(maximumFPS: 120))
            let view = MTKView(frame: NSRect(x: 0, y: 0, width: 960, height: 540), device: device)
            view.isPaused = true
            view.colorPixelFormat = PipelineFormat.drawable
            view.delegate = renderer
            defer { view.delegate = nil }
            let file = try MediaSource(file: URL(fileURLWithPath: sample))
            let stream = try MediaSource(network: base + "/sixty.mp4")
            let slow = try MediaSource(network: base + "/stall")
            let pq = try MediaSource(network: base + "/pq.mp4")
            model.privatePlayback = true
            model.selectPreset(.auto)
            for round in 0..<4 {
                let first = round.isMultiple(of: 2) ? stream : file
                let active = frames.snapshot
                model.load(first, remember: false)
                try await waitForMotion("source and completed AI frames", timeout: 8, draw: {
                    renderer.sync(with: model)
                    view.draw()
                }) {
                    let sample = frames.snapshot
                    return model.canSeek && model.isPlaying && sample.warp + sample.metalFX > active.warp + active.metalFX + 2
                }
                let firstFreed = { [weak image = model.mpv.latestFrame?.pixelBuffer] in image == nil }
                XCTAssertFalse(firstFreed())
                model.seek(toSeconds: 2)
                model.load(pq, remember: false, startPaused: true)
                renderer.sync(with: model)
                try await waitFor("seek superseded by paused HDR") {
                    firstFreed() && model.playbackState == .paused && model.mpv.latestFrame?.color?.isHDR == true
                }
                let hdrFreed = { [weak image = model.mpv.latestFrame?.pixelBuffer] in image == nil }
                renderer.sync(with: model)
                view.draw()
                model.load(slow, remember: false)
                renderer.sync(with: model)
                try await Task.sleep(for: .milliseconds(80))
                model.closeMedia()
                renderer.sync(with: model)
                // Reuse the same media ID so guarding only by UUID is insufficient.
                model.load(first, remember: false, startPaused: true)
                try await waitFor("paused SDR on the original item") {
                    hdrFreed() && model.playbackState == .paused && model.mpv.latestFrame?.color?.isHDR == false
                }
                renderer.sync(with: model)
                view.draw()
                let pausedFreed = { [weak image = model.mpv.latestFrame?.pixelBuffer] in image == nil }
                XCTAssertFalse(pausedFreed())
                model.closeMedia()
                renderer.sync(with: model)
                try await waitFor("release after close") { pausedFreed() }
                try await Task.sleep(for: .milliseconds(120))
                XCTAssertNil(model.mediaSource)
                XCTAssertEqual(model.playbackState, .idle)
                XCTAssertNil(model.currentMotion)
                XCTAssertNil(model.currentPicture)
                XCTAssertNil(model.playbackErrorMessage)
                XCTAssertNil(model.mpv.latestFrame)
                XCTAssertEqual(model.mpv.interpolationDelay, 0)
                XCTAssertEqual(frames.snapshot.errors, 0)
                print("RETIRE cycle=\(round) released=true metal=\(device.currentAllocatedSize)")
            }
        }
        try await waitFor("renderer, player and view model released after shutdown") {
            releasedRenderer == nil && releasedPlayer == nil && releasedModel == nil
        }
    }
}
