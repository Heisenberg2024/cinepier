import MetalFX
import SuperResCore
import XCTest
import AVFoundation
import Metal
@testable import SuperResVideoPlayer

final class RegressionTests: XCTestCase {
    @MainActor
    func testMPVFrameClockAndTextSubtitlesWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"] else {
            throw XCTSkip("Opt-in generated playback fixture")
        }
        let player = MPVPlayer()
        defer { player.shutdown() }
        var sawText = false
        var sawTextTrack = false
        player.onTracksChanged = { tracks in
            sawTextTrack = sawTextTrack || tracks.contains { $0.isTextSubtitle }
        }
        player.onSubtitleTextChanged = { text in
            sawText = sawText || text.contains("Overlay test")
        }
        player.setInterpolationEnabled(true)
        player.load(try MediaSource(file: URL(fileURLWithPath: path)))
        // Keep the clock history without leasing a playback surface for
        // every sample. Holding a full pool is covered by the pressure test.
        var frames: [(serial: UInt64, inputSerial: UInt64, redraw: Bool, timeSeconds: Double, arrivalHostTime: Double)] = []
        for _ in 0..<160 {
            try await Task.sleep(nanoseconds: 15_000_000)
            if let frame = player.latestFrame, frame.serial != frames.last?.serial {
                frames.append((frame.serial, frame.inputSerial, frame.redraw, frame.timeSeconds, frame.arrivalHostTime))
            }
        }
        XCTAssertGreaterThan(frames.count, 10)
        XCTAssertTrue(sawTextTrack)
        XCTAssertTrue(sawText)
        for (previous, frame) in zip(frames, frames.dropFirst()) {
            XCTAssertGreaterThanOrEqual(frame.inputSerial, previous.inputSerial)
            if frame.serial == previous.serial + 1 {
                XCTAssertEqual(frame.inputSerial, previous.inputSerial + (frame.redraw ? 0 : 1))
            }
        }
        for frame in frames {
            XCTAssertTrue(frame.timeSeconds.isFinite)
            XCTAssertLessThan(abs(frame.timeSeconds - frame.arrivalHostTime), 0.5)
        }
        player.setInterpolationEnabled(false)
        player.seek(to: 0)
        player.setPaused(true)
    }

    func testMotionDelayRetriesAreBoundedAndSupersededByDisableOrClose() async throws {
        guard let path = ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"] else {
            throw XCTSkip("Needs a synthetic playback fixture")
        }
        final class Writes: @unchecked Sendable {
            private let lock = NSLock()
            private var attempts = [Double]()
            var values: [Double] { lock.lock(); defer { lock.unlock() }; return attempts }
            func write(_ handle: OpaquePointer, _ requested: Double) -> Bool {
                lock.lock()
                attempts.append(requested)
                let number = attempts.count
                lock.unlock()
                // Enable succeeds on its third try. Disable keeps failing
                // until the next load, which must retry even a zero request.
                return number >= 3 && !(4...6).contains(number) && MPVPlayer.setAudioDelay(handle, requested)
            }
        }
        let writes = Writes()
        let player = MPVPlayer(writeAudioDelay: { writes.write($0, $1) })
        defer { player.shutdown() }
        let source = try MediaSource(file: URL(fileURLWithPath: path))
        player.setInterpolationEnabled(true)
        player.load(source)
        for _ in 0..<100 where writes.values.count < 3 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertGreaterThan(player.interpolationDelay, 0)
        player.setInterpolationEnabled(false)
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(writes.values.count, 6)
        XCTAssertGreaterThan(player.interpolationDelay, 0)
        player.load(source)
        for _ in 0..<50 where writes.values.count < 7 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(player.interpolationDelay, 0)
        XCTAssertEqual(writes.values.count, 7)
        XCTAssertTrue(writes.values.prefix(3).allSatisfy { $0 > 0 })
        XCTAssertTrue(writes.values.dropFirst(3).allSatisfy { abs($0) < 0.0001 })
    }

    func testMotionExportReportsMissingWarpInsteadOfSubmittingAnUntrackedWarmup() async throws {
        guard let file = ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"],
              ProcessInfo.processInfo.environment["SRV_TEST_HTTP"] != nil,
              MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Needs synthetic frames and Metal") }
        let folder = try temporaryDirectory()
        var config = exportConfiguration
        config.motionMode = .x2
        config.durationLimitSeconds = 0.5
        let exporter = VideoExporter(makeWarpTexture: { _, _ in nil })
        let watchdog = DispatchWorkItem { exporter.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: watchdog)
        defer { watchdog.cancel() }
        do {
            try await exporter.export(source: URL(fileURLWithPath: file), to: folder.appendingPathComponent("failed.mp4"),
                                      configuration: config) { _ in }
            XCTFail("Warp allocation failed during MetalFX warm-up")
        } catch VideoExportError.processingFailed(let message) {
            XCTAssertTrue(message.contains("interpolated frame"))
        }
    }

    func testFFmpegProgressBuffersSplitLines() {
        var parser = FFmpegProgressParser(duration: 10)
        XCTAssertEqual(parser.append(Data("out_time_".utf8)), [])
        XCTAssertEqual(parser.append(Data("us=500".utf8)), [])
        XCTAssertEqual(parser.append(Data("0000\nout_time_us=10000000\n".utf8)), [0.5, 1])
    }

    func testFFmpegRetainsFinalErrorAfterLargeOutput() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("input.mkv")
        try Data("source".utf8).write(to: source)
        let ffmpeg = try executable(in: directory, name: "ffmpeg", body: """
        i=0
        while [ "$i" -lt 12000 ]; do
            echo progress=continue
            echo diagnostic >&2
            i=$((i + 1))
        done
        printf 'FINAL_ERROR_WITHOUT_NEWLINE' >&2
        exit 7
        """)
        let importer = MediaImporter(executableResolver: { $0 == "ffmpeg" ? ffmpeg : nil })
        do {
            _ = try await importer.extractAudio(from: source) { _ in }
            XCTFail("Expected conversion failure")
        } catch MediaImportError.extractionFailed(let code, let log) {
            XCTAssertEqual(code, 7)
            XCTAssertTrue(log.hasSuffix("FINAL_ERROR_WITHOUT_NEWLINE"))
            XCTAssertLessThanOrEqual(log.utf8.count, 65_536)
        }
    }

    func testAudioTrimsSamplesBeforeVideoOrigin() throws {
        var asbd = AudioStreamBasicDescription(mSampleRate: 1000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &format), noErr)
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: 200, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: 200, flags: 0, blockBufferOut: &block), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 1000),
            presentationTimeStamp: CMTime(value: 950, timescale: 1000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        var size = 2
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: format, sampleCount: 100, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample), noErr)
        let input = try XCTUnwrap(sample)
        let kept = try XCTUnwrap(VideoExporter.trimAudio(input, startingAt: CMTime(value: 1, timescale: 1)))
        XCTAssertEqual(CMSampleBufferGetNumSamples(kept), 50)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(kept).seconds, 1, accuracy: 0.00001)
        XCTAssertNil(try VideoExporter.trimAudio(input, startingAt: CMTime(value: 2, timescale: 1)))
        XCTAssertEqual(CMSampleBufferGetNumSamples(try XCTUnwrap(VideoExporter.trimAudio(input, startingAt: .zero))), 100)
    }

    func testConcurrentMPVCommandsAndShutdown() {
        let player = MPVPlayer()
        let group = DispatchGroup()
        for _ in 0..<3 {
            group.enter()
            DispatchQueue.global().async {
                for _ in 0..<100 { player.setVolume(50); player.setPaused(true) }
                group.leave()
            }
        }
        player.shutdown()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        player.shutdown()
    }

    func testTranslationRejectsLanguageDriftAndBilingualOutput() {
        XCTAssertFalse(TranslationLanguageValidator.accepts("The Sect Master, the Wandering Mountain Immortal Crane.", target: "ja"))
        XCTAssertFalse(TranslationLanguageValidator.accepts("Hurry up.", target: "ja"))
        XCTAssertFalse(TranslationLanguageValidator.accepts("追赶这个男人叫小光|追いかけている男は小光です。", target: "ja"))
        XCTAssertTrue(TranslationLanguageValidator.accepts("宗主、山を渡る仙鶴です。", target: "ja"))
        XCTAssertTrue(TranslationLanguageValidator.accepts("急いで。", target: "ja"))
        XCTAssertFalse(TranslationLanguageValidator.accepts("急いでください。」}```json```{", target: "ja"))
        XCTAssertFalse(TranslationLanguageValidator.accepts("宗主、さまよう山霊の鶴。}, {", target: "ja"))
        XCTAssertTrue(TranslationLanguageValidator.accepts("宗主", target: "ja"))
        XCTAssertTrue(TranslationLanguageValidator.accepts("AI", target: "ja"))
        XCTAssertTrue(TranslationLanguageValidator.accepts("123…", target: "ja"))
        XCTAssertFalse(TranslationLanguageValidator.accepts("急いでください。", target: "en"))
        XCTAssertTrue(TranslationLanguageValidator.accepts("The Sect Master has arrived.", target: "en"))
        XCTAssertTrue(TranslationLanguageValidator.accepts("宗主已經到了，請大家安靜。", target: "zh-Hant"))
        XCTAssertTrue(TranslationLanguageValidator.accepts("빨리 돌아가야 합니다.", target: "ko"))
    }

    func testLiveJapaneseTranslationWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["SRV_TEST_LIVE_TRANSLATION"] == "1" else {
            throw XCTSkip("Opt-in on-device model smoke test")
        }
        let cues = [
            SubtitleCue(startTime: 1129.5, endTime: 1133.37, text: "The Sect Master, the Wandering Mountain Immortal Crane."),
            SubtitleCue(startTime: 1133.94, endTime: 1139.19, text: "Hurry up.")
        ]
        let skipped = try await SubtitleTranslator.translate(cues: cues, sourceLocale: Locale(identifier: "en"), targetIdentifier: "ja") { updates, completed in
            XCTAssertEqual(completed, 2)
            XCTAssertEqual(updates.count, 2)
            for text in updates.values {
                XCTAssertTrue(TranslationLanguageValidator.accepts(text, target: "ja"))
                print("Japanese translation smoke test: \(text)")
            }
        }
        XCTAssertEqual(skipped, 0)
    }

    private enum ExpectedFailure: Error { case failed }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testFailedExportPreservesExistingDestination() throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("saved.mp4")
        try Data("original".utf8).write(to: destination)
        XCTAssertThrowsError(try ExportDestination.write(to: destination) { staging in
            try Data("incomplete".utf8).write(to: staging)
            throw ExpectedFailure.failed
        })
        XCTAssertEqual(try Data(contentsOf: destination), Data("original".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["saved.mp4"])
    }

    func testSuccessfulExportReplacesDestinationAndCleansStaging() throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("saved.mp4")
        try Data("original".utf8).write(to: destination)
        try ExportDestination.write(to: destination) { staging in
            try Data("complete".utf8).write(to: staging)
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("complete".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["saved.mp4"])
    }

    func testFailedExportDoesNotCreateDestination() throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("new.mp4")
        XCTAssertThrowsError(try ExportDestination.write(to: destination) { staging in
            try Data("incomplete".utf8).write(to: staging)
            throw ExpectedFailure.failed
        })
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testSuccessfulExportCreatesNewDestination() throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("new.mp4")
        try ExportDestination.write(to: destination) { staging in
            try Data("complete".utf8).write(to: staging)
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("complete".utf8))
    }

    func testContainerSniffingOverridesExtension() throws {
        let directory = try temporaryDirectory()
        let mislabeled = directory.appendingPathComponent("movie.mp4")
        try Data([0x1A, 0x45, 0xDF, 0xA3]).write(to: mislabeled)
        XCTAssertTrue(MediaImporter.needsAudioExtraction(mislabeled))
        let mp4 = directory.appendingPathComponent("movie.mkv")
        try Data([0, 0, 0, 24] + Array("ftypisom".utf8)).write(to: mp4)
        XCTAssertFalse(MediaImporter.needsAudioExtraction(mp4))
    }

    private func executable(in directory: URL, name: String, body: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    func testUnknownDurationStillDrainsFFmpegProgressPipe() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("input.mkv")
        try Data("source".utf8).write(to: source)
        // More output than a pipe can buffer: the old duration guard never
        // read these bytes, leaving FFmpeg permanently blocked in write().
        let ffmpeg = try executable(in: directory, name: "ffmpeg", body: """
        i=0
        while [ "$i" -lt 20000 ]; do
          echo out_time_us=1000000
          i=$((i + 1))
        done
        for destination do :; done
        printf media > "$destination"
        """)
        let importer = MediaImporter(executableResolver: { $0 == "ffmpeg" ? ffmpeg : nil })
        let watchdog = DispatchWorkItem { importer.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: watchdog)
        defer { watchdog.cancel() }
        let output = try await importer.extractAudio(from: source) { _ in
            XCTFail("Unknown duration must not report fractional progress")
        }
        defer { try? FileManager.default.removeItem(at: output) }
        XCTAssertEqual(try Data(contentsOf: output), Data("media".utf8))
    }

    func testCancellationDuringProbePreventsFFmpegLaunch() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("input.mkv")
        let marker = directory.appendingPathComponent("probe-started")
        let launched = directory.appendingPathComponent("ffmpeg-started")
        try Data("source".utf8).write(to: source)
        let probe = try executable(in: directory, name: "ffprobe", body: """
        touch '\(marker.path)'
        exec /bin/sleep 20
        """)
        let ffmpeg = try executable(in: directory, name: "ffmpeg", body: "touch '\(launched.path)'\n")
        let importer = MediaImporter(executableResolver: { $0 == "ffprobe" ? probe : ffmpeg })
        let task = Task { try await importer.extractAudio(from: source) { _ in } }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        importer.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled extraction must throw")
        } catch MediaImportError.cancelled {
            // Expected, including when ffprobe has not produced any output.
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: launched.path))
    }

    private var exportConfiguration: VideoExporter.Configuration {
        .init(superResolutionEnabled: false, upscaleFactor: 1,
              frameInterpolationMultiplier: 1, imageEnhancementEnabled: false,
              enhancementEngine: .classic, enhancementStrength: 0,
              durationLimitSeconds: nil)
    }

    func testCancelledExportPreservesExistingFile() async throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("existing.mp4")
        try Data("original".utf8).write(to: destination)
        let exporter = VideoExporter()
        exporter.cancel()
        do {
            try await exporter.export(source: directory.appendingPathComponent("missing.mp4"),
                                      to: destination, configuration: exportConfiguration) { _ in }
            XCTFail("Cancelled export must fail")
        } catch VideoExportError.cancelled { }
        XCTAssertEqual(try Data(contentsOf: destination), Data("original".utf8))
    }

    func testExportRejectsSourceAsDestination() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("source.mp4")
        try Data("original".utf8).write(to: source)
        do {
            try await VideoExporter().export(source: source, to: source,
                                             configuration: exportConfiguration) { _ in }
            XCTFail("Must reject replacing the source")
        } catch VideoExportError.writerSetupFailed { }
        XCTAssertEqual(try Data(contentsOf: source), Data("original".utf8))
    }

    func testExportPreparationCancelledBeforeAsyncEntryCannotStartProcesses() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("input.mkv")
        let launched = directory.appendingPathComponent("started")
        try Data("original".utf8).write(to: source)
        let executable = try executable(in: directory, name: "unexpected", body: "touch '\(launched.path)'\n")
        let importer = MediaImporter(executableResolver: { _ in executable })
        let request = importer.exportRequest()
        importer.cancel()
        for remux in [true, false] {
            do {
                if remux {
                    _ = try await importer.remuxVideoToMP4(from: source, request: request) { _ in }
                } else {
                    _ = try await importer.transcodeForExport(from: source, request: request) { _ in }
                }
                XCTFail("Must reject cancelled preparation")
            } catch MediaImportError.cancelled {}
            catch { XCTFail("Expected cancellation, got \(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: launched.path))
    }

    func testExportPreparationDetectsReplacementDuringScanAndConversion() async throws {
        for duringScan in [true, false] {
            let directory = try temporaryDirectory()
            let source = directory.appendingPathComponent("input.mkv")
            let replacement = directory.appendingPathComponent("replacement.mkv")
            let launched = directory.appendingPathComponent("converting")
            let content = Data("matching size".utf8)
            try content.write(to: source)
            try content.write(to: replacement)
            let stamp = Date(timeIntervalSince1970: 1_600_000_000)
            for file in [source, replacement] {
                try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
            }
            let swap = "/bin/mv -f '\(replacement.path)' '\(source.path)'"
            let probe = try executable(in: directory, name: "ffprobe", body: """
            case "$*" in
              *frame=color_transfer*) \(duringScan ? swap : "true"); echo color_transfer=bt709 ;;
              *) echo '{}' ;;
            esac
            """)
            let ffmpeg = try executable(in: directory, name: "ffmpeg", body: """
            touch '\(launched.path)'
            \(duringScan ? "true" : swap)
            for output do :; done
            printf content > "$output"
            """)
            let importer = MediaImporter(executableResolver: { $0 == "ffprobe" ? probe : ffmpeg })
            do {
                let url = try await importer.remuxVideoToMP4(from: source, request: importer.exportRequest()) { _ in }
                try? FileManager.default.removeItem(at: url)
                XCTFail("The file changed during preparation")
            } catch VideoExportError.processingFailed(let reason) {
                XCTAssertTrue(reason.contains("changed"))
            }
            XCTAssertEqual(FileManager.default.fileExists(atPath: launched.path), !duringScan)
        }
    }

    func testExportPreparationProtectsRemuxDuringCacheEviction() throws {
        let directory = try temporaryDirectory()
        let active = directory.appendingPathComponent("remux.mp4")
        let discardable = directory.appendingPathComponent("old.mp4")
        for url in [active, discardable] { try Data(repeating: 42, count: 64).write(to: url) }
        MediaImporter.pruneCache(directory: directory, maxTotalBytes: 32, excluding: active)
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: discardable.path))
    }

    func testExportPreparationSurvivesAnotherImportersCacheCleanup() async throws {
        let directory = try temporaryDirectory()
        let cache = directory.appendingPathComponent("cache")
        let source = directory.appendingPathComponent("input.mkv")
        try Data("source".utf8).write(to: source)
        let probe = try executable(in: directory, name: "ffprobe", body: """
        case "$*" in
          *frame=color_transfer*) echo color_transfer=bt709 ;;
          *) echo '{}' ;;
        esac
        """)
        let ffmpeg = try executable(in: directory, name: "ffmpeg", body: """
        for output do :; done
        printf content > "$output"
        """)
        func importer() -> MediaImporter {
            MediaImporter(executableResolver: { $0 == "ffprobe" ? probe : ffmpeg }, cacheDirectory: cache)
        }
        var first: MediaImporter? = importer()
        var second: MediaImporter? = importer()
        func prepare(_ importer: MediaImporter?) async throws -> URL {
            let active = try XCTUnwrap(importer)
            return try await active.remuxVideoToMP4(from: source, request: active.exportRequest()) { _ in }
        }
        let remux = try await prepare(first)
        let same = try await prepare(second)
        XCTAssertEqual(remux, same)
        withExtendedLifetime(first) {}
        first = nil
        let other = directory.appendingPathComponent("subtitles.mkv")
        MediaImporter.pruneCache(directory: cache, maxTotalBytes: 0, excluding: other)
        XCTAssertTrue(FileManager.default.fileExists(atPath: remux.path))
        withExtendedLifetime(second) {}
        second = nil
        MediaImporter.pruneCache(directory: cache, maxTotalBytes: 0, excluding: other)
        XCTAssertFalse(FileManager.default.fileExists(atPath: remux.path))
    }

    func testExportPreparationCancelsColorScanBeforeFFmpeg() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("input.mkv")
        let marker = directory.appendingPathComponent("scanning")
        let launched = directory.appendingPathComponent("converted")
        try Data("source".utf8).write(to: source)
        let probe = try executable(in: directory, name: "ffprobe", body: """
        case "$*" in
          *frame=color_transfer*) touch '\(marker.path)'; exec /bin/sleep 20 ;;
          *) echo '{}' ;;
        esac
        """)
        let ffmpeg = try executable(in: directory, name: "ffmpeg", body: "touch '\(launched.path)'\n")
        let importer = MediaImporter(executableResolver: { $0 == "ffprobe" ? probe : ffmpeg })
        let task = Task { try await importer.remuxVideoToMP4(from: source, request: importer.exportRequest()) { _ in } }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        importer.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled color check must not start a conversion")
        } catch MediaImportError.cancelled {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: launched.path))
    }

    func testExportPreparationCatchesFinalTransferWithoutNewline() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("input.mkv")
        try Data("source".utf8).write(to: source)
        let probe = try executable(in: directory, name: "ffprobe", body: """
        case "$*" in
          *frame=color_transfer*) echo color_transfer=bt709; printf color_transfer=arib-std-b67 ;;
          *) echo '{}' ;;
        esac
        """)
        let importer = MediaImporter(executableResolver: { $0 == "ffprobe" ? probe : "/usr/bin/false" })
        do {
            _ = try await importer.remuxVideoToMP4(from: source, request: importer.exportRequest()) { _ in }
            XCTFail("Last HLG tag must stop conversion")
        } catch VideoExportError.unsupportedSource(let reason) {
            XCTAssertEqual(reason, VideoExporter.hdrExportReason)
        }
    }

    func testExportPreparationRejectsMixedTransferBeforeRetagging() async throws {
        guard let path = ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"] else {
            throw XCTSkip("Needs generated HEVC color fixtures")
        }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        let importer = MediaImporter()
        for file in ["switch.ts", "pq-limited.mp4", "hlg-full.mp4"] {
            let source = directory.appendingPathComponent(file)
            for remux in [true, false] {
                do {
                    let result: URL
                    if remux {
                        result = try await importer.remuxVideoToMP4(from: source, request: importer.exportRequest()) { _ in }
                    } else {
                        result = try await importer.transcodeForExport(from: source, request: importer.exportRequest()) { _ in }
                    }
                    try? FileManager.default.removeItem(at: result)
                    XCTFail("HDR must be detected before preparing \(file) for the SDR encoder")
                } catch VideoExportError.unsupportedSource(let reason) {
                    XCTAssertEqual(reason, VideoExporter.hdrExportReason)
                }
            }
        }
        let sdr = directory.appendingPathComponent("bt709.mp4")
        let remuxed = try await importer.remuxVideoToMP4(from: sdr, request: importer.exportRequest()) { _ in }
        defer { try? FileManager.default.removeItem(at: remuxed) }
        let compatible = try await importer.transcodeForExport(from: sdr, request: importer.exportRequest()) { _ in }
        defer { try? FileManager.default.removeItem(at: compatible) }
        for result in [remuxed, compatible] {
            let tracks = try await AVURLAsset(url: result).loadTracks(withMediaType: .video)
            let formats = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
            try VideoExporter.requireSDR(formats: formats)
        }
    }

    func testExportRejectsLaterHDRDescriptionsAndFrameAttachments() async throws {
        guard let path = ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"] else {
            throw XCTSkip("Needs generated HEVC color fixtures")
        }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        func description(_ name: String) async throws -> CMFormatDescription {
            let asset = AVURLAsset(url: directory.appendingPathComponent(name + ".mp4"))
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let formats = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
            return try XCTUnwrap(formats.first)
        }
        let sdr = try await description("bt709")
        try VideoExporter.requireSDR(formats: [sdr, sdr])
        var pixels: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, nil, &pixels), kCVReturnSuccess)
        let image = try XCTUnwrap(pixels)
        try VideoExporter.requireSDR(format: sdr, image: image)
        let folder = try temporaryDirectory()
        let destination = folder.appendingPathComponent("existing.mp4")
        let original = Data("keep".utf8)
        try original.write(to: destination)
        for (name, tag) in [("pq-limited", kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ),
                            ("hlg-full", kCVImageBufferTransferFunction_ITU_R_2100_HLG)] {
            let hdr = try await description(name)
            XCTAssertThrowsError(try VideoExporter.requireSDR(formats: [sdr, hdr]))
            XCTAssertThrowsError(try VideoExporter.requireSDR(format: hdr, image: image))
            CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, tag, .shouldPropagate)
            XCTAssertThrowsError(try VideoExporter.requireSDR(format: sdr, image: image))
            CVBufferRemoveAttachment(image, kCVImageBufferTransferFunctionKey)
            try VideoExporter.requireSDR(format: sdr, image: image)
            let config = VideoExporter.Configuration(superResolutionEnabled: false, upscaleFactor: 1,
                frameInterpolationMultiplier: 1, imageEnhancementEnabled: false, enhancementEngine: .off,
                enhancementStrength: 0, durationLimitSeconds: nil)
            do {
                try await VideoExporter().export(source: directory.appendingPathComponent(name + ".mp4"),
                    to: destination, configuration: config) { _ in XCTFail("No work should be scheduled for HDR") }
                XCTFail("Unexpected HDR export")
            } catch VideoExportError.unsupportedSource(let reason) {
                XCTAssertTrue(reason.contains("HDR"))
            }
            XCTAssertEqual(try Data(contentsOf: destination), original)
        }
    }

    func testGPUExportPreservesFrameCountAndRotation() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("source.mp4")
        let destination = directory.appendingPathComponent("export.mp4")
        let writer = try AVAssetWriter(outputURL: source, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64, AVVideoHeightKey: 32,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoPixelAspectRatioKey: [AVVideoPixelAspectRatioHorizontalSpacingKey: 4,
                                        AVVideoPixelAspectRatioVerticalSpacingKey: 3]
        ])
        let rotation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 32, ty: 0)
        input.transform = rotation
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 32
            ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<4 {
            let deadline = Date().addingTimeInterval(10)
            while !input.isReadyForMoreMediaData, Date() < deadline {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            var buffer: CVPixelBuffer?
            let pool = try XCTUnwrap(adaptor.pixelBufferPool)
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer), kCVReturnSuccess)
            let frame = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(frame, [])
            memset(CVPixelBufferGetBaseAddress(frame), Int32(50 + index * 30),
                   CVPixelBufferGetBytesPerRow(frame) * 32)
            CVPixelBufferUnlockBaseAddress(frame, [])
            XCTAssertTrue(adaptor.append(frame, withPresentationTime: CMTime(value: Int64(index), timescale: 30)))
        }
        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        XCTAssertEqual(writer.status, .completed)
        let exporter = VideoExporter()
        let watchdog = DispatchWorkItem { exporter.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: watchdog)
        defer { watchdog.cancel() }
        try await exporter.export(source: source, to: destination, configuration: exportConfiguration) { _ in }
        let result = AVURLAsset(url: destination)
        let tracks = try await result.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let transform = try await track.load(.preferredTransform)
        XCTAssertEqual(transform, rotation)
        let formats = try await track.load(.formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        let extensions = try XCTUnwrap(CMFormatDescriptionGetExtensions(format)) as NSDictionary
        XCTAssertEqual(extensions[kCMFormatDescriptionExtension_ColorPrimaries] as? String, AVVideoColorPrimaries_ITU_R_709_2)
        let aspect = try XCTUnwrap(extensions[kCMFormatDescriptionExtension_PixelAspectRatio] as? NSDictionary)
        XCTAssertEqual((aspect[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing] as? NSNumber)?.intValue, 4)
        XCTAssertEqual((aspect[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing] as? NSNumber)?.intValue, 3)
        let reader = try AVAssetReader(asset: result)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var frames = 0
        while output.copyNextSampleBuffer() != nil { frames += 1 }
        XCTAssertEqual(frames, 4)
        XCTAssertEqual(reader.status, .completed)
    }

    func testAutomaticLocalExportUsesOneFixedSizeAndPreservesAudio() async throws {
        guard let file = ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"],
              ProcessInfo.processInfo.environment["SRV_TEST_HTTP"] != nil,
              let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device) else {
            throw XCTSkip("Requires the synthetic network fixtures and MetalFX")
        }
        let folder = try temporaryDirectory()
        let output = folder.appendingPathComponent("auto.mp4")
        var config = exportConfiguration
        config.superResolutionEnabled = true
        config.automaticScale = true
        config.imageEnhancementEnabled = true
        config.enhancementEngine = .auto
        config.enhancementStrength = 0.65
        config.durationLimitSeconds = 0.5
        try await VideoExporter().export(source: URL(fileURLWithPath: file), to: output,
                                         configuration: config) { _ in }
        let asset = AVURLAsset(url: output)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let size = try await track.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 1280, height: 720))
        XCTAssertEqual(audio.count, 1)
    }

    func testLocalInterpolationExportKeepsAudioAndFrameTimes() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SRV_TEST_HTTP"]?.hasPrefix("http://127.0.0.1:") == true,
              let file = env["SRV_TEST_PLAYBACK_FILE"], MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Needs Metal and the synthetic 24 fps fixture from script/test-network.py")
        }
        let folder = try temporaryDirectory()
        let source = URL(fileURLWithPath: file)
        for multiplier in [2, 3] {
            let destination = folder.appendingPathComponent("test-\(multiplier).mp4")
            var config = exportConfiguration
            config.frameInterpolationMultiplier = multiplier
            config.durationLimitSeconds = 0.5
            config.audioTrackIndex = 1
            let exporter = VideoExporter()
            let watchdog = DispatchWorkItem { exporter.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: watchdog)
            defer { watchdog.cancel() }
            try await exporter.export(source: source, to: destination, configuration: config) { _ in }
            let result = AVURLAsset(url: destination)
            let audio = try await result.loadTracks(withMediaType: .audio)
            XCTAssertEqual(audio.count, 1)
            let video = try await result.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(video.first)
            let reader = try AVAssetReader(asset: result)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var count = 0
            while let sample = output.copyNextSampleBuffer() {
                XCTAssertEqual(sample.presentationTimeStamp.seconds, Double(count) / Double(24 * multiplier),
                               accuracy: 0.002)
                count += 1
            }
            XCTAssertEqual(reader.status, .completed)
            // Source PTS 0 through 0.5 inclusive → 13 inputs, 12 intervals.
            XCTAssertEqual(count, 12 * multiplier + 1)
        }
    }

    func testMotionExportKeepsFractionalTimingAndLeavesShotBoundaryEmpty() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SRV_TEST_HTTP"]?.hasPrefix("http://127.0.0.1:") == true,
              let file = env["SRV_TEST_PLAYBACK_FILE"], MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Needs the synthetic loopback fixture")
        }
        let directory = try temporaryDirectory()
        let root = URL(fileURLWithPath: file).deletingLastPathComponent()
        func export(_ name: String, mode: MotionMode, length: Double) async throws -> [Double] {
            let destination = directory.appendingPathComponent(name)
            var config = exportConfiguration
            config.motionMode = mode
            config.durationLimitSeconds = length
            let exporter = VideoExporter()
            let watchdog = DispatchWorkItem { exporter.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
            defer { watchdog.cancel() }
            try await exporter.export(source: root.appendingPathComponent(name), to: destination,
                                      configuration: config) { _ in }
            let movie = AVURLAsset(url: destination)
            let audio = try await movie.loadTracks(withMediaType: .audio)
            XCTAssertEqual(audio.count, name == "clip.mp4" ? 1 : 0)
            let video = try await movie.loadTracks(withMediaType: .video)
            let reader = try AVAssetReader(asset: movie)
            let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(video.first), outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var times = [Double]()
            while let sample = output.copyNextSampleBuffer() { times.append(sample.presentationTimeStamp.seconds) }
            XCTAssertEqual(reader.status, .completed)
            XCTAssertTrue(zip(times, times.dropFirst()).allSatisfy(<))
            return times
        }
        let fractional = try await export("clip.mp4", mode: .fps60, length: 0.5)
        XCTAssertEqual(fractional.count, 31)
        for i in 0...12 {
            XCTAssertTrue(fractional.contains { abs($0 - Double(i) / 24) < 0.002 })
        }
        let shots = try await export("colors.mp4", mode: .x2, length: 3.15)
        let red = 71.0 / 24, blue = 3.0
        XCTAssertTrue(shots.contains { abs($0 - red) < 0.002 })
        XCTAssertTrue(shots.contains { abs($0 - blue) < 0.002 })
        XCTAssertFalse(shots.contains { $0 > red + 0.002 && $0 < blue - 0.002 })
        XCTAssertTrue(shots.contains { abs($0 - (blue + 1.0 / 48)) < 0.002 })
    }

    /// Offline only. Read back flashes and the start of the corresponding
    /// AAC bursts independently, without opening an audio device.
    func testMotionExportAlignsDecodedAudioBurstsWithSceneCuts() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SRV_TEST_HTTP"]?.hasPrefix("http://127.0.0.1:") == true,
              let file = env["SRV_TEST_PLAYBACK_FILE"], MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Needs the synthetic A/V marker fixture")
        }
        let source = URL(fileURLWithPath: file).deletingLastPathComponent().appendingPathComponent("offline/markers.mp4")
        let output = try temporaryDirectory().appendingPathComponent("motion.mp4")
        var config = exportConfiguration
        config.motionMode = .fps60
        let exporter = VideoExporter()
        let watchdog = DispatchWorkItem { exporter.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
        defer { watchdog.cancel() }
        try await exporter.export(source: source, to: output, configuration: config) { _ in }

        let original = AVURLAsset(url: source)
        func markers(_ asset: AVAsset, type: AVMediaType) async throws -> [Double] {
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
            // 59 source intervals give 148 samples including both endpoints.
            // Each flash suppresses two steps on entry and one on exit.
            if type == .video { XCTAssertEqual(samples, asset === original ? 60 : 142) }
            return times
        }

        for movie in [original, AVURLAsset(url: output)] {
            let video = try await markers(movie, type: .video)
            let audio = try await markers(movie, type: .audio)
            XCTAssertEqual(video.count, 2)
            XCTAssertEqual(audio.count, 2)
            for ((flash, pulse), expected) in zip(zip(video, audio), [0.5, 2.0]) {
                XCTAssertEqual(flash, expected, accuracy: 0.002)
                XCTAssertEqual(pulse, flash, accuracy: 0.003)
            }
            print("MARKERS source=\(movie === original) flashes=\(video) bursts=\(audio)")
        }
    }

    func testCancelledSubtitleRunDoesNotStartRecognition() async throws {
        let generator = SubtitleGenerator()
        generator.cancel()
        do {
            _ = try await generator.generate(for: URL(fileURLWithPath: "/missing-audio.m4a"),
                                             locale: Locale(identifier: "en-US"), totalDuration: 1) { _ in }
            XCTFail("A cancelled run must not restart recognition")
        } catch is CancellationError { }
    }

    func testEnhancementStrengthBlendsPixelsOnGPU() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let library = Renderer.loadShaderLibrary(device: device)
        let enhancer = try XCTUnwrap(EnhancementProcessor(device: device, library: library))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                 width: 2, height: 2, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .shaderWrite]
        let original = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let enhanced = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let result = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let dark = [UInt8](repeating: 0, count: 16)
        let bright = [UInt8](repeating: 200, count: 16)
        dark.withUnsafeBytes { original.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0,
                                                withBytes: $0.baseAddress!, bytesPerRow: 8) }
        bright.withUnsafeBytes { enhanced.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0,
                                                  withBytes: $0.baseAddress!, bytesPerRow: 8) }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        let mixed = try XCTUnwrap(enhancer.blend(original: original, enhanced: enhanced,
                                               strength: 0.25, commandBuffer: commands))
        let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
        blit.copy(from: mixed, to: result)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertEqual(commands.status, .completed)
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes.withUnsafeMutableBytes {
            result.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0)
        }
        for offset in stride(from: 0, to: 16, by: 4) {
            XCTAssertEqual(Double(bytes[offset]), 50, accuracy: 1)
            XCTAssertEqual(Double(bytes[offset + 1]), 50, accuracy: 1)
            XCTAssertEqual(Double(bytes[offset + 2]), 50, accuracy: 1)
            XCTAssertEqual(bytes[offset + 3], 255)
        }
    }

    func testSubtitleLookupHandlesBoundariesGapsAndSeeking() {
        let timeline = SubtitleTimeline(cues: [
            SubtitleCue(startTime: 1, endTime: 2, text: "first"),
            SubtitleCue(startTime: 4, endTime: 5, text: "second")
        ])
        XCTAssertNil(timeline.text(at: 0))
        XCTAssertEqual(timeline.text(at: 1), "first")
        XCTAssertEqual(timeline.text(at: 2), "first")
        XCTAssertNil(timeline.text(at: 3))
        XCTAssertEqual(timeline.text(at: 4.5), "second")
        XCTAssertEqual(timeline.text(at: 1.5), "first")
        XCTAssertNil(timeline.text(at: 6))
        XCTAssertNil(timeline.text(at: .nan))
    }

    func testSubtitleLookupPreservesFirstActiveOverlappingCue() {
        let cues = [
            SubtitleCue(startTime: 0, endTime: 10, text: "long"),
            SubtitleCue(startTime: 2, endTime: 3, text: "short"),
            SubtitleCue(startTime: 9, endTime: 12, text: "last")
        ]
        let timeline = SubtitleTimeline(cues: cues)
        for step in 0...130 {
            let time = Double(step) / 10
            XCTAssertEqual(timeline.text(at: time),
                           cues.first { time >= $0.startTime && time <= $0.endTime }?.text)
        }
        XCTAssertNil(SubtitleTimeline(cues: []).text(at: 1))
    }

    func testAudioExtractionKeepsSelectedTrackAndWAVFormat() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("input.mkv")
        let arguments = directory.appendingPathComponent("arguments.txt")
        try Data("source".utf8).write(to: source)
        let ffmpeg = try executable(in: directory, name: "ffmpeg", body: """
        printf '%s\\n' "$@" > '\(arguments.path)'
        for destination do :; done
        printf media > "$destination"
        """)
        let importer = MediaImporter(executableResolver: { $0 == "ffmpeg" ? ffmpeg : nil })
        let output = try await importer.extractAudio(from: source, audioStreamIndex: 2) { _ in }
        defer { try? FileManager.default.removeItem(at: output) }
        XCTAssertEqual(output.pathExtension, "wav")
        let invocation = try String(contentsOf: arguments, encoding: .utf8)
        XCTAssertTrue(invocation.contains("0:a:2"))
        XCTAssertTrue(invocation.contains("pcm_s16le"))
        XCTAssertEqual(try Data(contentsOf: output), Data("media".utf8))
    }
}
