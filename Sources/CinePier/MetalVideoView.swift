import SwiftUI
import CinePierCore
import MetalKit
import IOKit.graphics

/// Bridges an MTKView (driven by `Renderer`) into SwiftUI.
struct MetalVideoView: NSViewRepresentable {
    @ObservedObject var playerViewModel: PlayerViewModel

    func makeCoordinator() -> Renderer {
        // SwiftUI may briefly overlap an old and a new representable.
        // Reuse the live coordinator without extending its lifetime once
        // the last video surface is gone.
        RendererStore.shared.renderer(for: playerViewModel)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = VideoSurface(frame: .zero, device: context.coordinator.device)
        view.renderer = context.coordinator
        view.model = playerViewModel
        view.delegate = context.coordinator
        // Must match Renderer's render-pipeline colour attachment.
        // NOT PipelineFormat.metal — CAMetalLayer rejects rgba16Unorm.
        view.colorPixelFormat = PipelineFormat.drawable
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        return view
    }

    static func dismantleNSView(_ nsView: MTKView, coordinator: Renderer) {
        nsView.isPaused = true
        nsView.delegate = nil
        (nsView as? VideoSurface)?.detach()
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        // Keep spare display ticks for fractional cadences, capped by
        // the active display mode. No 120 Hz loop for ordinary source-only playback.
        let sample = playerViewModel.currentMotion
        let rate = DisplayTiming.drawRate(screenHz: sample?.screenHz ?? 0,
                                          sourceFPS: (sample?.nominalFPS ?? 0) * playerViewModel.playbackRate,
                                          mode: playerViewModel.motionMode,
                                          bypass: playerViewModel.colorInfo?.bypassSDREffects ?? true)
        if nsView.preferredFramesPerSecond != rate { nsView.preferredFramesPerSecond = rate }

        (nsView as? VideoSurface)?.requestColorUpdate()

        // Push a thread-safe snapshot of the view model's state to the
        // renderer. Renderer.draw(in:) runs on MTKView's render thread and
        // must not read @Published properties directly (data race with
        // main-thread writes) — this is its only supported handoff point.
        context.coordinator.sync(with: playerViewModel)
    }

}

/// Track the physical key so changing modifiers before key-up cannot
/// latch the preview. Stray repeat events after a focus change are ignored.
struct OriginalKey {
    private var code: UInt16?
    var held: Bool { code != nil }

    mutating func consume(_ event: NSEvent, allowed: Bool) -> Bool {
        if event.type == .keyUp {
            guard code == event.keyCode else { return false }
            code = nil
            return true
        }
        guard event.type == .keyDown, allowed else { return false }
        if event.isARepeat { return code == event.keyCode }
        guard event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty,
              event.charactersIgnoringModifiers?.lowercased() == "v" else { return false }
        code = event.keyCode
        return true
    }
}

/// AppKit owns the screen and coordinate transforms. Publish a small value
/// snapshot on changes instead of reading NSScreen in every draw callback.
final class VideoSurface: MTKView {
    nonisolated let colorState = SurfaceColorState()
    private var updatePending = false
    private var screenHz = 0
    private var panel: (display: CGDirectDisplayID, size: PixelSize)?
    private var sourceSize: PixelSize?
    private var headroomTimer: Timer?
    private var powerObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private var screenSleeping = false
    private var systemSleeping = false
    weak var renderer: Renderer?
    weak var model: PlayerViewModel?
    private var previewKey = OriginalKey()
    private var keyMonitor: Any?
    private var notifications: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeWindowObservers()
        panel = nil
        guard let window else { return }
        model?.attachDisplay(colorState)
        if model != nil {
            // Menu/control tracking and window dragging may consume a key-up
            // before a local event monitor can see it. End preview first.
            let mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                guard event.type == .keyDown || event.type == .keyUp else {
                    self?.endPreview()
                    return event
                }
                return self?.handlePreview(event) == true ? nil : event
            }
            for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification,
                         NSApplication.didResignActiveNotification, NSMenu.didBeginTrackingNotification] {
                let owner = (name == NSWindow.didResignKeyNotification || name == NSWindow.willBeginSheetNotification) ? window : nil
                notifications.append(NotificationCenter.default.addObserver(forName: name, object: owner, queue: .main) {
                    [weak self] _ in self?.endPreview()
                })
            }
        }
        let names: [Notification.Name] = [NSWindow.didChangeScreenNotification,
                                          NSWindow.didChangeScreenProfileNotification,
                                          NSWindow.didChangeOcclusionStateNotification,
                                          NSWindow.didEnterFullScreenNotification,
                                          NSWindow.didExitFullScreenNotification,
                                          NSApplication.didChangeScreenParametersNotification]
        for name in names {
            let owner = name == NSApplication.didChangeScreenParametersNotification ? nil : window
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: owner, queue: .main) {
                [weak self] _ in
                if name == NSApplication.didChangeScreenParametersNotification { self?.panel = nil }
                self?.publishDisplay()
            })
        }
        // A view can be temporarily unparented between power events.
        // Its power subscription lives until SwiftUI dismantles the view.
        if powerObservers.isEmpty { observePower(using: NSWorkspace.shared.notificationCenter) }
        publishDisplay()
    }

    /// Screen blanking and system sleep can overlap. A pending SwiftUI
    /// refresh must not reopen the surface between the two wake events.
    func observePower(using center: NotificationCenter) {
        powerObservers.forEach { $0.0.removeObserver($0.1) }
        screenSleeping = false
        systemSleeping = false
        let events = [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                      NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification]
        powerObservers = events.map { name in
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                switch name {
                case NSWorkspace.screensDidSleepNotification: self.screenSleeping = true
                case NSWorkspace.screensDidWakeNotification: self.screenSleeping = false
                case NSWorkspace.willSleepNotification: self.systemSleeping = true
                case NSWorkspace.didWakeNotification: self.systemSleeping = false
                default: return
                }
                // Invalidate synchronously, even if the same panel, format
                // and headroom return or we missed the preceding sleep.
                self.suspendPresentation()
                if !self.screenSleeping && !self.systemSleeping { self.publishDisplay() }
            }
            return (center, token)
        }
    }

    private func suspendPresentation() {
        headroomTimer?.invalidate()
        headroomTimer = nil
        if colorState.snapshot != nil { colorState.invalidate() }
        model?.updateOutput(nil, on: colorState)
    }

    /// Defer layer changes outside SwiftUI's update and AppKit's layout
    /// callbacks. Re-read the current frame and screen when the work runs.
    func requestColorUpdate() {
        guard !updatePending else { return }
        updatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updatePending = false
            self.refreshColor()
        }
    }

    private func refreshColor() {
        guard let model, let renderer, let window, let layer = layer as? CAMetalLayer else { return }
        // A fully covered or minimized window has no recipient for a
        // drawable. Retire its snapshot without stopping mpv's audio clock.
        // The next visibility notification re-reads the current screen,
        // precision and source before allowing draw work again.
        guard !screenSleeping, !systemSleeping, window.occlusionState.contains(.visible) else {
            suspendPresentation()
            return
        }
        let screen = window.screen
        let screenID = (screen?.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value
        let frame = model.mpv.latestFrame
        if let frame {
            sourceSize = PixelSize(CVPixelBufferGetWidth(frame.pixelBuffer), CVPixelBufferGetHeight(frame.pixelBuffer))
        } else if model.mediaSource == nil {
            sourceSize = nil
        }
        let count = DisplayTiming.drawableCount(screenHz: screenHz, source: sourceSize)
        let needsBuffers = layer.maximumDrawableCount != count
        let info = frame?.color ?? model.colorInfo
        let previous = colorState.snapshot
        // A seek temporarily empties the frame queue. Keep the proven
        // precision until the next image, avoiding a pair of layer swaps.
        let high = frame?.metalFormat == PipelineFormat.metal ||
            (frame == nil && previous?.input.edrEligible == true &&
             previous?.input.signal == info.flatMap(VideoSignal.init))
        let input = SurfaceColorState.Input(info, highPrecision: high)
        let preference = model.hdrPreference
        let candidate = DisplayColor.resolve(source: info, highPrecision: high && renderer.supportsEDR,
                                             preference: preference,
                                             potential: Double(screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1),
                                             current: Double(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1))
        let next = candidate.target.colorSpace == nil ? DisplayColor.sdr : candidate
        let extended = next.target == .linearP3
        // On macOS current headroom can rise only *after* opting in. It
        // changes with brightness and power even for a paused source.
        if extended && headroomTimer == nil {
            let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                self?.requestColorUpdate()
            }
            headroomTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !extended {
            headroomTimer?.invalidate()
            headroomTimer = nil
        }
        let format = next.target.format
        let needsLayer = layer.pixelFormat != format || colorPixelFormat != format ||
            layer.colorspace?.name as String? != next.target.space as String ||
            layer.wantsExtendedDynamicRangeContent != extended
        guard needsLayer || needsBuffers || previous?.color != next || previous?.input != input ||
                previous?.screen != screenID || previous?.preference != preference else { return }
        if needsLayer || previous?.screen != screenID || previous?.input != input {
            model.updateOutput(nil, on: colorState)
        }
        colorState.replace(next, input: input, preference: preference, screen: screenID) {
            if needsBuffers { layer.maximumDrawableCount = count }
            guard needsLayer else { return }
            if !extended { layer.wantsExtendedDynamicRangeContent = false }
            if colorPixelFormat != format || layer.pixelFormat != format { colorPixelFormat = format }
            colorspace = next.target.colorSpace
            if extended { layer.wantsExtendedDynamicRangeContent = true }
        }
    }

    func didPresent(_ snapshot: SurfaceColorState.Snapshot, generation: UInt64) {
        guard let model, window != nil, colorState.isCurrent(snapshot),
              model.mpv.latestFrame?.generation == generation,
              model.hdrPreference == snapshot.preference else { return }
        model.updateOutput(snapshot.color, on: colorState)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        publishDisplay()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        publishDisplay()
    }

    /// A scaled desktop can render above or below panel resolution. The
    /// largest advertised mode can also be a virtual supersampled mode.
    static func nativePixels(for display: CGDirectDisplayID, active: CGDisplayMode) -> PixelSize {
        let current = PixelSize(active.pixelWidth, active.pixelHeight)
        let native = UInt32(kDisplayModeNativeFlag)
        guard active.ioFlags & native == 0 else { return current }
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode],
              let mode = modes.first(where: { $0.ioFlags & native != 0 && $0.pixelWidth > 0 && $0.pixelHeight > 0 })
        else { return current }
        let size = PixelSize(mode.pixelWidth, mode.pixelHeight)
        return (size.width > size.height) == (current.width > current.height)
            ? size : PixelSize(size.height, size.width)
    }

    private func publishDisplay() {
        requestColorUpdate()
        guard let window, let screen = window.screen else { return }
        var pixels: PixelSize?
        var maximumFPS = screen.maximumFramesPerSecond
        if let number = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber,
           let mode = CGDisplayCopyDisplayMode(number.uint32Value) {
            let display = number.uint32Value
            if panel?.display != display {
                panel = (display, Self.nativePixels(for: display, active: mode))
            }
            pixels = panel?.size
            if mode.refreshRate.isFinite, (1...1000).contains(mode.refreshRate) {
                let active = Int(mode.refreshRate.rounded())
                maximumFPS = maximumFPS > 0 ? min(maximumFPS, active) : active
            }
        }
        screenHz = maximumFPS
        renderer?.setDisplay(DisplayGeometry(screen: pixels, points: bounds.size,
                                              backing: window.backingScaleFactor,
                                              fullScreen: window.styleMask.contains(.fullScreen),
                                              maximumFPS: maximumFPS))
    }

    private func handlePreview(_ event: NSEvent) -> Bool {
        guard let model, let window else { return false }
        let allowed = event.window === window && window.isKeyWindow && window.attachedSheet == nil
            && !(window.firstResponder is NSTextView) && !model.showingOpenURL
            && !model.isExportingVideo && model.isLoaded
        guard previewKey.consume(event, allowed: allowed) else { return false }
        if model.previewOriginal != previewKey.held { model.previewOriginal = previewKey.held }
        return true
    }

    private func endPreview() {
        if previewKey.held {
            previewKey = OriginalKey()
            if model?.previewOriginal == true { model?.previewOriginal = false }
        }
    }

    func detach() {
        removeWindowObservers()
        powerObservers.forEach { $0.0.removeObserver($0.1) }
        powerObservers.removeAll()
        renderer = nil
        model = nil
    }

    private func removeWindowObservers() {
        suspendPresentation()
        endPreview()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        notifications.removeAll()
    }

    deinit {
        headroomTimer?.invalidate()
        powerObservers.forEach { $0.0.removeObserver($0.1) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
    }
}

/// Reuse a live coordinator during SwiftUI updates, without retaining the
/// entire video working set after the final view has been dismantled.
@MainActor
final class RendererStore {
    static let shared = RendererStore()
    private weak var stored: Renderer?

    func renderer(for viewModel: PlayerViewModel) -> Renderer {
        if let stored { return stored }
        guard let device = MTLCreateSystemDefaultDevice() else {
            fatalError("CinePier: no Metal-capable GPU found on this Mac.")
        }
        let renderer = Renderer(device: device, playerViewModel: viewModel)
        stored = renderer
        return renderer
    }
}
