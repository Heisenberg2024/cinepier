import AppKit
import Combine
import Darwin
import MetalKit
import SuperResCore

/// Compiled only by test-window-soak.py in a temporary copy of the app.
/// Read the existing motion windows. Do not schedule extra draws or wait
/// for command buffers in the measurement path.
@MainActor
enum ScreenPlaybackStudy {
    private static var token: AnyCancellable?
    private static var visibleToken: NSObjectProtocol?
    private static var total = 0.0
    private static var finished = false
    private static var last = 0.0
    private static var start = 0.0
    private static var records = 0
    private static var nextMemory = 60.0
    private static var powerObservers: [NSObjectProtocol] = []
    private static var armedAt: Double?
    private static var beforeSurface: UUID?
    private static var beforeLoad: UInt64?
    private static var beforePosition = 0.0
    private static var slept = 0.0
    private static var sleepStart: Double?
    private static var resumedAt: Double?
    private static var validated = false

    /// The two host clocks differ by system sleep time. A screen blank,
    /// an occlusion or a wall-clock adjustment cannot satisfy this check.
    private static func sleepSeconds() -> Double {
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        let active = mach_absolute_time()
        return Double(mach_continuous_time() - active) * Double(scale.numer) / Double(scale.denom) * 1e-9
    }

    private static func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            powerObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    note("POWER event=\(name.rawValue) t=\(CACurrentMediaTime() - start)")
                    guard armedAt != nil, !validated else { return }
                    if name == NSWorkspace.willSleepNotification { sleepStart = sleepSeconds() }
                    if name == NSWorkspace.didWakeNotification, let before = sleepStart {
                        slept += sleepSeconds() - before
                        sleepStart = nil
                        resumedAt = CACurrentMediaTime()
                    }
                }
            })
        }
    }

    /// Do not count any pre-interruption or partial interval. Both phases
    /// must show real presentations from the same player load.
    private static func recovered(_ mode: String, model: PlayerViewModel, window: NSWindow,
                                  sample: MotionReadout) -> Bool {
        if validated { return true }
        guard sample.frames.presentedReal > 0, model.actualOutput != nil,
              let view = window.contentView.flatMap({ surface($0) }) as? VideoSurface,
              let id = view.colorState.snapshot?.visibilityID else { return false }
        let now = CACurrentMediaTime()
        if armedAt == nil, now - start > 3 {
            armedAt = now
            beforeSurface = id
            beforeLoad = model.mpv.renderSource.epoch
            beforePosition = model.mpv.playbackTime
            note("READY mode=\(mode) media=\(beforePosition) real=\(sample.frames.presentedReal) generated=\(sample.frames.presentedSynth)")
            if mode == "restore" {
                DispatchQueue.main.async {
                    window.miniaturize(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        let hidden = window.isMiniaturized && view.colorState.snapshot == nil && model.actualOutput == nil
                        let advanced = model.mpv.playbackTime > beforePosition + 1
                        note("POWER minimized=\(hidden) advanced=\(advanced)")
                        if hidden && advanced { resumedAt = CACurrentMediaTime() }
                        window.deminiaturize(nil)
                        if window.ignoresMouseEvents {
                            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
                        }
                        window.orderFrontRegardless()
                    }
                }
            }
        }
        guard let resume = resumedAt, sample.sampledAt - sample.interval >= resume,
              id != beforeSurface, model.mpv.playbackTime > beforePosition else { return false }
        let same = beforeLoad == model.mpv.renderSource.epoch
        note("RESUME mode=\(mode) newSurface=true sameLoad=\(same) slept=\(slept) resumed=true media=\(model.mpv.playbackTime) elapsed=\(now - resume)")
        validated = true
        return true
    }

    private static func note(_ s: String) {
        FileHandle.standardOutput.write(Data((s + "\n").utf8))
    }

    private static func physicalMiB() -> String {
        var i = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout.size(ofValue: i) / MemoryLayout<integer_t>.stride)
        let code = withUnsafeMutablePointer(to: &i) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n)
            }
        }
        return code == KERN_SUCCESS ? String(i.phys_footprint >> 20) : "N/A"
    }

    private static func surface(_ v: NSView) -> MTKView? {
        if let m = v as? MTKView { return m }
        for s in v.subviews { if let m = surface(s) { return m } }
        return nil
    }

    static func startOnExternalScreen(_ model: PlayerViewModel) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SRV_LOCAL_SAMPLE"], let dur = env["SRV_LOOP_TIME"].flatMap(Double.init),
            (12...1800).contains(dur), path.hasSuffix("/continuous.mp4"),
            Bundle.main.bundleIdentifier?.hasPrefix("local.srv.visible.") == true,
            let file = try? MediaSource(file: URL(fileURLWithPath: path)),
            let window = NSApp.windows.first(where: { $0.contentView != nil && $0.frame.width > 650 }),
            let screen = NSScreen.screens.first(where: {
                guard let no = $0.deviceDescription[.init("NSScreenNumber")] as? NSNumber,
                    CGDisplayIsBuiltin(no.uint32Value) == 0,
                    let mode = CGDisplayCopyDisplayMode(no.uint32Value)
                else { return false }
                return mode.pixelWidth == 5120 && mode.pixelHeight == 2880
            })
        else {
            note("FAILED missing study requirements")
            NSApp.terminate(nil)
            return
        }
        if env["SRV_STUDY_PACKAGED"] == "1" {
            let folder = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks")
            guard let lib = PlaybackMemory.loadedLibrary, lib.lastPathComponent.hasPrefix("libmpv."),
                  lib.deletingLastPathComponent().path == folder.resolvingSymlinksInPath().path else {
                note("FAILED the test app loaded an external playback library")
                NSApp.terminate(nil)
                return
            }
            note("RUNTIME bundled=true image=\(lib.lastPathComponent)")
        }
        // A regular window can end up behind a fullscreen Space on the
        // second display. Keep this opt-in behavior out of the shipped app.
        let acrossSpaces = env["SRV_STUDY_SPACES"] == "1"
        if acrossSpaces {
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
            window.hidesOnDeactivate = false
            window.ignoresMouseEvents = true
            window.level = .floating
        }
        let r = screen.visibleFrame
        window.setFrameOrigin(CGPoint(x: r.maxX - window.frame.width - 28, y: r.minY + 28))
        if acrossSpaces {
            window.orderFrontRegardless()
            // A Space transition can move the test window
            // offscreen. Order it once more before beginning measurement.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if records == 0, !window.occlusionState.contains(.visible), !window.isMiniaturized {
                    window.orderFrontRegardless()
                }
            }
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        model.privatePlayback = true
        model.selectPreset(.auto)
        model.showsHUD = env["SRV_WINDOW_HUD"] == "1"
        start = CACurrentMediaTime()
        let transition = env["SRV_TRANSITION"]
        if transition == "wake" { observeSleep() }
        if let device = MTLCreateSystemDefaultDevice() {
            note(PlaybackMemory.snapshot(device, phase: "initial", seconds: 0))
        }
        visibleToken = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                note("VIS t=\(CACurrentMediaTime() - start) visible=\(window.occlusionState.contains(.visible)) mini=\(window.isMiniaturized) activeSpace=\(window.isOnActiveSpace) hidden=\(NSApp.isHidden) flags=\(window.collectionBehavior.rawValue)")
            }
        }
        // Use only closed windows. Short windows around changes of the
        // interpolation engine are genuine samples and must be retained.
        token = model.$currentMotion.sink { [weak model, weak window] s in
            guard let model, let window, let s, s.sampledAt > last, s.interval > 0, s.playing, !finished else {
                return
            }
            last = s.sampledAt
            if let transition, !recovered(transition, model: model, window: window, sample: s) { return }
            total += s.interval
            records += 1
            let dt = CACurrentMediaTime() - start
            let pos = model.mpv.playbackTime
            let m = model.metrics
            let f = s.frames
            let t = s.timing
            let pic = model.currentPicture
            let view = window.contentView.flatMap { surface($0) }
            let visible = window.occlusionState.contains(.visible)
            let width = Int(view?.drawableSize.width ?? 0)
            let height = Int(view?.drawableSize.height ?? 0)
            let metal = view?.device.map { String($0.currentAllocatedSize >> 20) } ?? "N/A"
            func ms(_ x: Double?) -> String { x.map { String(format: "%.5f", 1000 * $0) } ?? "N/A" }
            func num<T>(_ x: T?) -> String { x.map { String(describing: $0) } ?? "N/A" }
            var p = "ACT t=\(dt) sample=\(s.sampledAt - start) media=\(pos) sec=\(s.interval) seen=\(total)"
            p +=
                " window=\(Int(window.frame.width))x\(Int(window.frame.height)) drawable=\(width)x\(height) hz=\(s.screenHz)"
            p +=
                " visible=\(visible) external=\(window.screen == screen) target=\(s.sampledPlan.targetFPS) level=\(s.sampledLevel)"
            p +=
                " source=\(num(pic?.input.width))x\(num(pic?.input.height)) output=\(num(pic?.output.width))x\(num(pic?.output.height))"
            p +=
                " inputs=\(s.inputs) latePresent=\(f.latePresentations) missed=\(s.missed) drops=\(s.mpvDrops) repeats=\(f.repeats)"
            p += " native=\(f.metalFX) warp=\(f.warp) nativePasses=\(f.nativePasses) overruns=\(f.nativeOverruns)"
            p +=
                " present=\(f.presented) real=\(f.presentedReal) generated=\(f.presentedSynth) zero=\(f.notPresented) errors=\(f.failures)"
            p +=
                " gpu=\(ms(f.gpu.mean)) fi=\(ms(f.interpolationGPU.mean)) submitted=\(ms(f.submitToPresent.mean)) clock=\(ms(f.clockError.mean))"
            p +=
                " frames=\(f.completed) flow=\(s.flow.computed) flowSec=\(s.flow.computeSeconds) expired=\(s.flow.expired) replaced=\(s.flow.replaced) failed=\(s.flow.failed)"
            p +=
                " sw=\(ms(t.softwareRender.mean)) deferred=\(t.deferredDraws) poolDrops=\(num(t.surfaceDrops)) uploadBytes=\(t.uploadBytes) intermediateBytes=\(num(t.intermediateBytes))"
            p +=
                " av=\(ms(m.avSync)) dec=\(num(m.decoderDrops)) out=\(num(m.outputDrops)) pressure=\(ProcessInfo.processInfo.thermalState.rawValue) physical=\(physicalMiB()) metal=\(metal)"
            let source = model.mediaSource?.isStream == true ? "http" : "local"
            p += " sourceType=\(source) hud=\(model.showsHUD) buffer=\(num(m.bufferSeconds)) cache=\(num(m.totalBytes))"
            note(p)
            if total >= nextMemory || (dt >= dur && pos >= dur && total >= dur) {
                if let device = view?.device { note(PlaybackMemory.snapshot(device, phase: "playing", seconds: total)) }
                nextMemory += 60
            }
            if dt >= dur && pos >= dur && total >= dur {
                finished = true
                let released = { [weak image = model.mpv.latestFrame?.pixelBuffer] in image == nil }
                let wasLive = !released()
                let device = view?.device
                DispatchQueue.main.async {
                    token?.cancel()
                    if let visibleToken { NotificationCenter.default.removeObserver(visibleToken) }
                    powerObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
                    model.closeMedia()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        let empty = model.mediaSource == nil && model.mpv.latestFrame == nil
                        if let device { note(PlaybackMemory.snapshot(device, phase: "closed", seconds: total)) }
                        let after = device.map { String($0.currentAllocatedSize >> 20) } ?? "N/A"
                        note("CLOSE released=\(wasLive && released()) empty=\(empty) physical=\(physicalMiB()) metal=\(after)")
                        note("FINISHED records=\(records) t=\(dt) media=\(pos) sec=\(total)")
                        NSApp.terminate(nil)
                    }
                }
            }
        }
        if let port = env["SRV_LOOP_PORT"].flatMap(UInt16.init), port > 0,
           let stream = try? MediaSource(network: "http://127.0.0.1:\(port)/continuous.mp4") {
            model.load(stream, remember: false)
        } else {
            model.load(file, remember: false)
        }
        // An occluded window can stop producing readouts altogether.
        let allowance = transition == "wake" ? 600.0 : transition == "restore" ? 12.0 : 0.0
        DispatchQueue.main.asyncAfter(deadline: .now() + dur + allowance + 26) {
            if !finished {
                note("FAILED study stopped at \(total) seconds")
                model.closeMedia()
                NSApp.terminate(nil)
            }
        }
    }
}
