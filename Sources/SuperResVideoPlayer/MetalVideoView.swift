import SwiftUI
import SuperResCore
import MetalKit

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
        let wantsMotion = playerViewModel.motionMode != .off
        let sourceRate = (sample?.nominalFPS ?? 0) * playerViewModel.playbackRate
        let limit = min(MotionPlan.renderLimit, sample?.screenHz ?? MotionPlan.renderLimit)
        let rate = wantsMotion || sourceRate > 60 ? limit : min(60, limit)
        if nsView.preferredFramesPerSecond != rate { nsView.preferredFramesPerSecond = rate }

        configureDynamicRange(on: nsView, hdr: playerViewModel.hdrOutputActive)

        // Push a thread-safe snapshot of the view model's state to the
        // renderer. Renderer.draw(in:) runs on MTKView's render thread and
        // must not read @Published properties directly (data race with
        // main-thread writes) — this is its only supported handoff point.
        context.coordinator.sync(with: playerViewModel)
    }

    /// Tells the window server how to interpret the pixels we hand it.
    ///
    /// Playback presently supplies SDR. Only select PQ for a future
    /// verified PQ signal. Changing the tag cannot convert SDR to HDR.
    private func configureDynamicRange(on view: MTKView, hdr: Bool) {
        // Compare by colour-space *name*, read back from this specific view.
        //
        // A static "already applied" latch is wrong: entering full screen
        // builds a brand-new MTKView, and the latch then suppresses tagging
        // it — so full screen fell back to sRGB and never recovered.
        // Reference-comparing CGColorSpace is also wrong (always unequal).
        let wanted: CFString = hdr ? CGColorSpace.itur_2100_PQ : CGColorSpace.sRGB
        if let current = (view.layer as? CAMetalLayer)?.colorspace?.name,
           CFStringCompare(current, wanted, []) == .compareEqualTo {
            return
        }
        // The apply below is deferred, so without this several update passes
        // queue up before the first one lands and each re-applies (and
        // re-logs) the same change.
        guard let view = view as? VideoSurface, !view.applyInFlight else { return }
        view.applyInFlight = true

        // Deferred off the SwiftUI update pass. Reconfiguring the view from
        // inside `updateNSView` re-entrantly invalidates it, which is what
        // was rebuilding the representable (and its coordinator) repeatedly.
        //
        // Note the pixel format is NOT touched — it is constant for exactly
        // that reason. Only the colour space and the EDR opt-in change.
        DispatchQueue.main.async { [weak view] in
            guard let view else { return }
            defer { view.applyInFlight = false }
            view.colorspace = hdr
                ? CGColorSpace(name: CGColorSpace.itur_2100_PQ)
                : CGColorSpace(name: CGColorSpace.sRGB)
            if let layer = view.layer as? CAMetalLayer {
                layer.wantsExtendedDynamicRangeContent = hdr
                let applied = layer.colorspace?.name as String? ?? "nil"
                print("SuperResVideoPlayer: display layer → \(hdr ? "PQ + EDR" : "SDR"); layer colorspace is \(applied)")
            }
        }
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
    fileprivate var applyInFlight = false
    weak var renderer: Renderer?
    weak var model: PlayerViewModel?
    private var previewKey = OriginalKey()
    private var keyMonitor: Any?
    private var notifications: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeObservers()
        guard let window else { return }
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
                                          NSWindow.didEnterFullScreenNotification,
                                          NSWindow.didExitFullScreenNotification,
                                          NSApplication.didChangeScreenParametersNotification]
        for name in names {
            let owner = name == NSApplication.didChangeScreenParametersNotification ? nil : window
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: owner, queue: .main) {
                [weak self] _ in self?.publishDisplay()
            })
        }
        publishDisplay()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        publishDisplay()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        publishDisplay()
    }

    private func publishDisplay() {
        guard let window, let screen = window.screen else { return }
        var pixels: PixelSize?
        var maximumFPS = screen.maximumFramesPerSecond
        if let number = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber,
           let mode = CGDisplayCopyDisplayMode(number.uint32Value) {
            pixels = PixelSize(mode.pixelWidth, mode.pixelHeight)
            if mode.refreshRate.isFinite, (1...1000).contains(mode.refreshRate) {
                let active = Int(mode.refreshRate.rounded())
                maximumFPS = maximumFPS > 0 ? min(maximumFPS, active) : active
            }
        }
        let count = DisplayTiming.drawableCount(screenHz: maximumFPS)
        if let layer = layer as? CAMetalLayer, layer.maximumDrawableCount != count {
            layer.maximumDrawableCount = count
        }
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
        removeObservers()
        renderer = nil
        model = nil
    }

    private func removeObservers() {
        endPreview()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        notifications.removeAll()
    }

    deinit {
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
            fatalError("SuperResVideoPlayer: no Metal-capable GPU found on this Mac.")
        }
        let renderer = Renderer(device: device, playerViewModel: viewModel)
        stored = renderer
        return renderer
    }
}
