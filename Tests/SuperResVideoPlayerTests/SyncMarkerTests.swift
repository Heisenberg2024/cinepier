import AVFoundation
import MetalKit
import SuperResCore
import XCTest
@testable import SuperResVideoPlayer

/// Decode independent AAC pulse and center-pixel edges from the fixture.
func decodedMarkers(_ asset: AVAsset, type: AVMediaType, expectedFrames: Int? = nil) async throws -> [Double] {
    let tracks = try await asset.loadTracks(withMediaType: type)
    let track = try XCTUnwrap(tracks.first)
    let reader = try AVAssetReader(asset: asset)
    let settings: [String: Any] = type == .audio ? [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
    ] : [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    let decoded = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
    reader.add(decoded)
    guard reader.startReading() else {
        XCTFail("Cannot decode the A/V markers")
        return []
    }
    var times = [Double]()
    var samples = 0
    while let sample = decoded.copyNextSampleBuffer() {
        samples += 1
        var time = sample.presentationTimeStamp.seconds
        if type == .audio {
            let format = try XCTUnwrap(sample.formatDescription)
            let desc = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
            let block = try XCTUnwrap(sample.dataBuffer)
            let count = CMBlockBufferGetDataLength(block)
            var pcm = [Int16](repeating: 0, count: count / 2)
            guard desc.mChannelsPerFrame == 1, desc.mSampleRate == 48000, count.isMultiple(of: 2), count > 0,
                  pcm.withUnsafeMutableBytes({ bytes in
                      CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count,
                                                 destination: bytes.baseAddress!)
                  }) == kCMBlockBufferNoErr else {
                XCTFail("Expected 48 kHz mono PCM")
                break
            }
            guard let offset = pcm.firstIndex(where: { abs(Int($0)) > 6000 }) else { continue }
            time += Double(offset) / desc.mSampleRate
        } else {
            let image = try XCTUnwrap(sample.imageBuffer)
            guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else {
                XCTFail("Cannot read decoded pixels")
                break
            }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
            let center = CVPixelBufferGetHeight(image) / 2 * CVPixelBufferGetBytesPerRow(image)
                + CVPixelBufferGetWidth(image) / 2 * 4
            guard base.load(fromByteOffset: center, as: UInt8.self) > 160 else { continue }
        }
        if time - (times.last ?? -.infinity) > 0.25 { times.append(time) }
    }
    XCTAssertEqual(reader.status, .completed)
    if let expectedFrames { XCTAssertEqual(samples, expectedFrames) }
    return times
}

extension NetworkPlaybackTests {
    /// Match the actual presented pixel edge against the decoded audio
    /// timeline. No device or microphone is opened. This is a digital
    /// display-clock measurement, not a speaker/panel latency measurement.
    func testMarkerPresentationAndAudioClock() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SRV_CLOCK_MARKERS"] == "1", let file = env["SRV_TEST_PLAYBACK_FILE"] else {
            throw XCTSkip("Opt in with python3 script/test-network.py --marker-display")
        }
        let base = try server()
        let fixture = URL(fileURLWithPath: file).deletingLastPathComponent().appendingPathComponent("sync.mp4")
        let asset = AVURLAsset(url: fixture)
        let flashes = try await decodedMarkers(asset, type: .video, expectedFrames: 210)
        let pulses = try await decodedMarkers(asset, type: .audio)
        XCTAssertEqual(flashes.count, 4)
        XCTAssertEqual(pulses.count, 4)
        for (a, b) in zip(flashes, pulses) { XCTAssertEqual(a, b, accuracy: 0.003) }

        let app = NSApplication.shared
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let suite = "srv-test-\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let model = PlayerViewModel(store: store, mpv: MPVPlayer(discardAudio: true))
        defer { model.closeMedia(); model.mpv.shutdown() }
        // Fail closed before opening a file that contains sound.
        guard model.mpv.discardsAudio else { return XCTFail("A null audio sink is required") }
        let probe = ColorProbe()
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model,
                                observePresentation: { frames.presented($0) }, observeFrame: { frames.record($0) },
                                inspectDrawable: { probe.capture($0, $1, $2, $3) })
        let rect = NSRect(x: 0, y: 0, width: 256, height: 144)
        let view = VideoSurface(frame: rect, device: device)
        view.renderer = renderer
        view.model = model
        view.framebufferOnly = false
        view.colorPixelFormat = PipelineFormat.drawable
        view.delegate = renderer
        view.preferredFramesPerSecond = 120
        let screen = try XCTUnwrap(NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond })
        let panel = NSPanel(contentRect: rect, styleMask: [.nonactivatingPanel],
                            backing: .buffered, defer: false, screen: screen)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.contentView = view
        panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - rect.width - 20, y: screen.visibleFrame.minY + 20))
        panel.orderFrontRegardless()
        view.isPaused = false
        defer {
            view.isPaused = true
            view.delegate = nil
            view.detach()
            panel.orderOut(nil)
            panel.close()
        }

        for (remote, mode) in [(false, MotionMode.off), (false, .x2), (true, .x2), (true, .x3)] {
            model.closeMedia()
            renderer.sync(with: model)
            model.imageMode = mode == .off ? .off : .neural
            model.resolutionMode = mode == .off ? .off : .x15
            model.motionMode = mode
            let source = try remote ? MediaSource(network: base + "/sync.mp4") : MediaSource(file: fixture)
            let initial = frames.snapshot
            model.load(source, remember: false)
            let start = CACurrentMediaTime()
            var clocks = [(host: Double, pts: Double)]()
            var edges = [Double]()
            var latest = start
            var lastSync = 0.0
            var bright = false
            while CACurrentMediaTime() - start < 10 {
                if !app.isRunning {
                    while let event = app.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
                        app.sendEvent(event)
                    }
                    app.updateWindows()
                }
                let tick = CACurrentMediaTime()
                if tick - lastSync > 0.05 {
                    renderer.sync(with: model)
                    view.requestColorUpdate()
                    lastSync = tick
                }
                let before = CACurrentMediaTime()
                if let pts = model.mpv.audioPresentationTime, pts.isFinite {
                    let after = CACurrentMediaTime()
                    if after - before < 0.005 { clocks.append(((before + after) / 2, pts)) }
                }
                if let sample = probe.sample, sample.presented > latest,
                   sample.generation == model.mpv.latestFrame?.generation {
                    let high = sample.gray[3] > 0.65 && sample.gray[4] > 0.65
                    if high && !bright { edges.append(sample.presented) }
                    bright = high
                    latest = sample.presented
                }
                if model.mpv.playbackTime > 6.5 || model.playbackState == .failed { break }
                try await Task.sleep(for: .milliseconds(4))
            }
            let generated = frames.snapshot.syntheticPresentations - initial.syntheticPresentations
            print("AVDISPLAY mode=\(mode.rawValue) visible=\(panel.occlusionState.contains(.visible)) " +
                  "clocks=\(clocks.count) frames=\(frames.snapshot.completed - initial.completed) " +
                  "presented=\(frames.snapshot.realPresentations - initial.realPresentations) generated=\(generated) edges=\(edges.count)")
            XCTAssertTrue(panel.occlusionState.contains(.visible))
            XCTAssertEqual(frames.snapshot.errors, initial.errors)
            XCTAssertEqual(model.mpv.activeAudioDriver, "null")
            XCTAssertEqual(edges.count, pulses.count)
            if mode == .off {
                XCTAssertEqual(generated, 0)
            } else if screen.maximumFramesPerSecond >= 60 {
                XCTAssertGreaterThan(generated, 60)
            }
            for (edge, pulse) in zip(edges, pulses) {
                let nearest = try XCTUnwrap(clocks.min { abs($0.host - edge) < abs($1.host - edge) })
                let gap = abs(nearest.host - edge)
                XCTAssertLessThan(gap, 0.020)
                let difference = nearest.pts + edge - nearest.host - pulse
                print("AVMARK source=\(source.kind.rawValue) mode=\(mode.rawValue) pulse=\(pulse) " +
                      "audioAtPresentationMs=\(difference * 1000) sampleGapMs=\(gap * 1000) generated=\(generated)")
                XCTAssertLessThan(abs(difference), 0.075)
            }
        }
    }
}
