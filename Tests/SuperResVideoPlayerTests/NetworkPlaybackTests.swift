import XCTest
import CoreVideo
import MetalKit
import SuperResCore
@testable import SuperResVideoPlayer

@MainActor
final class NetworkPlaybackTests: XCTestCase {
    private func testModel() throws -> PlayerViewModel {
        let suite = "srv-test-\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        return PlayerViewModel(store: store)
    }

    private func server() throws -> String {
        guard let server = ProcessInfo.processInfo.environment["SRV_TEST_HTTP"],
              server.hasPrefix("http://127.0.0.1:") else { throw XCTSkip("Run python3 script/test-network.py") }
        return server
    }

    private func waitFor(_ description: String, timeout: Double = 5,
                         _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for \(description)")
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testDirectFormatsReachPixelBufferAndAudio() async throws {
        let base = try server()
        let player = MPVPlayer()
        defer { player.shutdown() }
        var error: String?
        var audio = false
        player.onError = { error = $0 }
        player.onTracksChanged = { audio = $0.contains { $0.kind == .audio && $0.isSelected } }
        for path in ["encoded%20name%2Fx?x=1+2&x=%2F%26%25&sig=a==", "clip.mkv", "clip.webm", "master.m3u8"] {
            audio = false
            player.load(try MediaSource(network: "\(base)/\(path)"))
            XCTAssertNil(player.latestFrame)
            try await waitFor(path) { (player.latestFrame != nil && player.playbackTime > 0.1 && audio) || error != nil }
            XCTAssertNil(error)
            let frame = try XCTUnwrap(player.latestFrame)
            XCTAssertEqual(CVPixelBufferGetWidth(frame.pixelBuffer), path.hasSuffix("webm") ? 320 : 640)
            XCTAssertTrue(audio)
        }
    }

    func testReplaceStalledSourceAndRejectLateEvents() async throws {
        let base = try server()
        let player = MPVPlayer()
        defer { player.shutdown() }
        var errors = [String]()
        player.onError = { errors.append($0) }
        player.load(try MediaSource(network: base + "/stall"))
        try await Task.sleep(nanoseconds: 150_000_000)
        for _ in 0..<8 {
            player.load(try MediaSource(network: base + "/missing"))
        }
        player.load(try MediaSource(network: base + "/clip.webm"))
        try await waitFor("replacement frame", timeout: 3) { player.playbackTime > 0.25 }
        XCTAssertEqual(CVPixelBufferGetWidth(try XCTUnwrap(player.latestFrame).pixelBuffer), 320)
        XCTAssertTrue(errors.isEmpty)
        player.stop()
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertNil(player.latestFrame)
        XCTAssertEqual(player.playbackTime, 0)
    }

    func testDirectPlaybackCapabilitiesSeekPauseAndTrackChanges() async throws {
        let base = try server()
        let model = try testModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/clip.mp4"))
        try await waitFor("loaded tracks") { model.canSeek && model.audioTracks.count == 2 && model.currentTime > 0.1 }
        XCTAssertTrue(model.canPlayPause)
        XCTAssertFalse(model.canProcessLocalFile)
        XCTAssertFalse(model.subtitleTracks.isEmpty)
        model.selectAudioTrack(2)
        model.selectSubtitleTrack(0)
        try await waitFor("audio switch") { model.audioTracks.last?.isSelected == true }
        model.togglePlayPause()
        try await waitFor("pause") { !model.isPlaying }
        model.seek(toSeconds: 6)
        try await waitFor("seek while paused") { abs(model.mpv.playbackTime - 6) < 0.2 && model.mpv.latestFrame != nil }
        model.setPlaybackRate(1.5)
        model.togglePlayPause()
        try await waitFor("resumed clock") { model.currentTime > 6.4 && model.isPlaying }
        let local = try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"])
        model.load(url: URL(fileURLWithPath: local))
        try await waitFor("local frame") { model.canProcessLocalFile && model.mpv.latestFrame != nil }
        XCTAssertNil(model.playbackErrorMessage)
        model.closeMedia()
        XCTAssertFalse(model.canPlayPause)
        XCTAssertNil(model.mediaSource)
        XCTAssertTrue(model.audioTracks.isEmpty)
    }

    func testUntrustedTLSIsRejectedAndDASHIsPlayedOrExplained() async throws {
        let base = try server()
        let tls = try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_TLS"])
        let player = MPVPlayer()
        defer { player.shutdown() }
        var error: String?
        player.onError = { error = $0 }
        player.load(try MediaSource(network: tls + "/clip.mp4?secret=do_not_log"))
        try await waitFor("untrusted certificate rejection") { error != nil || player.latestFrame != nil }
        XCTAssertNil(player.latestFrame)
        XCTAssertFalse(try XCTUnwrap(error).contains("do_not_log"))
        error = nil
        player.load(try MediaSource(network: base + "/master.mpd"))
        try await waitFor("MPD result") { error != nil || player.latestFrame != nil }
        if let error {
            XCTAssertTrue(error.contains("DASH"), "The user must be told when DASH is unavailable")
            print("DASH fixture rejected by current build")
        } else {
            XCTAssertEqual(CVPixelBufferGetWidth(try XCTUnwrap(player.latestFrame).pixelBuffer), 640)
            print("DASH fixture produced video")
        }
    }

    func testNetworkRendererProcessesEnhancedAndInterpolatedFrames() async throws {
        let base = try server()
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let model = try testModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.imageEnhancementEnabled = true
        model.enhancementEngine = .neural
        model.enhancementStrength = 0.6
        model.superResolutionEnabled = true
        model.upscaleFactor = 1.5
        model.frameInterpolationMultiplier = 2
        let renderer = Renderer(device: device, playerViewModel: model)
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 960, height: 540), device: device)
        view.isPaused = true
        view.colorPixelFormat = PipelineFormat.drawable
        model.load(try MediaSource(network: base + "/clip.mp4"))
        try await waitFor("first frame") { model.mpv.latestFrame != nil }
        var samples: [String] = []
        var delays = [Double]()
        for _ in 0..<440 {
            renderer.sync(with: model)
            renderer.draw(in: view)
            try await Task.sleep(nanoseconds: 8_000_000)
            if let stats = model.pipelineStatus, stats != samples.last {
                print("Loopback render · \(stats)")
                samples.append(stats)
            }
            if model.currentTime > 1 { delays.append(model.mpv.interpolationDelay) }
        }
        XCTAssertTrue(samples.contains {
            $0.contains("960×540") && $0.contains("Neural") &&
            $0.range(of: #"\+ [1-9]\d* synth"#, options: .regularExpression) != nil
        }, model.pipelineStatus ?? "No renderer output")
        XCTAssertEqual(try XCTUnwrap(delays.max()), 1.0 / 24.0, accuracy: 0.005)
        XCTAssertEqual(try XCTUnwrap(delays.min()), 1.0 / 24.0, accuracy: 0.005)
    }

    func testHeadersAreScopedToOneLoad() async throws {
        let server = try server()
        let player = MPVPlayer()
        defer { player.shutdown() }
        var error: String?
        player.onError = { error = $0 }
        let headers = try HTTPHeaders(userAgent: "Player/1", custom: "X-Test: a,b")
        player.load(try MediaSource(network: server + "/protected"), headers: headers)
        try await waitFor("custom headers") { error != nil || player.latestFrame != nil }
        XCTAssertNil(error)
        player.load(try MediaSource(network: server + "/private"))
        try await waitFor("clean headers") { error != nil || player.latestFrame != nil }
        XCTAssertNil(error)
    }

    func testSeparateAudioURLAndWebsiteResolutionPipeline() async throws {
        let base = try server()
        let model = try testModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        guard let path = YTDLPService.locate(customPath: "") else { throw XCTSkip("Requires optional yt-dlp") }
        let website = try MediaSource(network: base + "/page.html", mode: .website)
        model.load(website)
        XCTAssertTrue(model.showingOpenURL, "An external tool must not run silently")
        model.showingOpenURL = false
        model.load(website, extractor: path)
        XCTAssertTrue(model.isResolving)
        try await waitFor("resolved website", timeout: 15) { model.mpv.latestFrame != nil || model.playbackErrorMessage != nil }
        XCTAssertNil(model.playbackErrorMessage)
        XCTAssertEqual(model.mediaSource?.originalURL, website.originalURL)
        XCTAssertEqual(model.recent.first?.source.kind, .websiteURL)
        XCTAssertTrue(model.audioTracks.contains { $0.isSelected })
        XCTAssertTrue(model.videoTitle.contains("Loopback"))
        model.load(try MediaSource(network: base + "/stall", mode: .website), extractor: path)
        try await Task.sleep(nanoseconds: 200_000_000)
        model.load(try MediaSource(network: base + "/clip.webm"))
        try await waitFor("source after cancelling resolver") { model.mpv.playbackTime > 0.3 }
        XCTAssertNil(model.playbackErrorMessage)
        XCTAssertFalse(model.isResolving)
        XCTAssertEqual(CVPixelBufferGetWidth(try XCTUnwrap(model.mpv.latestFrame).pixelBuffer), 320)
    }

    func testMPVAttachesSeparateAudioAndDropsItOnReplacement() async throws {
        let base = try server()
        let player = MPVPlayer()
        defer { player.shutdown() }
        let video = try MediaSource(network: base + "/video.mp4")
        let audio = try MediaSource(network: base + "/audio.m4a?name=a,b%2Fc")
        var hasAudio = false
        var error: String?
        player.onError = { error = $0 }
        player.onTracksChanged = { hasAudio = $0.contains { $0.kind == .audio && $0.isSelected } }
        player.load(video, audio: audio)
        try await waitFor("audio and video") { (hasAudio && player.latestFrame != nil) || error != nil }
        XCTAssertNil(error)
        XCTAssertTrue(hasAudio)
        player.load(video)
        try await waitFor("video without old audio") { player.latestFrame != nil && !hasAudio }
        XCTAssertNil(error)
    }
}
