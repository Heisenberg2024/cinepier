import Darwin
import MetalKit
import MetalFX
import XCTest
import SuperResCore
@testable import SuperResVideoPlayer

/// Fixed-size counters. No frame texture or command buffer escapes its completion.
private final class GPUFrames: @unchecked Sendable {
    struct Sample {
        var serial: UInt64 = 0
        var inputs = 0, metalFX = 0, warp = 0, completed = 0, errors = 0
        var timed = 0, seconds = 0.0
        var reused = 0
        var width = 0, height = 0
    }
    private let lock = NSLock()
    private var total = Sample()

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
        try await waitForSize(1280)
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
        let renderer = Renderer(device: device, playerViewModel: model) { frames.record($0) }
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
        let renderer = Renderer(device: device, playerViewModel: model) { frames.record($0) }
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

    func testReleaseWorkingSetOnCloseAndReopen() async throws {
        let base = try server()
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Needs MetalFX") }
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model) { frames.record($0) }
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
        view.delegate = renderer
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
                view.draw()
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
        let renderer = Renderer(device: device, playerViewModel: model) { frames.record($0) }
        view.delegate = renderer
        let cadence = mode == "motion" ? 120.0 : 60.0
        let modes: [String]
        switch mode {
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
            for source in sources {
                for effects in modes {
                    let id = "\(source.isStream ? "http" : "local") \(spec) \(effects)"
                    model.imageEnhancementEnabled = effects.contains("neural")
                    model.enhancementEngine = .neural
                    model.enhancementStrength = 0.6
                    model.superResolutionEnabled = effects.contains("sr")
                    model.upscaleFactor = 1.5
                    model.frameInterpolationMultiplier = effects.contains("fi") ? 2 : 1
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
                    let line = "MATRIX \(id) input=\(measurement(actual)) synth=\(measurement(generated)) " +
                        "completed=\(measurement(completed)) gpuMs=\(measurement(gpu)) avPeakMs=\(measurement(peakAV)) " +
                        "drops=\(drops.map(String.init) ?? "N/A") decoderDrops=\(model.metrics.decoderDrops.map(String.init) ?? "N/A") " +
                        "cacheSec=\(measurement(model.metrics.bufferSeconds)) footprintMiB=\(try XCTUnwrap(physicalFootprint())) " +
                        "metalMiB=\(device.currentAllocatedSize >> 20) metalFXFrames=\(final.metalFX - initial.metalFX) " +
                        "warpFrames=\(final.warp - initial.warp) output=\(final.width)x\(final.height)\n"
                    FileHandle.standardOutput.write(Data(line.utf8))
                    XCTAssertGreaterThan(actual, 0, id)
                    XCTAssertGreaterThan(completed, 0, id)
                    XCTAssertEqual(final.errors, 0, id)
                    XCTAssertEqual(model.retryAttempt, 0, id)
                    XCTAssertNil(model.playbackErrorMessage, id)
                    XCTAssertGreaterThan(model.mpv.playbackTime, 2, id)
                    if !effects.contains("fi") { XCTAssertEqual(generated, 0, id) }
                    let scaled = effects.contains("sr") && MTLFXSpatialScalerDescriptor.supportsDevice(device)
                    let expectedHeight = scaled ? descriptor[0] * 3 / 2 : descriptor[0]
                    XCTAssertEqual(final.height, expectedHeight, id)
                    XCTAssertEqual(final.width, expectedHeight * 16 / 9, id)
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
private final class DisplayTransitions: NSObject, NSWindowDelegate {
    var isFullScreen = false
    func windowDidEnterFullScreen(_ notification: Notification) { isFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { isFullScreen = false }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { XCTFail("AppKit refused fullscreen") }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { XCTFail("AppKit refused fullscreen exit") }
}

extension NetworkPlaybackTests {
    /// The window test uses a non-activating panel. The separate fullscreen
    /// command opts into a temporary native fullscreen Space per display.
    func testWindowAcrossDisplays() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let modeName = env["SRV_WINDOW_TEST"], ["window", "fullscreen"].contains(modeName) else {
            throw XCTSkip("Opt in with python3 script/test-network.py --displays")
        }
        let base = try server()
        let fullscreen = modeName == "fullscreen"
        let app = NSApplication.shared
        let originalPolicy = app.activationPolicy()
        if fullscreen {
            guard app.setActivationPolicy(.regular) else { throw XCTSkip("No interactive login session") }
        }
        // SwiftPM runs XCTest without an AppKit event loop. Native Space
        // transitions require dispatching this process's WindowServer events.
        let transitions = DisplayTransitions()
        var events: Task<Void, Never>?
        if fullscreen && !app.isRunning {
            app.finishLaunching()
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
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model) { frames.record($0) }
        let draws = WindowDraws(renderer)
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 800, height: 450), device: device)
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
        }
        panel.title = "SuperResVideoPlayer — Display test"
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = view
        defer {
            view.isPaused = true
            view.delegate = nil
            panel.orderOut(nil)
            panel.close()
        }
        model.imageEnhancementEnabled = true
        model.enhancementEngine = .neural
        model.enhancementStrength = 0.6
        model.superResolutionEnabled = true
        model.upscaleFactor = 1.5
        model.frameInterpolationMultiplier = 2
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
                try await Task.sleep(for: .seconds(1))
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
                print("WINDOW \(source.kind.rawValue) \(role) layout=\(modeName) mode=\(mode.pixelWidth)x\(mode.pixelHeight) maxHz=\(screen.maximumFramesPerSecond) backing=\(screen.backingScaleFactor) drawable=\(Int(size.width))x\(Int(size.height)) input=\(rate(inputs)) synth=\(rate(synth)) completed=\(rate(completed)) presented=\(rate(shown)) skippedCallbacks=\(skipped) gpuMs=\(gpu) avMs=\(av)")
                XCTAssertEqual(view.convertToBacking(view.bounds).size, size)
                XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
                XCTAssertEqual(model.retryAttempt, 0)
                XCTAssertEqual(final.errors, 0)
                XCTAssertEqual(final.height, 1080)
                XCTAssertGreaterThan(inputs, 0)
                XCTAssertGreaterThan(shown, 0)
                XCTAssertGreaterThan(model.mpv.playbackTime - position, 2)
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
}
