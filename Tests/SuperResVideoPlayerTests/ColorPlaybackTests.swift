import CoreVideo
import MetalKit
import SuperResCore
import XCTest
@testable import SuperResVideoPlayer

struct ColorBars {
    let name: String
    let transfer: String
    let primaries: String
    let levels: String
    var matrix: String { primaries == "bt.2020" ? "bt.2020-ncl" : "bt.709" }

    static let cases = [
        ColorBars(name: "pq-limited", transfer: "pq", primaries: "bt.2020", levels: "limited"),
        ColorBars(name: "hlg-full", transfer: "hlg", primaries: "bt.2020", levels: "full"),
        ColorBars(name: "display-p3", transfer: "srgb", primaries: "display-p3", levels: "limited"),
        ColorBars(name: "pq-full", transfer: "pq", primaries: "bt.2020", levels: "full"),
        ColorBars(name: "wide-sdr", transfer: "bt.1886", primaries: "bt.2020", levels: "limited"),
        ColorBars(name: "hlg-limited", transfer: "hlg", primaries: "bt.2020", levels: "limited"),
        ColorBars(name: "bt709", transfer: "bt.1886", primaries: "bt.709", levels: "limited")
    ]

    static let expected: [SIMD3<Double>] = [0.0, 0.25, 0.5, 0.75, 1].map { SIMD3(repeating: $0) }
        + [SIMD3(0.75,0.25,0.25), SIMD3(0.25,0.75,0.25), SIMD3(0.25,0.25,0.75)]

    static func read(_ image: CVPixelBuffer) throws -> [SIMD3<Double>] {
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(image), PipelineFormat.coreVideo)
        guard CVPixelBufferGetPixelFormatType(image) == PipelineFormat.coreVideo,
              CVPixelBufferGetWidth(image) == 640, CVPixelBufferGetHeight(image) == 360,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { throw CancellationError() }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let row = try XCTUnwrap(CVPixelBufferGetBaseAddress(image)).advanced(by: CVPixelBufferGetBytesPerRow(image) * 180)
        return (0..<8).map { i in
            let raw = row.load(fromByteOffset: (40 + i * 80) * 8, as: SIMD4<UInt16>.self)
            return SIMD3(Double(raw.x), Double(raw.y), Double(raw.z)) / 65535
        }
    }
}

extension NetworkPlaybackTests {
    func testColorBarsKeepSourceCodeValuesAndMetadataOnPausedSwitchAndSeek() async throws {
        let base = try server()
        let directory = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"]))
            .deletingLastPathComponent()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        for remote in [false, true] {
            for sample in ColorBars.cases {
                let file = sample.name + ".mp4"
                let source = try remote ? MediaSource(network: base + "/" + file)
                    : MediaSource(file: directory.appendingPathComponent(file))
                model.load(source, remember: false, startPaused: true)
                try await waitFor(sample.name) {
                    model.isLoaded && !model.isPlaying && model.mpv.latestFrame != nil && model.colorInfo != nil
                }
                let first = try XCTUnwrap(model.mpv.latestFrame)
                let info = try XCTUnwrap(first.color)
                XCTAssertEqual(info, model.colorInfo)
                XCTAssertEqual(info.gamma, sample.transfer)
                XCTAssertEqual(info.primaries, sample.primaries)
                XCTAssertEqual(info.matrix, sample.matrix)
                XCTAssertEqual(info.range, sample.levels)
                XCTAssertEqual(info.bitDepth, 10)
                XCTAssertTrue(info.signalPreserved, sample.name)
                XCTAssertEqual(info.isHDR, ["pq", "hlg"].contains(sample.transfer))
                XCTAssertEqual(model.canProcessLocalFile, !remote, "Subtitle availability stays independent of EDR")
                XCTAssertEqual(model.videoExportRestriction == nil, !remote && !info.isHDR, sample.name)
                if info.isHDR && !remote {
                    model.hdrPreference = .sdr
                    XCTAssertTrue(model.videoExportRestriction?.contains("HDR") == true)
                    model.exportEnhancedVideo(durationLimit: 1)
                    XCTAssertTrue(model.playbackErrorMessage?.contains("HDR") == true)
                    XCTAssertFalse(model.isExportingVideo)
                }
                model.seek(toSeconds: 1.5)
                try await waitFor("seek to \(sample.name)") {
                    guard let frame = model.mpv.latestFrame else { return false }
                    return frame.generation != first.generation && frame.color == info
                }
                var peak = 0.0
                for frame in [first, try XCTUnwrap(model.mpv.latestFrame)] {
                    let pixels = try ColorBars.read(frame.pixelBuffer)
                    for (observed, expected) in zip(pixels, ColorBars.expected) {
                        for channel in 0..<3 { peak = max(peak, abs(observed[channel] - expected[channel])) }
                    }
                }
                print("SIGNAL \(source.kind.rawValue) \(sample.name) depth=\(info.bitDepth) maxCodeError=\(peak)")
                // Allow YUV quantization, plus swscale's ~1/255 white-point
                // difference on builds without zimg. Clipping or a second
                // range conversion exceeds this by a wide margin.
                XCTAssertLessThan(peak, 0.006, sample.name)
            }
        }
    }

    func testExportDiscoveryBelongsOnlyToCurrentPlaybackRequest() async throws {
        _ = try server()
        let directory = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"]))
            .deletingLastPathComponent()
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let input = temporary.appendingPathComponent("input.mp4")
        let destination = temporary.appendingPathComponent("existing.mp4")
        let previous = Data("keep".utf8)
        try previous.write(to: destination)
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let sdr = try Data(contentsOf: directory.appendingPathComponent("bt709.mp4"))
        let hdr = try Data(contentsOf: directory.appendingPathComponent("pq-limited.mp4"))
        for closeImmediately in [false, true] {
            try sdr.write(to: input, options: .atomic)
            model.load(try MediaSource(file: input), remember: false, startPaused: true)
            try await waitFor("paused SDR video") {
                model.canProcessLocalFile && model.colorInfo?.gamma == "bt.1886" && model.mpv.latestFrame != nil
            }
            XCTAssertNil(model.videoExportRestriction)
            // mpv retains the open SDR file. Only the offline reader sees
            // the replacement, simulating HDR discovery ahead of playback.
            try hdr.write(to: input, options: .atomic)
            model.startVideoExport(to: destination)
            XCTAssertTrue(model.isExportingVideo)
            if closeImmediately { model.closeMedia() }
            try await waitFor("export stopped") { !model.isExportingVideo }
            XCTAssertEqual(try Data(contentsOf: destination), previous)
            if closeImmediately {
                XCTAssertNil(model.playbackErrorMessage)
                XCTAssertNil(model.statusMessage)
                XCTAssertFalse(model.maxHelp.contains("HDR"))
            } else {
                XCTAssertTrue(model.playbackErrorMessage?.contains("HDR") == true)
                XCTAssertEqual(model.colorInfo?.gamma, "bt.1886")
                XCTAssertTrue(model.canProcessLocalFile)
                XCTAssertTrue(model.videoExportRestriction?.contains("HDR") == true)
                XCTAssertTrue(model.maxHelp.contains("HDR"))
                XCTAssertFalse(model.maxAvailable)
            }
        }
    }

    func testSDRSectionAfterHDRDoesNotReenableVideoExport() async throws {
        _ = try server()
        let directory = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"]))
            .deletingLastPathComponent()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let source = try MediaSource(file: directory.appendingPathComponent("bt709.mp4"))
        model.load(source, remember: false, startPaused: true)
        try await waitFor("local SDR video") { model.canProcessLocalFile && model.colorInfo?.gamma == "bt.1886" }
        let sdr = try XCTUnwrap(model.colorInfo)
        XCTAssertNil(model.videoExportRestriction)
        // Only metadata changes. Reuse the exact callbacks installed by the
        // view model so a later SDR section cannot undo a previous HDR tag.
        model.mpv.onColorInfoChanged?(.init(gamma: "pq", primaries: "bt.2020", maxLuminance: 1000, bitDepth: 10))
        XCTAssertNotNil(model.videoExportRestriction)
        model.mpv.onColorInfoChanged?(sdr)
        XCTAssertEqual(model.colorInfo, sdr)
        XCTAssertTrue(model.canProcessLocalFile)
        XCTAssertTrue(model.videoExportRestriction?.contains("HDR") == true)
        model.load(source, remember: false, startPaused: true)
        try await waitFor("new SDR playback") { model.canProcessLocalFile && model.colorInfo?.gamma == "bt.1886" }
        XCTAssertNil(model.videoExportRestriction)
    }

    func testColorSwitchInsideOneStreamRetiresHistoryAndMatchesPicture() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/switch.ts"), remember: false)
        try await waitFor("dynamic HEVC format") { model.isPlaying && model.mpv.latestFrame != nil }
        var generations: [UInt64] = []
        var signals: [String] = []
        var last: UInt64?
        var counts: [Int] = []
        let deadline = Date().addingTimeInterval(9)
        while Date() < deadline && model.isPlaying {
            try await Task.sleep(for: .milliseconds(4))
            guard let frame = model.mpv.latestFrame, frame.inputSerial != last else { continue }
            last = frame.inputSerial
            let info = try XCTUnwrap(frame.color)
            let image = frame.pixelBuffer
            XCTAssertEqual(frame.metalFormat, PipelineFormat.metal)
            guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return XCTFail("Cannot lock image") }
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
            let marker = bytes.load(fromByteOffset: 8 * CVPixelBufferGetBytesPerRow(image) + 8 * 8, as: UInt16.self)
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
            let value = Double(marker) / 65535
            let name = info.gamma ?? "unknown"
            let expected = try XCTUnwrap(["bt.1886": 0.05, "pq": 0.15, "hlg": info.range == "full" ? 0.25 : 0.20][name])
            if generations.last != frame.generation {
                generations.append(frame.generation)
                signals.append(name)
                counts.append(0)
                print("SWITCH generation=\(frame.generation) input=\(frame.inputSerial) gamma=\(name) marker=\(value) range=\(info.range ?? "unknown")")
            }
            counts[counts.count - 1] += 1
            XCTAssertNotNil(VideoSignal(info))
            XCTAssertEqual(value, expected, accuracy: 0.005, "frame \(frame.inputSerial) \(name)")
            XCTAssertEqual(info.range, value > 0.225 ? "full" : "limited")
            XCTAssertEqual(info.matrix, name == "bt.1886" ? "bt.709" : "bt.2020-ncl")
        }
        XCTAssertEqual(signals, ["bt.1886", "pq", "hlg", "pq", "hlg", "bt.1886"])
        XCTAssertEqual(Set(generations).count, 6)
        XCTAssertTrue(counts.allSatisfy { $0 >= 16 })
        print("SWITCH verified=\(counts) boundarySkips=\(model.mpv.latestFrame?.boundarySkips ?? 0)")
    }

    // Keep completion queued while the VO reconfigures at the next SPS.
    // The user has not issued a second seek, so completion still applies.
    private func holdMainUntilPQ(_ model: PlayerViewModel) -> Bool {
        let limit = CACurrentMediaTime() + 2
        while CACurrentMediaTime() < limit {
            if let frame = model.mpv.latestFrame, frame.color?.gamma == "pq", frame.color?.signalPreserved == true {
                return true
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return false
    }

    func testColorChangeAfterSeekBeforeMainDeliveryReleasesSeeking() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/switch.ts"), remember: false)
        try await waitFor("seekable HEVC stream") {
            model.isPlaying && model.canSeek && model.mpv.latestFrame?.color?.gamma == "bt.1886"
        }
        model.seek(toSeconds: 0.28)
        XCTAssertEqual(model.playbackState, .seeking)
        XCTAssertTrue(holdMainUntilPQ(model))
        try await waitFor("main-thread PQ metadata") { model.colorInfo?.gamma == "pq" }
        XCTAssertEqual(model.playbackState, .playing)
        model.seek(toSeconds: 0.45)
        model.seek(toSeconds: 2.3)
        try await waitFor("only the last seek applies") {
            model.isPlaying && model.mpv.latestFrame?.color?.gamma == "hlg" && model.mpv.playbackTime > 2
        }
    }

    func testPauseInsideEqualRangeColorBoundaryKeepsTheConfirmedPicture() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/switch.ts"), remember: false)
        try await waitFor("second PQ section", timeout: 7) {
            model.isPlaying && model.mpv.playbackTime > 3.2 && model.mpv.latestFrame?.color?.gamma == "pq"
        }
        try await waitFor("PQ → HLG boundary") { model.mpv.isChangingColor }
        let decision = model.mpv.frameForDisplay(forLoad: model.mpv.renderSource.epoch,
                                                at: CACurrentMediaTime(), after: 0, rate: 1, playing: true,
                                                acceptEarlyPair: false, displayHz: 60)
        guard case .hold = decision else { return XCTFail("Do not clear or submit an uncertain picture") }
        model.togglePlayPause()
        try await Task.sleep(for: .milliseconds(250))
        let frozen = try XCTUnwrap(model.mpv.latestFrame)
        XCTAssertEqual(frozen.color?.gamma, "pq")
        XCTAssertEqual(model.colorInfo, frozen.color)
        XCTAssertTrue(model.mpv.isChangingColor)
        XCTAssertTrue(model.mpv.isCurrent(frozen, forLoad: model.mpv.renderSource.epoch, playing: false))
        let pixels = try ColorBars.read(frozen.pixelBuffer)
        XCTAssertEqual(pixels[2].x, 0.5, accuracy: 0.005)
        XCTAssertEqual(model.playbackState, .paused)
        model.togglePlayPause()
        try await waitFor("resumed with the HLG picture") {
            model.isPlaying && !model.mpv.isChangingColor && model.mpv.latestFrame?.color?.gamma == "hlg"
        }
        XCTAssertNotEqual(model.mpv.latestFrame?.generation, frozen.generation)
        XCTAssertEqual(model.mpv.latestFrame?.color?.range, "limited")
    }

    func testPausedSeekSupersedesThePendingColorTransition() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/switch.ts"), remember: false)
        try await waitFor("first transfer change") { model.isPlaying && model.mpv.isChangingColor }
        model.togglePlayPause()
        model.seek(toSeconds: 2.4)
        try await waitFor("seek confirms the actual picture instead of waiting for more playback") {
            model.playbackState == .paused && !model.mpv.isChangingColor &&
                model.mpv.latestFrame?.color?.gamma == "hlg" && model.colorInfo?.range == "full"
        }
        XCTAssertEqual(model.mpv.playbackTime, 2.4, accuracy: 0.1)
    }
}
