import MetalKit
import SuperResCore
import XCTest
@testable import SuperResVideoPlayer

/// Opt-in only. Copy a single row of the app's own drawable before
/// presentation, and publish it only for a nonzero presentation timestamp.
/// This measures output to the compositor, not panel luminance.
final class ColorProbe: @unchecked Sendable {
    struct Sample {
        let generation: UInt64
        let snapshot: SurfaceColorState.Snapshot
        let format: MTLPixelFormat
        let gray: [Double]
        let presented: Double
    }
    private let lock = NSLock()
    private var current: Sample?
    var sample: Sample? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func capture(_ commands: MTLCommandBuffer, _ drawable: CAMetalDrawable,
                 _ snapshot: SurfaceColorState.Snapshot, _ generation: UInt64) {
        let target = drawable.texture
        let format = target.pixelFormat
        let width = target.width
        let stride = ((width * (format == .rgba16Float ? 8 : 4) + 255) / 256) * 256
        guard let row = target.device.makeBuffer(length: stride, options: .storageModeShared),
              let copy = commands.makeBlitCommandEncoder() else { return }
        copy.copy(from: target, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: target.height / 2, z: 0),
                  sourceSize: MTLSize(width: width, height: 1, depth: 1),
                  to: row, destinationOffset: 0, destinationBytesPerRow: stride, destinationBytesPerImage: stride)
        copy.endEncoding()
        drawable.addPresentedHandler { [weak self] item in
            guard item.presentedTime > 0, let self else { return }
            let gray = (0..<5).map { index -> Double in
                let x = (index * 2 + 1) * width / 16
                if format == .rgba16Float {
                    return Double(row.contents().load(fromByteOffset: x * 8, as: Float16.self))
                }
                return Double(row.contents().load(fromByteOffset: x * 4, as: UInt32.self) & 1023) / 1023
            }
            self.lock.lock()
            defer { self.lock.unlock() }
            if item.presentedTime > self.current?.presented ?? 0 {
                self.current = Sample(generation: generation, snapshot: snapshot, format: format,
                                      gray: gray, presented: item.presentedTime)
            }
        }
    }
}

extension NetworkPlaybackTests {
    func testColorWindowAcrossDisplays() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["SRV_COLOR_DISPLAYS"], ["window", "fullscreen"].contains(mode) else {
            throw XCTSkip("Opt in with python3 script/test-network.py --color-displays")
        }
        let base = try server()
        let directory = URL(fileURLWithPath: try XCTUnwrap(env["SRV_TEST_PLAYBACK_FILE"])).deletingLastPathComponent()
        let app = NSApplication.shared
        let fullscreen = mode == "fullscreen"
        let originalPolicy = app.activationPolicy()
        let transitions = DisplayTransitions()
        if fullscreen, !app.setActivationPolicy(.regular) { throw XCTSkip("No interactive login session") }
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
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let probe = ColorProbe()
        let frames = GPUFrames()
        let renderer = Renderer(device: device, playerViewModel: model,
                                observePresentation: { frames.presented($0) }, observeFrame: { frames.record($0) },
                                inspectDrawable: { probe.capture($0, $1, $2, $3) })
        let view = VideoSurface(frame: CGRect(x: 0, y: 0, width: 320, height: 180), device: device)
        view.renderer = renderer
        view.model = model
        view.framebufferOnly = false
        view.colorPixelFormat = PipelineFormat.drawable
        view.delegate = renderer
        view.preferredFramesPerSecond = 30
        let panel: NSWindow
        if fullscreen {
            panel = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable],
                             backing: .buffered, defer: false, screen: first)
            panel.collectionBehavior = .fullScreenPrimary
            panel.delegate = transitions
        } else {
            panel = NSPanel(contentRect: view.frame, styleMask: [.nonactivatingPanel, .titled],
                            backing: .buffered, defer: false, screen: first)
            panel.level = .floating
            panel.ignoresMouseEvents = true
        }
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.title = "SuperResVideoPlayer — Color test"
        panel.contentView = view
        defer {
            view.isPaused = true
            view.delegate = nil
            view.detach()
            panel.orderOut(nil)
            panel.close()
        }
        panel.orderFrontRegardless()
        view.isPaused = false
        let layer = try XCTUnwrap(view.layer as? CAMetalLayer)
        for name in fullscreen ? [] : ["pq-limited", "bt709", "hlg-full", "display-p3"] {
            let remote = name == "hlg-full" || name == "display-p3"
            let hdr = name == "pq-limited" || name == "hlg-full"
            model.imageMode = hdr ? .neural : .off
            model.resolutionMode = hdr ? .x15 : .off
            model.motionMode = hdr ? .x2 : .off
            let file = name + ".mp4"
            let source = try remote ? MediaSource(network: base + "/" + file)
                : MediaSource(file: directory.appendingPathComponent(file))
            model.load(source, remember: false, startPaused: true)
            try await waitFor(file) { model.isLoaded && !model.isPlaying && model.mpv.latestFrame != nil && model.colorInfo != nil }
            renderer.sync(with: model)
            view.requestColorUpdate()
            let frame = try XCTUnwrap(model.mpv.latestFrame)
            // No re-sync or redraw requests while the paused window is moved.
            // The surface must detect the destination screen by itself.
            for screen in screens + (hdr && screens.count > 1 ? [first] : []) {
                let id = try XCTUnwrap(screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber).uint32Value
                let role = CGDisplayIsBuiltin(id) != 0 ? "internal" : "external"
                let bounds = screen.visibleFrame
                let rect = NSRect(x: bounds.midX - 160, y: bounds.midY - 90, width: 320, height: 180)
                panel.setFrame(panel.frameRect(forContentRect: rect), display: true)
                let potential = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
                let preferences: [HDRPreference] = hdr && potential > 1.05 ? [.auto, .sdr, .auto] : [.auto]
                for preference in preferences {
                    let since = CACurrentMediaTime()
                    if model.hdrPreference != preference {
                        model.hdrPreference = preference
                        view.requestColorUpdate()
                    }
                    let edr = hdr && preference == .auto && potential > 1.05
                    let target: DisplayColor.Target = edr ? .linearP3 : (name == "bt709" ? .sRGB : .displayP3)
                    try await waitFor("presented \(name) \(role) \(target)") {
                        guard let sample = probe.sample, sample.presented > since,
                              sample.generation == frame.generation, sample.snapshot.screen == id,
                              sample.snapshot.color.target == target, sample.snapshot.color == model.actualOutput,
                              view.colorState.isCurrent(sample.snapshot), model.currentPicture != nil else { return false }
                        // EDR may remain at 1 when macOS limits headroom.
                        return !edr || sample.snapshot.color.extended || CACurrentMediaTime() - since > 2.5
                    }
                    if edr {
                        // Two changes may coalesce into a single SwiftUI pass.
                        model.hdrPreference = .sdr
                        model.hdrPreference = .auto
                        view.requestColorUpdate()
                        try await Task.sleep(for: .milliseconds(60))
                        XCTAssertNotNil(model.actualOutput)
                    }
                    let sample = try XCTUnwrap(probe.sample)
                    let color = sample.snapshot.color
                    XCTAssertEqual(sample.format, target.format)
                    XCTAssertEqual(view.colorPixelFormat, target.format)
                    XCTAssertEqual(layer.pixelFormat, target.format)
                    XCTAssertEqual(layer.colorspace?.name as String?, target.space as String)
                    XCTAssertEqual(layer.wantsExtendedDynamicRangeContent, edr)
                    XCTAssertEqual(model.mpv.latestFrame?.generation, frame.generation)
                    XCTAssertFalse(model.isPlaying)
                    XCTAssertEqual(model.currentPicture?.plan, .original)
                    XCTAssertEqual(model.mpv.interpolationDelay, 0)
                    XCTAssertEqual(model.hdrNotice != nil, hdr)
                    let current = screen.maximumExtendedDynamicRangeColorComponentValue
                    if !edr { XCTAssertEqual(color.headroom, 1) }
                    if edr && current > 1.1 { XCTAssertTrue(color.extended) }
                    var error = 0.0
                    for (index, observed) in sample.gray.enumerated() {
                        let v = Double(index) / 4
                        let expected: Double
                        if hdr {
                            let linear = ColorReference.reference(v, pq: name == "pq-limited", limit: color.headroom)
                            expected = edr ? linear : ColorReference.srgb(linear)
                        } else {
                            expected = name == "bt709" ? ColorReference.srgb(pow(v, 2.4)) : v
                        }
                        error = max(error, abs(observed - expected))
                        XCTAssertEqual(observed, expected, accuracy: 0.005 + 0.007 * expected, "\(name) \(index)")
                    }
                    print("COLORWINDOW \(source.kind.rawValue) \(name) screen=\(role) preference=\(preference.rawValue) " +
                          "target=\(target) potential=\(potential) current=\(current) headroom=\(color.headroom) " +
                          "white=\(sample.gray[4]) error=\(error) presented=\(sample.presented)")
                }
            }
            if name == "pq-limited" {
                let prior = try XCTUnwrap(view.colorState.snapshot)
                panel.orderOut(nil)
                try await waitFor("fully occluded paused panel") { !panel.occlusionState.contains(.visible) }
                try await waitFor("occlusion invalidates presentation and output") {
                    view.colorState.snapshot == nil && model.actualOutput == nil
                }
                view.didPresent(prior, generation: frame.generation)
                XCTAssertNil(model.actualOutput)
                model.hdrPreference = .sdr
                view.requestColorUpdate()
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertNil(view.colorState.snapshot)
                let start = CACurrentMediaTime()
                panel.orderFrontRegardless()
                try await waitFor("fresh SDR presentation of the paused picture") {
                    guard let snapshot = view.colorState.snapshot, let latest = probe.sample else { return false }
                    return snapshot.revision != prior.revision && snapshot.preference == .sdr &&
                        snapshot.color.target == .displayP3 && model.actualOutput == snapshot.color &&
                        latest.snapshot == snapshot && latest.presented >= start
                }
                XCTAssertEqual(try XCTUnwrap(probe.sample).gray[4], 1, accuracy: 0.002)
                XCTAssertFalse(model.isPlaying)
                XCTAssertEqual(model.mpv.latestFrame?.inputSerial, frame.inputSerial)
                // Use a private center. Only the manual study observes the
                // Mac actually sleeping. Test both orders and delayed UI work.
                let events = NotificationCenter()
                view.observePower(using: events)
                for systemFirst in [true, false] {
                    let old = try XCTUnwrap(view.colorState.snapshot)
                    events.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
                    events.post(name: NSWorkspace.willSleepNotification, object: nil)
                    events.post(name: systemFirst ? NSWorkspace.didWakeNotification : NSWorkspace.screensDidWakeNotification,
                                object: nil)
                    // A SwiftUI move can temporarily take the same view out
                    // of the window between the two wake notifications.
                    panel.contentView = nil
                    panel.contentView = view
                    view.requestColorUpdate()
                    try await Task.sleep(for: .milliseconds(150))
                    XCTAssertNil(view.colorState.snapshot)
                    view.didPresent(old, generation: frame.generation)
                    XCTAssertNil(model.actualOutput)
                    let resume = CACurrentMediaTime()
                    events.post(name: systemFirst ? NSWorkspace.screensDidWakeNotification : NSWorkspace.didWakeNotification,
                                object: nil)
                    try await waitFor("new paused presentation after both wake events") {
                        guard let sample = probe.sample else { return false }
                        return sample.presented > resume && sample.snapshot.visibilityID != old.visibilityID &&
                            view.colorState.isCurrent(sample.snapshot) && sample.snapshot.color == model.actualOutput
                    }
                    XCTAssertEqual(model.mpv.latestFrame?.inputSerial, frame.inputSerial)
                    XCTAssertFalse(model.isPlaying)
                    XCTAssertEqual(try XCTUnwrap(probe.sample).gray[4], 1, accuracy: 0.002)
                }
                view.observePower(using: NSWorkspace.shared.notificationCenter)
                model.hdrPreference = .auto
            }
        }

        if !fullscreen {
            try await checkPlayingTransitions(model, view, renderer, probe, base: base, screen: first, panel: panel)
        }

        model.hdrPreference = .auto
        model.imageMode = .neural
        model.resolutionMode = .x2
        model.motionMode = .auto
        model.compareMode = .leftRight
        view.preferredFramesPerSecond = 60
        model.load(try MediaSource(network: base + "/pq-uhd.mp4"), remember: false)
        try await waitFor("4K60 PQ stream") { model.isPlaying && model.mpv.latestFrame?.color?.gamma == "pq" }
        let generation = try XCTUnwrap(model.mpv.latestFrame).generation
        let updates = Task { @MainActor in
            while !Task.isCancelled {
                renderer.sync(with: model)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { updates.cancel() }
        renderer.sync(with: model)
        view.requestColorUpdate()
        if !fullscreen {
            try await waitFor("presented PQ stream") {
                probe.sample?.generation == generation && model.actualOutput != nil
            }
            panel.orderOut(nil)
            try await waitFor("occluded playing panel stops requesting drawables") {
                !panel.occlusionState.contains(.visible) && view.colorState.snapshot == nil
            }
            // Drain the existing command buffers. Playback must continue
            // without encoding invisible pictures or suspending libmpv.
            try await Task.sleep(for: .milliseconds(150))
            let baseline = frames.snapshot.completed
            let position = model.mpv.playbackTime
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(frames.snapshot.completed, baseline)
            XCTAssertGreaterThan(model.mpv.playbackTime - position, 0.25)
            XCTAssertTrue(model.isPlaying)
            let start = CACurrentMediaTime()
            panel.orderFrontRegardless()
            try await waitFor("playing panel presents after becoming visible") {
                guard let current = probe.sample else { return false }
                return current.generation == generation && current.presented > start && model.actualOutput != nil
            }
            try await waitFor("one clean measurement interval after a hidden stream") {
                guard let sample = model.currentMotion else { return false }
                return sample.sampledAt > start && sample.interval >= 1
            }
            let sample = try XCTUnwrap(model.currentMotion)
            XCTAssertLessThan(sample.missed, 5, "The hidden interval does not count as a missed frame burst")
            XCTAssertGreaterThan(sample.inputs, 54)
            print("VISIBLE resumed=true clockContinued=true inputs=\(sample.inputs) missed=\(sample.missed)")
        }
        for screen in screens {
            let id = try XCTUnwrap(screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber).uint32Value
            let role = CGDisplayIsBuiltin(id) != 0 ? "internal" : "external"
            let bounds = screen.visibleFrame
            let rect = NSRect(x: bounds.midX - 400, y: bounds.midY - 225, width: 800, height: 450)
            panel.setFrame(panel.frameRect(forContentRect: rect), display: true)
            if fullscreen {
                app.activate()
                panel.makeKeyAndOrderFront(nil)
                try await waitFor("visible window") { panel.screen == screen && panel.occlusionState.contains(.visible) }
                panel.toggleFullScreen(nil)
                try await waitFor("native HDR fullscreen") {
                    transitions.isFullScreen && panel.styleMask.contains(.fullScreen) && panel.screen == screen
                }
            }
            let target: DisplayColor.Target = screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.05
                ? .linearP3 : .displayP3
            try await waitFor("4K60 color on \(role)", timeout: 10) {
                guard let sample = probe.sample, sample.generation == generation, sample.snapshot.screen == id,
                      sample.snapshot.color.target == target, model.actualOutput == sample.snapshot.color,
                      model.currentMotion?.plan.displayHz == 60 else { return false }
                return panel.screen == screen && panel.occlusionState.contains(.visible)
            }
            try await Task.sleep(for: .seconds(1.5))
            let before = frames.snapshot
            let start = CACurrentMediaTime()
            try await Task.sleep(for: .seconds(3))
            let end = frames.snapshot
            let elapsed = CACurrentMediaTime() - start
            let sample = try XCTUnwrap(probe.sample)
            let picture = try XCTUnwrap(model.currentPicture)
            let motion = try XCTUnwrap(model.currentMotion)
            let headroom = sample.snapshot.color.headroom
            XCTAssertEqual(sample.snapshot.color.target, target)
            XCTAssertEqual(sample.snapshot.screen, id)
            XCTAssertEqual(sample.generation, generation)
            XCTAssertEqual(sample.format, target.format)
            XCTAssertEqual(sample.gray[4], headroom, accuracy: 0.008 * headroom)
            XCTAssertEqual(picture.input, PixelSize(3840, 2160))
            XCTAssertEqual(picture.plan, .original)
            XCTAssertEqual(motion.nominalFPS, 60, accuracy: 0.1)
            XCTAssertEqual(motion.plan.targetFPS, 60, accuracy: 0.1)
            XCTAssertEqual(motion.flow.requests, 0)
            XCTAssertEqual(motion.timing.uploadBytes, 0)
            XCTAssertEqual(motion.timing.surfaceDrops, 0)
            XCTAssertEqual(model.mpv.interpolationDelay, 0)
            XCTAssertEqual(end.errors, 0)
            XCTAssertEqual(end.syntheticPresentations, before.syntheticPresentations)
            let real = Double(end.realPresentations - before.realPresentations) / elapsed
            let inputs = Double(end.inputs - before.inputs) / elapsed
            let repeatRate = Double(end.repeatedPresentations - before.repeatedPresentations) / elapsed
            XCTAssertGreaterThan(inputs, 55)
            XCTAssertGreaterThan(real, 55)
            let av = try XCTUnwrap(model.metrics.avSync)
            XCTAssertLessThan(abs(av), 0.1)
            let sw = try XCTUnwrap(motion.timing.softwareRender.mean)
            let gpu = try XCTUnwrap(motion.frames.gpu.mean)
            let delay = try XCTUnwrap(motion.frames.submitToPresent.mean)
            let extent = "\(Int(view.drawableSize.width))x\(Int(view.drawableSize.height))"
            print("HDR60 layout=\(mode) screen=\(role) drawable=\(extent) target=\(target) headroom=\(headroom) " +
                  "white=\(sample.gray[4]) input=\(inputs) real=\(real) repeated=\(repeatRate) " +
                  "swMs=\(sw * 1000) gpuMs=\(gpu * 1000) displayMs=\(delay * 1000) avMs=\(av * 1000) " +
                  "uploadBytes=\(motion.timing.uploadBytes) poolDrops=\(motion.timing.surfaceDrops ?? 0)")
            if fullscreen {
                panel.toggleFullScreen(nil)
                try await waitFor("leave HDR fullscreen") {
                    !transitions.isFullScreen && !panel.styleMask.contains(.fullScreen)
                }
            }
        }
    }

    private func checkPlayingTransitions(_ model: PlayerViewModel, _ view: VideoSurface,
                                         _ renderer: Renderer, _ probe: ColorProbe, base: String,
                                         screen: NSScreen, panel: NSWindow) async throws {
        let bounds = screen.visibleFrame
        let rect = NSRect(x: bounds.midX - 160, y: bounds.midY - 90, width: 320, height: 180)
        panel.setFrame(panel.frameRect(forContentRect: rect), display: true)
        let screenID = try XCTUnwrap(screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber).uint32Value
        model.motionMode = .auto
        model.imageMode = .off
        model.resolutionMode = .off
        view.preferredFramesPerSecond = min(120, screen.maximumFramesPerSecond)
        model.load(try MediaSource(network: base + "/switch.ts"), remember: false)
        try await waitFor("mixed HEVC stream") { model.isPlaying && model.mpv.latestFrame != nil }
        var signals: [String] = []
        var generations: Set<UInt64> = []
        let end = CACurrentMediaTime() + 9
        while model.isPlaying && CACurrentMediaTime() < end {
            renderer.sync(with: model)
            view.requestColorUpdate()
            try await Task.sleep(for: .milliseconds(20))
            guard let value = probe.sample, value.snapshot.screen == screenID,
                  let signal = value.snapshot.input.signal,
                  view.colorState.isCurrent(value.snapshot),
                  value.generation == model.mpv.latestFrame?.generation,
                  model.actualOutput == value.snapshot.color else { continue }
            let target = value.snapshot.color
            let linear = signal.transfer.hdr
                ? ColorReference.reference(0.5, pq: signal.transfer == .pq, limit: target.headroom) : pow(0.5, 2.4)
            let expected = target.target == .linearP3 ? linear : ColorReference.srgb(linear)
            XCTAssertEqual(value.gray[2], expected, accuracy: 0.006, "\(signal.transfer)")
            if generations.insert(value.generation).inserted {
                signals.append(String(describing: signal.transfer))
                print("COLORCHANGE transfer=\(signal.transfer) target=\(target.target) gray=\(value.gray[2]) expected=\(expected)")
            }
            if !signal.transfer.hdr { XCTAssertEqual(target.target, .sRGB) }
        }
        XCTAssertEqual(signals, ["bt1886", "pq", "hlg", "pq", "hlg", "bt1886"])
        XCTAssertEqual(model.mpv.latestFrame?.boundarySkips, 10)
    }
}
