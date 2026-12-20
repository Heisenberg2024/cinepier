import XCTest
import Combine
import CoreVideo
import MetalKit
import CinePierCore
@testable import CinePier

@MainActor
final class NetworkPlaybackTests: XCTestCase {
    func makeModel() throws -> PlayerViewModel {
        let suite = "srv-test-\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        return PlayerViewModel(store: store)
    }

    func server() throws -> String {
        guard let server = ProcessInfo.processInfo.environment["SRV_TEST_HTTP"],
              server.hasPrefix("http://127.0.0.1:") else { throw XCTSkip("Run python3 script/test-network.py") }
        return server
    }

    @nonobjc func waitFor(_ description: String, timeout: Double = 5,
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

    func testPlaybackClockCoalescesProgressButKeepsExactMediaTime() {
        let clock = PlaybackClock()
        var changes = 0
        let token = clock.objectWillChange.sink { changes += 1 }
        defer { token.cancel() }
        for frame in 1...60 {
            let seconds = Double(frame) / 60
            clock.receive(seconds, immediate: false, now: seconds)
            XCTAssertEqual(clock.currentTime, seconds)
        }
        XCTAssertTrue((10...14).contains(changes))
        let count = changes
        clock.receive(1.01, immediate: false, now: 1.01)
        XCTAssertEqual(changes, count)
        XCTAssertEqual(clock.currentTime, 1.01)
        // Generated/translated cues and paused positions must update now.
        clock.receive(1.02, immediate: true, now: 1.02)
        clock.receive(1.01, immediate: false, now: 1.03)
        clock.receive(1.94, immediate: false, now: 1.04)
        clock.receive(2.01, immediate: false, now: 1.05)
        XCTAssertEqual(changes, count + 4)
        clock.receive(2.02, immediate: false, now: 1.06)
        XCTAssertEqual(changes, count + 4)
        // A paused or scrubbed position may equal the last unannounced tick.
        clock.currentTime = 2.02
        clock.currentTime = 2.02
        clock.currentTime = .nan
        XCTAssertEqual(clock.currentTime, 2.02)
        XCTAssertEqual(changes, count + 5)
    }

    func testSubtitleAfterSupersededPausedSeekWithQueuedCallbacks() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/clip.mp4"), remember: false)
        try await waitFor("active text cue") {
            model.canSeek && model.isPlaying && model.embeddedSubtitleText.contains("Overlay test")
        }
        let track = try XCTUnwrap(model.subtitleTracks.first?.id)
        model.togglePlayPause()
        try await waitFor("paused before subtitle seeks") { model.playbackState == .paused }
        func inGap() -> Bool {
            model.playbackState == .paused && abs(model.mpv.playbackTime - 6) < 0.2
                && model.mpv.latestFrame != nil && model.embeddedSubtitleText.isEmpty
        }
        model.seek(toSeconds: 6)
        try await waitFor("initial gap", inGap)
        var text: [String] = []
        let token = model.$embeddedSubtitleText.dropFirst().sink { if !$0.isEmpty { text.append($0) } }
        defer { token.cancel() }
        // Hold the UI delivery queue for one seek, as during menu tracking.
        // Let mpv reach the cue, then supersede it before draining the queue.
        func scrubWhileTracking() {
            model.seek(toSeconds: 1)
            let limit = ProcessInfo.processInfo.systemUptime + 2
            while abs(model.mpv.playbackTime - 1) > 0.2 && ProcessInfo.processInfo.systemUptime < limit {
                Thread.sleep(forTimeInterval: 0.005)
            }
            XCTAssertEqual(model.mpv.playbackTime, 1, accuracy: 0.2)
            Thread.sleep(forTimeInterval: 0.08)
            model.seek(toSeconds: 6)
        }
        scrubWhileTracking()
        try await waitFor("last seek wins", inGap)
        XCTAssertEqual(text, [])
        model.selectSubtitleTrack(0)
        model.seek(toSeconds: 2)
        model.selectSubtitleTrack(track)
        try await waitFor("paused cue after reselect") {
            model.playbackState == .paused && model.currentSubtitleTrackID == track
                && model.subtitleText(at: model.currentTime)?.contains("Overlay test") == true
        }
        model.seek(toSeconds: 3)
        try await waitFor("same cue after a seek in its interval") {
            model.playbackState == .paused && abs(model.mpv.playbackTime - 3) < 0.2
                && model.subtitleText(at: model.currentTime)?.contains("Overlay test") == true
        }
    }

    func testRepeatedSubtitleRefreshPublishesOnlyChangedText() throws {
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        var updates: [String] = []
        let token = model.$embeddedSubtitleText.dropFirst().sink { updates.append($0) }
        defer { token.cancel() }
        let deliver = try XCTUnwrap(model.mpv.onSubtitleTextChanged)
        for text in ["", "第一行", "第二行", "", "第一行"] {
            for _ in 0..<60 { deliver(text) }
            XCTAssertEqual(model.embeddedSubtitleText, text)
        }
        XCTAssertEqual(updates.count, 4)
        XCTAssertEqual(Array(updates.prefix(4)), ["第一行", "第二行", "", "第一行"])
    }

    func testDirectFormatsReachPixelBufferAndAudio() async throws {
        let base = try server()
        let player = MPVPlayer()
        defer { player.shutdown() }
        var error: String?
        var audio = false
        player.onError = { error = $0.message }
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
        player.onError = { errors.append($0.message) }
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
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/clip.mp4"))
        try await waitFor("loaded tracks") { model.canSeek && model.audioTracks.count == 2 && model.currentTime > 0.1 }
        XCTAssertTrue(model.canPlayPause)
        XCTAssertFalse(model.canProcessLocalFile)
        XCTAssertFalse(model.subtitleTracks.isEmpty)
        model.generateSubtitles()
        XCTAssertFalse(model.isGeneratingSubtitles)
        XCTAssertFalse(model.localOnlyReason.isEmpty)
        model.volume = 33
        model.toggleMute()
        try await waitFor("mpv gain and mute") {
            let options = model.mpv.effectiveControls
            return options.volume == 33 && options.muted == true
        }
        model.adjustVolume(by: 7)
        try await waitFor("mpv gain and unmute") {
            let options = model.mpv.effectiveControls
            return options.volume == 40 && options.muted == false
        }
        let subtitle = try XCTUnwrap(model.subtitleTracks.first?.id)
        model.selectAudioTrack(2)
        model.selectSubtitleTrack(0)
        try await waitFor("audio switch and subtitle off") {
            model.audioTracks.last?.isSelected == true && model.subtitleTracks.first?.isSelected == false
        }
        model.selectSubtitleTrack(subtitle)
        try await waitFor("network subtitles visible") {
            model.subtitleTracks.first?.isSelected == true && model.embeddedSubtitleText.contains("Overlay test")
        }
        model.togglePlayPause()
        try await waitFor("pause") { !model.isPlaying }
        model.seek(toSeconds: 6)
        try await waitFor("seek while paused") { abs(model.mpv.playbackTime - 6) < 0.2 && model.mpv.latestFrame != nil }
        try await waitFor("text cleared in the gap after a paused seek") {
            model.embeddedSubtitleText.isEmpty && model.subtitleText(at: model.currentTime) == nil
        }
        model.setPlaybackRate(1.5)
        model.togglePlayPause()
        try await waitFor("resumed clock at selected rate") {
            model.currentTime > 6.4 && model.isPlaying && model.mpv.effectiveControls.rate == 1.5
        }
        let local = try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"])
        model.load(url: URL(fileURLWithPath: local))
        try await waitFor("local frame") { model.canProcessLocalFile && model.mpv.latestFrame != nil }
        let localControls = model.mpv.effectiveControls
        XCTAssertEqual(localControls.volume, model.volume)
        XCTAssertEqual(localControls.muted, model.isMuted)
        XCTAssertEqual(localControls.rate, model.playbackRate)
        XCTAssertNil(model.playbackErrorMessage)
        model.closeMedia()
        XCTAssertFalse(model.canPlayPause)
        XCTAssertNil(model.mediaSource)
        XCTAssertTrue(model.audioTracks.isEmpty)
    }

    func testDefaultTLSRootsDoNotRequireHomebrew() {
        let player = MPVPlayer()
        defer { player.shutdown() }
        let options = player.tlsConfiguration
        XCTAssertTrue(options.verifiesPeer)
        XCTAssertEqual(options.caFile, "/etc/ssl/cert.pem")
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: "/etc/ssl/cert.pem"))
    }

    func testUntrustedTLSIsRejectedAndDASHIsPlayedOrExplained() async throws {
        let base = try server()
        let tls = try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_TLS"])
        let player = MPVPlayer()
        defer { player.shutdown() }
        var error: String?
        player.onError = { error = $0.message }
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
        let model = try makeModel()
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
        view.delegate = renderer
        view.colorPixelFormat = PipelineFormat.drawable
        model.load(try MediaSource(network: base + "/clip.mp4"))
        try await waitFor("first frame") { model.mpv.latestFrame != nil }
        var samples: [String] = []
        var delays = [Double]()
        for _ in 0..<440 {
            renderer.sync(with: model)
            view.draw()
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
        player.onError = { error = $0.message }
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
        let model = try makeModel()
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
        player.onError = { error = $0.message }
        player.onTracksChanged = { hasAudio = $0.contains { $0.kind == .audio && $0.isSelected } }
        player.load(video, audio: audio)
        try await waitFor("audio and video") { (hasAudio && player.latestFrame != nil) || error != nil }
        XCTAssertNil(error)
        XCTAssertTrue(hasAudio)
        player.load(video)
        try await waitFor("video without old audio") { player.latestFrame != nil && !hasAudio }
        XCTAssertNil(error)
    }

    func testRetryLimitAndRecoveryAfterHTTPInterruption() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        var config = NetworkConfiguration()
        config.retryCount = 1
        config.timeoutSeconds = 3
        model.load(try MediaSource(network: base + "/once?item=403&name=certificate-expired"), network: config)
        try await waitFor("reconnect") { model.playbackState == .reconnecting }
        try await waitFor("recovered video", timeout: 7) { model.playbackState == .playing && model.mpv.latestFrame != nil }
        XCTAssertEqual(model.retryAttempt, 1)
        try await waitFor("network stats") { model.metrics.bufferSeconds != nil }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(model.metrics.totalBytes), try XCTUnwrap(model.metrics.forwardBytes))
        print("Measured media stats · \(model.metrics)")
        model.load(try MediaSource(network: base + "/offline"), network: config)
        try await waitFor("finite failures", timeout: 9) { model.playbackState == .failed }
        XCTAssertEqual(model.retryAttempt, 1)
        XCTAssertNotNil(model.playbackErrorMessage)
        model.load(try MediaSource(network: base + "/offline"), network: config)
        try await waitFor("retry pending") { model.playbackState == .reconnecting }
        model.closeMedia()
        try await Task.sleep(nanoseconds: 1_400_000_000)
        XCTAssertEqual(model.playbackState, .idle)
        XCTAssertNil(model.mpv.latestFrame)
    }

    func testLiveHLSRefreshesTheManifestAndReturnsToSeekableVOD() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/live.m3u8", mode: .live), remember: false)
        try await waitFor("live HLS with audio", timeout: 10) {
            model.isPlaying && model.mpv.latestFrame != nil && model.audioTracks.contains { $0.isSelected }
        }
        let first = model.mpv.playbackTime
        let generation = try XCTUnwrap(model.mpv.latestFrame?.generation)
        try await waitFor("beyond the initial three HLS segments", timeout: 10) {
            model.mpv.playbackTime - first > 3.25 && model.isPlaying
        }
        XCTAssertTrue(model.isLive)
        var latency = NetworkConfiguration()
        latency.mode = .lowLatency
        XCTAssertEqual(model.activeCache, latency.effective(live: true))
        XCTAssertEqual(model.duration, 0)
        XCTAssertFalse(model.canSeek)
        XCTAssertEqual(model.retryAttempt, 0)
        XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
        model.load(try MediaSource(network: base + "/master.m3u8"), remember: false)
        try await waitFor("switch to seekable HLS VOD", timeout: 8) {
            model.canSeek && model.duration > 10 && model.mpv.latestFrame != nil
        }
        XCTAssertFalse(model.isLive)
        var vod = NetworkConfiguration()
        vod.mode = .balanced
        XCTAssertEqual(model.activeCache, vod.effective(live: false))
        XCTAssertNotEqual(model.mpv.latestFrame?.generation, generation)
    }

    func testLiveWithoutDurationPausesWithoutSeekingAndSwitchesCleanly() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/live.ts", mode: .live))
        try await waitFor("live delivery", timeout: 9) { model.mpv.latestFrame != nil && model.isPlaying }
        XCTAssertEqual(model.duration, 0)
        XCTAssertFalse(model.canSeek)
        XCTAssertTrue(model.canPlayPause)
        XCTAssertFalse(model.canProcessLocalFile)
        model.togglePlayPause()
        try await waitFor("paused live") { model.playbackState == .paused }
        model.seek(toSeconds: 999)
        XCTAssertLessThan(model.currentTime, 20)
        model.togglePlayPause()
        try await waitFor("playing live") { model.playbackState == .playing }
        model.load(try MediaSource(network: base + "/clip.mp4"))
        try await waitFor("seekable VOD") { model.canSeek }
        XCTAssertFalse(model.isLive)
    }

    func testBufferingReleasesWithoutOverridingManualPause() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/starve.mp4"))
        try await waitFor("initial playback") { model.isPlaying && model.currentTime > 0.25 }
        try await waitFor("cache starvation", timeout: 6) { model.playbackState == .buffering }
        XCTAssertTrue(model.wantsPlayback)
        model.togglePlayPause()
        try await waitFor("manual pause") { model.playbackState == .paused }
        try await waitFor("refilled buffer", timeout: 7) { (model.metrics.bufferSeconds ?? 0) > 5 }
        XCTAssertEqual(model.playbackState, .paused)
        model.togglePlayPause()
        try await waitFor("play after refill") { model.isPlaying && model.currentTime > 3 }
    }

    func testInterruptedVODRestoresPositionAndCanFinishAndReplay() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/interrupt.mp4"))
        try await waitFor("video before interruption") { model.isPlaying && model.currentTime > 0.5 }
        try await waitFor("interrupted transfer", timeout: 9) { model.playbackState == .reconnecting }
        let stoppedAt = model.currentTime
        try await waitFor("resume on fresh request", timeout: 8) { model.isPlaying && model.currentTime > 0.01 }
        XCTAssertGreaterThan(model.currentTime, stoppedAt - 0.25)
        model.seek(toSeconds: model.duration - 0.6)
        try await waitFor("natural end") { model.playbackState == .finished }
        model.togglePlayPause()
        try await waitFor("replay") { model.isPlaying && model.currentTime > 0.1 && model.currentTime < 2 }
    }

    func testResumeAndPrivatePlaybackUseOnlyOriginalSource() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let clip = try MediaSource(network: base + "/clip.mp4")
        model.load(clip)
        try await waitFor("seekable movie") { model.canSeek }
        model.seek(toSeconds: 6)
        try await waitFor("seek confirmed") { model.isPlaying && model.mpv.playbackTime > 6 }
        model.closeMedia()
        model.load(clip)
        try await waitFor("resumed from history") { model.isPlaying && model.mpv.playbackTime >= 6 }
        XCTAssertLessThan(model.currentTime, 7)
        model.closeMedia()
        model.privatePlayback = true
        model.load(clip)
        try await waitFor("private playback starts fresh") { model.isPlaying && model.currentTime > 0 }
        XCTAssertLessThan(model.currentTime, 1)
        model.clearHistory()
        model.closeMedia()
        XCTAssertTrue(model.recent.isEmpty)
    }

    func testWebsiteRefreshesExpiredPlaybackLink() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tool = directory.appendingPathComponent("yt-dlp")
        let page = try MediaSource(network: base + "/page.html", mode: .website)
        // Read the fixture's loopback URL from stdin. No request strings enter shell syntax.
        let script = #"""
        #!/bin/sh
        IFS= read -r url
        file=expired
        if test -e "$0.seen"; then file=clip; fi
        touch "$0.seen"
        printf '{"title":"Fresh","url":"%s/%s.mp4?temporary=secret","height":720}' "${url%/*}" "$file"
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        model.load(page, extractor: tool)
        try await waitFor("renewed media", timeout: 9) { model.isPlaying && model.mpv.latestFrame != nil }
        XCTAssertEqual(model.retryAttempt, 1)
        XCTAssertEqual(model.recent.map(\.id), [page.originalURL.absoluteString])
        XCTAssertEqual(model.qualities, [.auto, .height(720), .best])
        model.togglePlayPause()
        model.retryPlayback(quality: .height(720))
        try await waitFor("paused after quality change") { model.playbackState == .paused }
        XCTAssertEqual(model.quality, .height(720))
    }

    func testWebsiteSwitchesToSeparateAudioWithProtectedHeadersWhilePaused() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tool = directory.appendingPathComponent("yt-dlp")
        let page = try MediaSource(network: base + "/page.html", mode: .website)
        let response = """
        {"title":"Two qualities","http_headers":{"User-Agent":"Fixture/1","Referer":"\(base)/"},
         "formats":[{"url":"\(base)/low.mp4","height":480,"acodec":"aac"},
                    {"url":"\(base)/video-track?sig=one%2Ftwo&v=0&v=1","height":720,"acodec":"none"},
                    {"url":"\(base)/audio-track?sig=one%2Ftwo&v=0&v=1","vcodec":"none","acodec":"aac"}]}
        """
        // Use a static helper. Only the JSON file contains test URLs.
        try response.write(to: tool.appendingPathExtension("json"), atomically: true, encoding: .utf8)
        try "#!/bin/sh\n/bin/cat \"$0.json\"\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        model.load(page, extractor: tool, quality: .height(720), startPaused: true)
        try await waitFor("initial paused frame") { model.playbackState == .paused && model.mpv.latestFrame != nil }
        try checkSeekPixels(try XCTUnwrap(model.mpv.latestFrame).pixelBuffer, blue: false, "Expected a red first frame")
        model.retryPlayback(quality: .height(480))
        try await waitFor("paused muxed quality") { model.playbackState == .paused && model.mpv.latestFrame != nil }
        model.togglePlayPause()
        try await waitFor("muxed quality") { model.canSeek && model.currentTime > 0.25 && model.mpv.latestFrame != nil }
        XCTAssertEqual(CVPixelBufferGetHeight(try XCTUnwrap(model.mpv.latestFrame).pixelBuffer), 480)
        XCTAssertEqual(model.qualities, [.auto, .height(480), .height(720), .best])
        model.togglePlayPause()
        model.seek(toSeconds: 5.5)
        try await waitFor("paused position") { model.playbackState == .paused && abs(model.currentTime - 5.5) < 0.1 }
        model.retryPlayback(quality: .best)
        try await waitFor("selected separate audio and restored paused position", timeout: 10) {
            (model.playbackState == .paused && model.mpv.latestFrame != nil && abs(model.mpv.playbackTime - 5.5) < 0.1)
                || model.playbackErrorMessage != nil
        }
        XCTAssertNil(model.playbackErrorMessage)
        XCTAssertEqual(model.retryAttempt, 0)
        let image = try XCTUnwrap(model.mpv.latestFrame).pixelBuffer
        XCTAssertEqual(CVPixelBufferGetHeight(image), 720)
        try checkSeekPixels(image, blue: true, "The picture must match the restored position, not the first frame")
        XCTAssertTrue(model.audioTracks.contains { $0.isSelected })
        XCTAssertEqual(model.recent.map(\.id), [page.playbackArgument])
        model.togglePlayPause()
        try await waitFor("resumed synchronized split tracks") { model.currentTime > 6.2 && model.metrics.avSync != nil }
        XCTAssertLessThan(abs(try XCTUnwrap(model.metrics.avSync)), 0.1)

        model.togglePlayPause()
        model.seek(toSeconds: 1.5)
        try await waitFor("back to red") { model.playbackState == .paused && abs(model.mpv.playbackTime - 1.5) < 0.1 }
        model.retryPlayback(quality: .height(720))
        try await waitFor("refreshed streams at red position") {
            model.playbackState == .paused && model.mpv.latestFrame != nil && abs(model.mpv.playbackTime - 1.5) < 0.1
        }
        try checkSeekPixels(try XCTUnwrap(model.mpv.latestFrame).pixelBuffer, blue: false, "Stale frame after quality change")
    }

    func testPausedInitialSeekWhileDeliveringReadyCallback() async throws {
        let base = try server()
        let player = MPVPlayer()
        defer { player.shutdown() }
        var finishedBeforeReady = false
        player.onLoaded = { [weak player] in
            guard let player else { return }
            player.seek(to: 5.5)
            // Deliberately hold this synchronous test callback while the
            // event and render queues see PLAYBACK_RESTART. The engine
            // must wait for ready delivery before publishing any pixels.
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while player.playbackTime < 5 && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            finishedBeforeReady = abs(player.playbackTime - 5.5) < 0.1
            Thread.sleep(forTimeInterval: 0.1)
            XCTAssertNil(player.latestFrame)
        }
        let video = try MediaSource(network: base + "/high.mp4")
        let audio = try MediaSource(network: base + "/audio.m4a")
        player.load(video, audio: audio, startPaused: true)
        try await waitFor("deferred paused seek frame") { player.latestFrame != nil }
        XCTAssertTrue(finishedBeforeReady)
        try checkSeekPixels(try XCTUnwrap(player.latestFrame).pixelBuffer, blue: true, "Incorrect first frame")
    }

    func testHTTPSPlaylistAndHostnameVerification() async throws {
        _ = try server()
        let env = ProcessInfo.processInfo.environment
        let base = try XCTUnwrap(env["SRV_TEST_TLS"])
        guard base.hasPrefix("https://127.0.0.1:") else { return XCTFail("TLS loopback required") }
        let ca = URL(fileURLWithPath: try XCTUnwrap(env["SRV_TEST_CA"]))
        let player = MPVPlayer(tlsCAFile: ca)
        defer { player.shutdown() }
        XCTAssertTrue(player.tlsConfiguration.verifiesPeer)
        XCTAssertEqual(player.tlsConfiguration.caFile, ca.path)
        var error: String?
        player.onError = { error = $0.message }
        player.load(try MediaSource(network: base + "/master.m3u8"))
        try await waitFor("HTTPS HLS segments", timeout: 10) {
            (player.latestFrame != nil && player.playbackTime > 1.5) || error != nil
        }
        XCTAssertNil(error)
        XCTAssertEqual(CVPixelBufferGetWidth(try XCTUnwrap(player.latestFrame).pixelBuffer), 640)
        let wrongName = try XCTUnwrap(env["SRV_TEST_MISMATCH_TLS"])
        guard wrongName.hasPrefix("https://127.0.0.1:") else { return XCTFail("TLS loopback required") }
        error = nil
        player.load(try MediaSource(network: wrongName + "/clip.mp4"))
        try await waitFor("host name mismatch") { player.latestFrame != nil || error != nil }
        XCTAssertNil(player.latestFrame)
        XCTAssertTrue(try XCTUnwrap(error).contains("TLS"))
    }

    func testTrustedTLSRTSPAndRTMPProduceVideoWithAudio() async throws {
        _ = try server()
        let env = ProcessInfo.processInfo.environment
        let ca = URL(fileURLWithPath: try XCTUnwrap(env["SRV_TEST_CA"]))
        let player = MPVPlayer(tlsCAFile: ca)
        let rtmp = Process()
        defer {
            player.shutdown()
            if rtmp.isRunning { rtmp.terminate() }
        }
        var hasAudio = false
        var error: String?
        player.onError = { error = $0.message }
        player.onTracksChanged = { hasAudio = $0.contains { $0.kind == .audio && $0.isSelected } }
        for key in ["SRV_TEST_TLS", "SRV_TEST_RTSP", "SRV_TEST_RTMP"] {
            var address = try XCTUnwrap(env[key])
            guard address.contains("://127.0.0.1:") else { return XCTFail("Loopback fixture required") }
            if key == "SRV_TEST_RTMP" {
                guard address.range(of: #"^rtmp://127\.0\.0\.1:\d+/live/clip$"#, options: .regularExpression) != nil
                else { return XCTFail("Invalid RTMP fixture") }
                rtmp.executableURL = URL(fileURLWithPath: try XCTUnwrap(env["SRV_TEST_FFMPEG"]))
                rtmp.arguments = ["-nostdin", "-loglevel", "quiet", "-re", "-i", try XCTUnwrap(env["SRV_TEST_PLAYBACK_FILE"]),
                                  "-c", "copy", "-sn", "-f", "flv", "-listen", "1", address]
                try rtmp.run()
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertTrue(rtmp.isRunning)
            } else if key == "SRV_TEST_TLS" {
                address += "/clip.mp4"
            }
            hasAudio = false
            error = nil
            player.load(try MediaSource(network: address))
            try await waitFor(key, timeout: 9) {
                (player.latestFrame != nil && player.playbackTime > 0.15 && hasAudio) || error != nil
            }
            XCTAssertNil(error, key)
            XCTAssertEqual(CVPixelBufferGetWidth(try XCTUnwrap(player.latestFrame, key).pixelBuffer), 640)
            XCTAssertTrue(hasAudio, key)
        }
    }

    func testRejectedPlaylistCannotStartAnUnrequestedFile() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        var config = NetworkConfiguration()
        config.retryCount = 0
        model.load(try MediaSource(network: base + "/external.m3u"), network: config)
        try await waitFor("remote playlist rejected") { model.playbackState == .failed || model.isLoaded }
        XCTAssertEqual(model.playbackState, .failed)
        XCTAssertNil(model.mpv.latestFrame)
        XCTAssertTrue(model.recent.isEmpty)
        XCTAssertFalse(model.canProcessLocalFile)
    }

    func testScrubAndStepsHoldTheLayerUntilTheNewPictureIsReady() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let player = model.mpv
        model.load(try MediaSource(network: base + "/colors.mp4"), remember: false, startPaused: true)
        try await waitFor("paused red frame") { model.canSeek && player.latestFrame != nil }
        let epoch = player.renderSource.epoch
        func select(_ playing: Bool) -> MPVPlayer.DisplaySelection {
            player.frameForDisplay(forLoad: epoch, at: CACurrentMediaTime(), after: 0, rate: 1,
                                   playing: playing, acceptEarlyPair: false, displayHz: 60)
        }
        let red = try XCTUnwrap(select(false).frame)
        try checkSeekPixels(red.pixelBuffer, blue: false, "Expected red before scrubbing")
        func checkHandoff(from old: MPVPlayer.Frame, blue: Bool, playing: Bool) async throws {
            XCTAssertFalse(player.isCurrent(old, forLoad: epoch, playing: playing))
            var result: MPVPlayer.Frame?
            try await waitFor("first replacement picture") {
                switch select(playing) {
                case .clear:
                    XCTFail("A same-file seek would present black")
                    return true
                case .hold: return false
                case .show(let next):
                    result = next
                    return true
                }
            }
            let next = try XCTUnwrap(result)
            XCTAssertNotEqual(next.generation, old.generation)
            try checkSeekPixels(next.pixelBuffer, blue: blue, "Expected the new seek target")
        }
        let item = model.playlist.currentID
        model.editTimeline(true, for: item)
        model.currentTime = 4.5
        model.editTimeline(false, for: item)
        try await checkHandoff(from: red, blue: true, playing: false)
        model.togglePlayPause()
        try await waitFor("playing blue") { model.isPlaying }
        let blue = try XCTUnwrap(select(true).frame)
        model.step(by: -3)
        try await checkHandoff(from: blue, blue: false, playing: true)
        let previous = try XCTUnwrap(select(true).frame)
        model.step(by: 2)
        model.step(by: -1)
        model.step(by: 2)
        try await checkHandoff(from: previous, blue: true, playing: true)
        model.step(by: -3)
        model.closeMedia()
        guard case .clear = select(false) else { return XCTFail("Closing must clear the old layer") }
    }

    func testRapidPausedSeeksAndLoadDoNotCarryFrameHistory() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/clip.mp4"))
        try await waitFor("ready") { model.canSeek && model.mpv.latestFrame != nil }
        model.togglePlayPause()
        let old = try XCTUnwrap(model.mpv.latestFrame)
        let start = ProcessInfo.processInfo.systemUptime
        for n in 1...40 { model.seek(toSeconds: Double(n) / 5) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.2, "A rapid drag must not block the UI on 40 seeks")
        try await waitFor("last paused seek") {
            model.playbackState == .paused && abs(model.mpv.playbackTime - 8) < 0.15 &&
                model.mpv.latestFrame?.generation != old.generation && model.mpv.latestFrame != nil
        }
        model.seek(toSeconds: 5)
        model.load(try MediaSource(network: base + "/clip.webm"))
        try await waitFor("fresh frame") { model.isPlaying && model.mpv.latestFrame != nil && model.currentTime > 0 }
        let fresh = try XCTUnwrap(model.mpv.latestFrame)
        XCTAssertGreaterThan(fresh.generation, old.generation)
        XCTAssertEqual(CVPixelBufferGetWidth(fresh.pixelBuffer), 320)
        XCTAssertLessThan(model.currentTime, 2)
    }

    func testUnavailableFileAndCancelledFilePreparation() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        model.load(url: missing)
        try await waitFor("missing file") { model.playbackState == .failed }
        XCTAssertNotNil(model.playbackErrorMessage)
        XCTAssertFalse(model.canProcessLocalFile)
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"])
        let local = URL(fileURLWithPath: path)
        model.load(url: local)
        let token = model.beginFileDrop()
        model.load(try MediaSource(network: base + "/clip.webm"))
        model.finishFileDrop(local, token: token)
        try await waitFor("replacement video") { model.mpv.latestFrame != nil }
        XCTAssertEqual(CVPixelBufferGetWidth(try XCTUnwrap(model.mpv.latestFrame).pixelBuffer), 320)
        XCTAssertEqual(model.mediaSource?.kind, .remoteURL)
        XCTAssertFalse(model.canProcessLocalFile)
        XCTAssertNil(model.playbackErrorMessage)
    }

    func testMotionPausedFirstPictureSurvivesDelayedReadyDelivery() async throws {
        let base = try server()
        let player = MPVPlayer()
        defer { player.shutdown() }
        player.onLoaded = { [weak player] in
            // Delay only this synchronous test callback past the VO's
            // render timeout. It can clear the update flag while paused.
            Thread.sleep(forTimeInterval: 0.55)
            XCTAssertNil(player?.latestFrame)
        }
        player.load(try MediaSource(network: base + "/colors.mp4"), startPaused: true)
        try await waitFor("first paused image") { player.latestFrame != nil }
        let first = try XCTUnwrap(player.latestFrame)
        XCTAssertEqual(CVPixelBufferGetWidth(first.pixelBuffer), 320)
        try checkSeekPixels(first.pixelBuffer, blue: false, "A missing update flag must not produce a black image")
    }

    func testMotionFirstFrameAfterInterruptedSeekHasTheNewSizeAndPixels() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        for n in 0..<12 {
            model.load(try MediaSource(network: base + "/clip.mp4"), remember: false)
            try await waitFor("first movie") { model.canSeek && model.mpv.latestFrame != nil }
            XCTAssertEqual(CVPixelBufferGetWidth(try XCTUnwrap(model.mpv.latestFrame).pixelBuffer), 640)
            model.togglePlayPause()
            model.seek(toSeconds: 4.0)
            try await waitFor("paused input") {
                model.playbackState == .paused && abs(model.mpv.playbackTime - 4) < 0.15 && model.mpv.latestFrame != nil
            }
            model.seek(toSeconds: 5)
            let red = n.isMultiple(of: 2)
            let path = red ? "/colors.mp4" : "/clip.webm"
            model.load(try MediaSource(network: base + path), remember: false, startPaused: n.isMultiple(of: 3))
            try await waitFor("replacement running or paused") { model.mpv.latestFrame != nil }
            let first = try XCTUnwrap(model.mpv.latestFrame)
            XCTAssertEqual(CVPixelBufferGetWidth(first.pixelBuffer), 320, "Replacement \(n)")
            if red { try checkSeekPixels(first.pixelBuffer, blue: false, "Previous image after switch \(n)") }
        }
    }

    func testOnlyLatestPausedSeekReleasesPixels() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/colors.mp4"))
        try await waitFor("red video") { model.canSeek && model.mpv.latestFrame != nil && model.currentTime > 0.1 }
        model.togglePlayPause()
        for index in 0..<6 {
            let blue = index.isMultiple(of: 2)
            model.seek(toSeconds: blue ? 1.5 : 4.5)
            try await Task.sleep(for: .milliseconds(5))
            model.seek(toSeconds: blue ? 4.5 : 1.5)
            try await waitFor("final seek and pixels") {
                model.playbackState == .paused && model.mpv.latestFrame != nil
            }
            try checkSeekPixels(try XCTUnwrap(model.mpv.latestFrame).pixelBuffer, blue: blue, "Stale seek pixels at iteration \(index)")
        }
    }

    private func checkSeekPixels(_ image: CVPixelBuffer, blue: Bool, _ message: String) throws {
        guard CVPixelBufferGetWidth(image) > 160, CVPixelBufferGetHeight(image) > 90,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else {
            return XCTFail("The test frame is too small or could not be mapped")
        }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let row = try XCTUnwrap(CVPixelBufferGetBaseAddress(image)).advanced(by: CVPixelBufferGetBytesPerRow(image) * 90)
        if CVPixelBufferGetPixelFormatType(image) == PipelineFormat.coreVideo {
            let pixel = row.assumingMemoryBound(to: UInt16.self).advanced(by: 160 * 4)
            XCTAssertGreaterThan(pixel[blue ? 2 : 0], 48_000, message)
        } else {
            let pixel = row.assumingMemoryBound(to: UInt8.self).advanced(by: 160 * 4)
            XCTAssertGreaterThan(pixel[blue ? 0 : 2], 180, message)
        }
    }
}
