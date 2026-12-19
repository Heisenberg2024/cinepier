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
        // A regular window can end up behind a fullscreen Space on the
        // second display. Keep this opt-in behavior out of the shipped app.
        let acrossSpaces = env["SRV_STUDY_SPACES"] == "1"
        if acrossSpaces {
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.ignoresMouseEvents = true
            window.level = .floating
        }
        let r = screen.visibleFrame
        window.setFrameOrigin(CGPoint(x: r.maxX - window.frame.width - 28, y: r.minY + 28))
        if acrossSpaces {
            window.orderFrontRegardless()
            NSApp.deactivate()
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        model.privatePlayback = true
        model.selectPreset(.auto)
        model.showsHUD = env["SRV_WINDOW_HUD"] == "1"
        start = CACurrentMediaTime()
        visibleToken = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                note("VIS t=\(CACurrentMediaTime() - start) visible=\(window.occlusionState.contains(.visible))")
            }
        }
        // Use only closed windows. Short windows around changes of the
        // interpolation engine are genuine samples and must be retained.
        token = model.$currentMotion.sink { [weak model, weak window] s in
            guard let model, let window, let s, s.sampledAt > last, s.interval > 0, s.playing, !finished else {
                return
            }
            last = s.sampledAt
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
            var p = "ACT t=\(dt) media=\(pos) sec=\(s.interval) seen=\(total)"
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
            if dt >= dur && pos >= dur && total >= dur {
                finished = true
                note("FINISHED records=\(records) t=\(dt) media=\(pos) sec=\(total)")
                DispatchQueue.main.async {
                    token?.cancel()
                    if let visibleToken { NotificationCenter.default.removeObserver(visibleToken) }
                    model.closeMedia()
                    NSApp.terminate(nil)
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
        DispatchQueue.main.asyncAfter(deadline: .now() + dur + 26) {
            if !finished {
                note("FAILED study stopped at \(total) seconds")
                model.closeMedia()
                NSApp.terminate(nil)
            }
        }
    }
}
