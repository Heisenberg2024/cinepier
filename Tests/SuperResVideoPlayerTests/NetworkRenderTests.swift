import Darwin
import MetalKit
import XCTest
import SuperResCore
@testable import SuperResVideoPlayer

/// Fixed-size counters. No frame texture or command buffer escapes its completion.
private final class GPUFrames: @unchecked Sendable {
    struct Sample {
        var serial: UInt64 = 0
        var inputs = 0, metalFX = 0, warp = 0, completed = 0, errors = 0
        var timed = 0, seconds = 0.0
        var width = 0, height = 0
    }
    private let lock = NSLock()
    private var total = Sample()

    func record(_ frame: Renderer.CompletedFrame) {
        lock.lock()
        defer { lock.unlock() }
        guard frame.succeeded else { total.errors += 1; return }
        total.completed += 1
        if frame.inputSerial > total.serial {
            total.serial = frame.inputSerial
            total.inputs += 1
        }
        if frame.generated == .metalFX { total.metalFX += 1 }
        if frame.generated == .warp { total.warp += 1 }
        if let seconds = frame.gpuSeconds {
            total.seconds += seconds
            total.timed += 1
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

extension NetworkPlaybackTests {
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
        let renderer = Renderer(device: device, playerViewModel: model) { frames.record($0) }
        let view = makeView(device, width: 640, height: 360)
        model.load(try MediaSource(network: base + "/clip.mp4"))
        try await waitFor("initial frame") { model.mpv.latestFrame != nil }
        try await waitFor("warp completion", timeout: 8) {
            renderer.sync(with: model)
            renderer.draw(in: view)
            return frames.snapshot.warp > 2 && model.pipelineStatus?.contains("Classic") == true
        }
        XCTAssertEqual(frames.snapshot.metalFX, 0)
        model.load(try MediaSource(network: base + "/clip.webm"))
        model.frameInterpolationMultiplier = 1
        try await waitFor("replacement frame on GPU") {
            renderer.sync(with: model)
            renderer.draw(in: view)
            return frames.snapshot.width == 320
        }
        XCTAssertEqual(frames.snapshot.errors, 0)
        XCTAssertEqual(model.mpv.interpolationDelay, 0, accuracy: 0.002)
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
        let view = makeView(device, width: 1920, height: 1080)
        model.imageEnhancementEnabled = true
        model.enhancementEngine = .neural
        model.enhancementStrength = 0.6
        model.superResolutionEnabled = true
        model.upscaleFactor = 1.5
        model.frameInterpolationMultiplier = 2
        let renderer = Renderer(device: device, playerViewModel: model) { frames.record($0) }
        model.load(try MediaSource(network: base + "/continuous.mp4"), remember: false)
        try await waitFor("continuous movie", timeout: 10) { model.isPlaying && model.mpv.latestFrame != nil }
        let start = CACurrentMediaTime()
        let first = model.mpv.playbackTime
        var next = start, lastReport = start, lastSample = start
        var previous = GPUFrames.Sample()
        var maxSync = 0.0, syncCount = 0, sumSync = 0.0
        var count = 0, lastPosition = first
        var footprints = [Int]()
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
                renderer.draw(in: view)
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
            if now - lastReport >= (seconds >= 180 ? 60 : 5) || finished {
                let sample = frames.snapshot
                let interval = now - lastReport
                let measured = sample.timed - previous.timed
                let gpu = measured > 0 ? String(format: "%.3f", (sample.seconds - previous.seconds) * 1000 / Double(measured)) : "N/A"
                let footprint = try XCTUnwrap(physicalFootprint())
                footprints.append(footprint)
                let data = model.metrics
                let drops = [data.decoderDrops, data.outputDrops].map { $0.map(String.init) ?? "N/A" }.joined(separator: "/")
                let sync = syncCount > 0 ? String(format: "%.2f/%.2f", sumSync * 1000 / Double(syncCount), maxSync * 1000) : "N/A"
                let rates = String(format: "%.2f/%.2f/%.2f", Double(sample.inputs - previous.inputs) / interval,
                                   Double(sample.metalFX + sample.warp - previous.metalFX - previous.warp) / interval,
                                   Double(sample.completed - previous.completed) / interval)
                let line = "SOAK t=\(Int(elapsed)) media=\(Int(position)) input/synth/submitsPerSec=\(rates) " +
                    "gpuMs=\(gpu) footprintMiB=\(footprint) metalMiB=\(device.currentAllocatedSize >> 20) " +
                    "dropsDec/Out=\(drops) avAbsMean/MaxMs=\(sync) cacheSec=\(data.bufferSeconds.map { String(format: "%.1f", $0) } ?? "N/A") " +
                    "cachedBytes=\(data.totalBytes.map(String.init) ?? "N/A") errors=\(sample.errors)\n"
                FileHandle.standardOutput.write(Data(line.utf8))
                previous = sample
                lastReport = now
                count += 1
            }
            if finished { break }
            next = max(next + 1.0 / 60, CACurrentMediaTime() + 0.0005)
            try await Task.sleep(for: .seconds(max(0.0005, next - CACurrentMediaTime())))
        }
        let sample = frames.snapshot
        print("SOAK completed inputs=\(sample.inputs) MetalFX=\(sample.metalFX) warp=\(sample.warp) buffers=\(sample.completed) reports=\(count)")
        XCTAssertEqual(model.retryAttempt, 0)
        XCTAssertGreaterThan(syncCount, 0)
        XCTAssertGreaterThan(sample.timed, 0)
        XCTAssertGreaterThan(sample.metalFX + sample.warp, 0)
        XCTAssertEqual(sample.errors, 0)
        XCTAssertEqual(sample.width, 1920)
        XCTAssertEqual(sample.height, 1080)
        if footprints.count >= 10 {
            let early = footprints.dropFirst(2).prefix(3).sorted()[1]
            let late = footprints.suffix(3).sorted()[1]
            print("SOAK warm-to-end physical footprint change \(late - early) MiB")
            XCTAssertLessThan(late - early, 128, "Investigate sustained post-warm-up growth")
        }
    }

    private func makeView(_ device: MTLDevice, width: Int, height: Int) -> MTKView {
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: width, height: height), device: device)
        view.isPaused = true
        view.colorPixelFormat = PipelineFormat.drawable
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
