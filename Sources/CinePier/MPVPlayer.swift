import Foundation
import QuartzCore
import CoreVideo
import Metal          // MTLPixelFormat, for the renderer's format handshake
import Cmpv
import CinePierCore

/// Playback engine backed by libmpv. Protocol, container and codec
/// support depend on the actual mpv and FFmpeg builds.
///
/// Division of labor:
///  - libmpv: demuxing, decoding (VideoToolbox hardware where possible),
///    audio output, and A/V sync — all internal.
///  - This class: pulls decoded video frames out via mpv's *software* render
///    API into RGBA16 or BGRA8 pixel buffers. All sources use
///    the same Metal texture wrap, interpolation, enhancement and scaling.
///
/// The software render API gives the Metal pipeline CPU-visible pixel
/// buffers. Wrapping a buffer avoids an extra upload, but decoding with
/// auto-copy and converting to RGB can still cost memory bandwidth.
///
/// Threading model:
///  - mpv's update callback fires when a frame is ready; the actual
///    software render runs on the dedicated `renderQueue` (never on the UI
///    or MTKView draw path — doing mpv work there deadlocked against menu
///    tracking). The draw loop only consumes finished frames via
///    `latestFrame`, which satisfies the render API's single-render-thread
///    requirement.
///  - A dedicated event thread runs `mpv_wait_event` and forwards property
///    changes (time/duration/pause/EOF/errors) to the main queue.
///  - The mpv client API itself (commands, get/set property) is thread-safe.
final class MPVPlayer {

    /// Mutated only at successful publication under stateLock. A subtitle or
    /// paused redraw invalidates the texture but carries no new video time.
    struct FrameSequence {
        private(set) var publication: UInt64 = 0
        private(set) var input: UInt64 = 0

        mutating func publish(redraw: Bool) {
            publication &+= 1
            if !redraw { input &+= 1 }
        }
    }

    /// One decoded-and-rendered video frame. `serial` increments per frame
    /// so the renderer can cheaply detect "new frame since last draw".
    struct Frame {
        let pixelBuffer: CVPixelBuffer
        /// Scheduled host time (not the asynchronously observed time-pos).
        let timeSeconds: Double
        let arrivalHostTime: Double
        let nominalInterval: Double?
        let serial: UInt64
        let inputSerial: UInt64
        let redraw: Bool
        let generation: UInt64
        // mpv exposes a render-ready notification, not hardware decoder PTS.
        var notifiedAt: Double? = nil
        var renderStartedAt: Double? = nil
        var hasTarget = false
        // Color and storage belong to this frame. A UI update may lag a
        // mid-stream reconfiguration by multiple display ticks.
        var color: ColorInfo?
        var surfaceDrops: UInt64 = 0
        var boundarySkips: UInt64 = 0
        var metalFormat: MTLPixelFormat {
            CVPixelBufferGetPixelFormatType(pixelBuffer) == PipelineFormat.coreVideo
                ? PipelineFormat.metal : PipelineFormat.Fallback.metal
        }
    }

    /// Color characteristics of the decoded video, read from mpv's
    /// `video-params`. Describes the source, independently of output mapping.
    struct ColorInfo: Equatable, Sendable {
        /// Transfer function, from `video-params/gamma`. mpv's current names
        /// are "pq" (HDR10/Dolby Vision) and "hlg" (broadcast HDR); SDR is
        /// "bt.1886", "srgb", "gamma2.2", ...
        let gamma: String?
        /// Color primaries: "bt.2020" for wide-gamut HDR, "bt.709" for SDR.
        let primaries: String?
        /// Peak luminance in cd/m² from HDR10 metadata, 0 when untagged.
        /// (SDR reference white is ~100 cd/m²; HDR10 typically tags
        /// 1000–4000.)
        let maxLuminance: Double
        /// Bit depth of the decoded source video.
        let bitDepth: Int
        var pixelFormat: String?
        var matrix: String?
        var range: String?
        var signalPreserved = false

        func sameEncoding(as other: ColorInfo) -> Bool {
            gamma == other.gamma && primaries == other.primaries && bitDepth == other.bitDepth &&
                pixelFormat == other.pixelFormat && matrix == other.matrix && range == other.range &&
                signalPreserved == other.signalPreserved && isHDR == other.isHDR
        }

        /// The transfer function is the reliable signal; a luminance tag well
        /// above SDR reference white is a secondary one for files that are
        /// HDR but carry an unrecognized gamma name.
        var isHDR: Bool {
            VideoMath.isHDRTransferFunction(gamma) || maxLuminance > 200 || matrix == "dolbyvision"
                || matrix == "bt.2100-pq" || matrix == "bt.2100-hlg"
        }

        /// The live enhancement and motion shaders expect SDR code values.
        var bypassSDREffects: Bool {
            guard let gamma else { return true }
            return isHDR || !["bt.1886", "srgb", "gamma2.2", "gamma2.4"].contains(gamma)
        }

        // mpv can infer 10,000 / 1,000 from PQ / HLG without mastering
        // metadata. Do not present those defaults as measured brightness.
        var signalName: String {
            guard isHDR else { return "SDR" }
            switch gamma?.lowercased() {
            case "pq", "st2084", "smpte-st2084": return "PQ"
            case "hlg", "arib-std-b67": return "HLG"
            default: return "HDR"
            }
        }

        var description: String {
            isHDR || bitDepth > 8 ? "\(signalName) \(bitDepth)-bit" : signalName
        }
    }

    /// One selectable stream inside the container — an audio track (language,
    /// commentary) or an embedded subtitle track. Mirrors an entry of mpv's
    /// `track-list`. Only plain value types so it can cross to the main queue.
    struct Track: Identifiable, Equatable {
        enum Kind: String { case video, audio, sub, unknown }
        /// mpv's per-type track id (1-based); the value passed to `aid`/`sid`.
        let id: Int64
        let kind: Kind
        let title: String?
        let lang: String?
        let isDefault: Bool
        let isSelected: Bool
        let codec: String?
        var isTextSubtitle: Bool {
            kind == .sub && ["subrip", "srt", "ass", "ssa", "webvtt", "mov_text", "text"].contains(codec ?? "")
        }
    }

    // MARK: Callbacks (all invoked on the main queue)

    var onLoaded: (() -> Void)?
    var onSeekableChanged: ((Bool) -> Void)?
    var onSeekingChanged: ((Bool) -> Void)?
    var onBufferingChanged: ((Bool) -> Void)?
    var onTimeChanged: ((Double) -> Void)?
    var onDurationChanged: ((Double) -> Void)?
    var onPlaybackEnded: (() -> Void)?
    struct Failure {
        enum Reason { case permanent, transient, expired }
        let issue: PlayerIssue
        var message: String { issue.label(in: .english) }
        let reason: Reason
        init(_ message: String, reason: Reason = .permanent) {
            self.issue = .message(message)
            self.reason = reason
        }
        init(missingNetworkOption option: String) {
            issue = .explanation("This mpv version lacks the required network option %@.", option)
            reason = .permanent
        }
    }
    var onError: ((Failure) -> Void)?
    var onMetrics: ((PlaybackMetrics) -> Void)?
    private var lastMetricsTime: Double = 0 // event thread
    private var lastIssue: Failure? // sanitized category, never raw mpv logs
    /// Fired when mpv's own pause state changes (including pauses mpv
    /// initiates itself, e.g. during a buffering stall) — lets the UI's
    /// play/pause button track reality instead of inferring it.
    var onPauseChanged: ((Bool) -> Void)?
    /// Fired once a file's streams are known (and whenever they change) with
    /// the full track list, so the UI can offer audio/subtitle track pickers.
    var onTracksChanged: (([Track]) -> Void)?
    var onSubtitleTextChanged: ((String) -> Void)?
    /// Fired when the decoded video's color characteristics are known, so the
    /// UI can tell the user an HDR source is being tone-mapped.
    var onColorInfoChanged: ((ColorInfo) -> Void)?

    // MARK: State

    private let handleLock = NSRecursiveLock()
    private var handle: OpaquePointer?
    // Never issue a synchronous transport command on the UI or draw thread.
    private let transportQueue = DispatchQueue(label: "CinePier.Transport", qos: .userInitiated)
    private struct Session {
        let entry: Int64
        let epoch: UInt64
        let source: MediaSource
        let requiresAudio: Bool
    }
    private var session: Session? // handleLock, paired with loadfile's command result
    private var startedEntry: Int64? // event thread only
    private var outputStarted = false // event thread only
    private var networkAvailable = false
    private var preservesRGB = false // configured once before mpv_initialize
    private weak var eventThread: Thread?
    private var renderContext: OpaquePointer?
    // Valid until shutdown drains the render queue and retires the handle.
    private var renderClock: OpaquePointer?
    private var videoSize: PixelSize? // stateLock, from the event thread

    private let stateLock = NSLock()
    private var frames = PlaybackFrames()
    private weak var receiver: FramePairReceiver?
    private var receiveUntil: Double = 0
    private var pauseRequested = false // stateLock, independent of possibly stale draw snapshots
    private var timedDrawUntil: Double = 0 // stateLock, separate from the Vision/audio lease
    private var maximumLead = 0.045
    private var frameSequence = FrameSequence()
    private var loadEpoch: UInt64 = 0 // callbacks, including deliveries queued on main
    private var fileReady = false
    private var initialStatePublished = false
    private var cadence = SourceCadence(container: nil) // stateLock, media time
    private struct SeekRequest {
        let epoch: UInt64
        let generation: UInt64
        let seconds: Double
        var started = false
    }
    // mpv provides no identifier on SEEK or PLAYBACK_RESTART. At most
    // one issued seek may await a restart. Keep only the newest next one.
    private var pendingSeek: SeekRequest?
    private var submittedSeek: SeekRequest?
    private var seeking: Bool { pendingSeek != nil || submittedSeek != nil }
    // PLAYBACK_RESTART can precede the first usable frame. Keep the layer's
    // last presentation across that gap, without retaining a decoded image.
    private var holdForSeek = false // stateLock
    // VO reconfiguration retires image history, but must not cancel a
    // completed transport operation waiting for delivery to the UI.
    private var lastSeekGeneration: UInt64 = 0
    private var mediaGeneration: UInt64 = 0
    private var shuttingDown = false
    private var _pendingTimePos: Double?
    private var observedPlaybackTime: Double = 0
    // Standalone clients can opt into a delay without registering a
    // renderer. Normal playback renews a short-lived weak feed on draws.
    private var standaloneDelay = false // stateLock
    private var requestedDelay = 0.0 // stateLock
    private var delayRevision: UInt64 = 0 // stateLock
    private var appliedInterpolationDelay = 0.0 // handleLock, transportQueue
    var interpolationDelay: Double {
        handleLock.lock(); defer { handleLock.unlock() }
        return appliedInterpolationDelay
    }
    private var baselineAudioDelay = 0.0 // transportQueue
    private let writeAudioDelay: @Sendable (OpaquePointer, Double) -> Bool

    static func setAudioDelay(_ handle: OpaquePointer, _ seconds: Double) -> Bool {
        var value = seconds
        return mpv_set_property(handle, "audio-delay", MPV_FORMAT_DOUBLE, &value) >= 0
    }

    private var pixelBufferPool: PlaybackSurfacePool? // renderQueue
    private var pausedRetry: UInt64? // renderQueue, coalesce pressure retries
    private var rejectedFormats: Set<PipelineFormat.Storage> = [] // renderQueue
    private var videoColor: ColorInfo? // stateLock, published alongside videoSize
    private var surfaceDrops: UInt64 = 0 // stateLock
    private var boundarySkips: UInt64 = 0 // stateLock
    private var colorBoundary = 0 // stateLock
    // Retain at most one confirmed picture solely for pausing/resizing
    // during the handoff. It never becomes the next generation's history.
    private var transitionImage: Frame? // stateLock

    var isChangingColor: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return transitionImage != nil
    }

    var renderSource: (epoch: UInt64, format: MTLPixelFormat) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (loadEpoch, (frames.latest ?? transitionImage)?.metalFormat ?? PipelineFormat.storage(for: videoColor).metal)
    }

    func isCurrent(_ frame: Frame, forLoad epoch: UInt64, playing: Bool) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        let held = !playing && pauseRequested && transitionImage?.serial == frame.serial
        return !shuttingDown && fileReady && !seeking && loadEpoch == epoch &&
            (mediaGeneration == frame.generation || held) && !(playing && pauseRequested)
    }

    func latestFrame(forLoad epoch: UInt64) -> Frame? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return epoch == loadEpoch ? frames.latest ?? transitionImage : nil
    }

    enum DisplaySelection {
        case clear, hold, show(Frame)

        var frame: Frame? {
            if case .show(let frame) = self { return frame }
            return nil
        }
    }

    /// Select and decide whether a missing picture means "wait" or "clear"
    /// under the same lock. A future first frame is never a reason to clear.
    func frameForDisplay(forLoad epoch: UInt64, at now: Double, after input: UInt64,
                         rate: Double, playing: Bool, acceptEarlyPair: Bool, displayHz: Int,
                         lead: Double = 0, continuous: Bool = true) -> DisplaySelection {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard epoch == loadEpoch else { return .clear }
        if holdForSeek && fileReady { return .hold }
        if let transitionImage {
            timedDrawUntil = 0
            return pauseRequested ? .show(transitionImage) : .hold
        }
        guard playing && !pauseRequested else {
            timedDrawUntil = 0
            return frames.paused(at: now).map(DisplaySelection.show) ?? .clear
        }
        // Near 1:1, blocking until the target can race the display callback
        // on every tick. Permit prefetch without requesting flow or audio
        // delay. Keep at least one due picture in the three-frame window.
        let interval = (cadence.interval ?? 0) / max(0.25, rate)
        let timed = abs(interval * Double(displayHz) - 1) <= 0.0011
        maximumLead = interval > 0 ? min(0.045, interval * 1.75) : 0.045
        timedDrawUntil = timed ? now + 0.25 : 0
        let due = frames.due(at: now, after: input, rate: rate,
                             interpolating: continuous && receiver != nil && receiveUntil >= now,
                             acceptEarlyPair: acceptEarlyPair, displayHz: displayHz, scheduledSource: timed, lead: lead)
        if let due { return .show(due) }
        return frames.latest == nil ? .clear : .hold
    }

    /// All mpv software rendering happens on this queue — NEVER on the UI
    /// or MTKView draw path. Rendering inside the draw callback deadlocked
    /// the app whenever an NSMenu opened during playback (menu tracking
    /// run-loop + per-frame mpv render/property calls vs. mpv's internal
    /// threads). The mpv update callback enqueues work here; the draw loop
    /// only ever picks up finished frames via `latestFrame`.
    private let renderQueue = DispatchQueue(label: "CinePier.MPVRender", qos: .userInteractive)

    /// Indirection for the C update callback so that neither the callback
    /// nor the blocks it enqueues ever hold a strong reference to the
    /// player. The box owns the queue (queues safely outlive the player);
    /// the player is only ever resolved through the weak reference, which
    /// reads as nil once deinit has begun.
    private final class WeakBox {
        weak var player: MPVPlayer?
        let queue: DispatchQueue
        init(queue: DispatchQueue) { self.queue = queue }
    }
    private var callbackBox: Unmanaged<WeakBox>?

    /// Marks renderQueue so deinit can tell whether it's already running ON
    /// that queue (which happens when a render-queue block drops the last
    /// reference). Calling renderQueue.sync from there would trap with
    /// "dispatch_sync called on queue already owned by current thread".
    private static let renderQueueKey = DispatchSpecificKey<Bool>()

    // MARK: Output mode

    // MARK: Lifecycle

    // The bundled OpenSSL was compiled against a Homebrew certificate
    // directory. Use the OS-provided PEM file even when Homebrew is absent.
    // Loopback tests inject their own CA without changing the system store.
    init(tlsCAFile: URL = URL(fileURLWithPath: "/etc/ssl/cert.pem", isDirectory: false),
         discardAudio: Bool = false,
         writeAudioDelay: @escaping @Sendable (OpaquePointer, Double) -> Bool = { MPVPlayer.setAudioDelay($0, $1) }) {
        self.writeAudioDelay = writeAudioDelay
        renderQueue.setSpecific(key: Self.renderQueueKey, value: true)

        guard let handle = mpv_create() else {
            print("CinePier: mpv_create failed — playback unavailable.")
            return
        }
        self.handle = handle

        // A clocked null output lets the opt-in marker study run without
        // sending sound to the system. Never fall back to a real device.
        if discardAudio && mpv_set_option_string(handle, "ao", "null") < 0 {
            mpv_terminate_destroy(handle)
            self.handle = nil
            return
        }

        // Options must be set before mpv_initialize.
        mpv_set_option_string(handle, "vo", "libmpv")          // we drive rendering
        mpv_set_option_string(handle, "hwdec", "auto-copy")    // hw decode, frames copied back for CPU access
        mpv_set_option_string(handle, "keep-open", "yes")      // stay on last frame at EOF (matches old AVPlayer behavior)
        mpv_set_option_string(handle, "input-default-bindings", "no")
        mpv_set_option_string(handle, "audio-display", "no")
        mpv_set_option_string(handle, "terminal", "no")
        // A direct link must not launch an extractor, inherit cookies or
        // read watch-later entries. Refuse network loads if this guard fails.
        let disabled = ["config", "load-scripts", "ytdl", "cookies", "resume-playback",
                        "save-position-on-quit", "load-unsafe-playlists"]
        networkAvailable = disabled.allSatisfy {
            mpv_set_option_string(handle, $0, "no") >= 0
        } && mpv_set_option_string(handle, "tls-verify", "yes") >= 0
        networkAvailable = networkAvailable && tlsCAFile.isFileURL
            && mpv_set_option_string(handle, "tls-ca-file", tlsCAFile.path) >= 0
        mpv_set_option_string(handle, "msg-level", "all=warn")

        // Recent macOS moved its bundled CJK font (PingFang) into a protected
        // PrivateFrameworks path that libass/FreeType can't open — so
        // Chinese/Japanese/Korean subtitles fall back to nothing and render
        // as boxes with the default sans-serif. Point libass at a system CJK
        // font that lives in a readable location (Songti, in
        // /System/Library/Fonts/Supplemental) so those glyphs render.
        // (For guaranteed coverage across all of C/J/K in the shipped app,
        // bundle a font like Noto Sans CJK and name it here instead.)
        mpv_set_option_string(handle, "sub-font", "Songti SC")
        // Detect the encoding of external non-UTF-8 subtitle files (embedded
        // subs are already UTF-8; harmless there).
        mpv_set_option_string(handle, "sub-codepage", "auto")

        // The SW backend may run zimg, which otherwise converts primaries
        // and transfer to the guessed RGB destination and clips HDR before
        // Metal sees it. Only neutralize those tags *after* video-params.
        // Leave YUV matrix and levels intact for exactly one YUV→RGB step.
        // Check video-out-params too. Never infer the signal from bit depth.
        preservesRGB = mpv_set_option_string(handle, "vf",
            "format=primaries=bt.709:gamma=bt.1886:convert=no") >= 0

        guard mpv_initialize(handle) >= 0 else {
            print("CinePier: mpv_initialize failed — playback unavailable.")
            mpv_terminate_destroy(handle)
            self.handle = nil
            return
        }

        mpv_request_log_messages(handle, "warn")
        mpv_observe_property(handle, 0, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "seekable", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "paused-for-cache", MPV_FORMAT_FLAG)
        // Format NONE = "notify me it changed" without marshalling a value;
        // we re-read the whole list when it fires (see readTracks()).
        mpv_observe_property(handle, 0, "track-list", MPV_FORMAT_NONE)
        // A NONE observation reports possible changes on every video
        // tick. Let mpv compare values and send text changes directly.
        mpv_observe_property(handle, 0, "sub-text", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 0, "video-params", MPV_FORMAT_NODE)
        mpv_observe_property(handle, 0, "video-out-params", MPV_FORMAT_NODE)

        createRenderContext()
        startEventThread()
    }

    deinit {
        shutdown()
    }

    /// Tears the engine down deterministically. Idempotent, and safe to call
    /// explicitly before dropping the last reference — which
    /// `PlayerViewModel.rebuild` does when switching output modes.
    ///
    /// The ordering here is load-bearing. The previous version sent "quit"
    /// and let the event thread call `mpv_terminate_destroy` when it saw
    /// MPV_EVENT_SHUTDOWN. That races: the event thread can free the handle
    /// while `mpv_command` is still executing on this thread, which segfaults
    /// inside libmpv's run_client_command. It never showed up while the only
    /// teardown was at process exit; destroying a player mid-session (an
    /// output-mode switch) makes it reproducible.
    ///
    /// So: stop the event loop and *wait for that thread to exit* before
    /// destroying the handle. After the join, nothing else can touch it.
    func shutdown() {
        stateLock.lock()
        if shuttingDown {
            stateLock.unlock()
            return
        }
        shuttingDown = true
        loadEpoch &+= 1
        mediaGeneration &+= 1
        frames.clear()
        transitionImage = nil
        timedDrawUntil = 0
        receiver = nil
        fileReady = false
        initialStatePublished = false
        let context = renderContext
        renderContext = nil
        renderClock = nil
        stateLock.unlock()

        // The render context must be freed before the handle is destroyed,
        // and only after any in-flight render on renderQueue has drained.
        // If this is running ON renderQueue (a render-queue block dropped the
        // last reference), the queue is serial so nothing else can be
        // mid-render — and a sync here would deadlock-trap.
        if let context {
            mpv_render_context_set_update_callback(context, nil, nil)
            if DispatchQueue.getSpecific(key: Self.renderQueueKey) != true {
                renderQueue.sync { pixelBufferPool = nil }
            } else {
                pixelBufferPool = nil
            }
            mpv_render_context_free(context)
        }
        callbackBox?.release()
        callbackBox = nil

        handleLock.lock()
        session = nil
        let retiredHandle = handle
        handle = nil // Prevent new calls; in-flight calls have released the lock.
        handleLock.unlock()
        guard let handle = retiredHandle else { return }

        // Ask the loop to stop, then join it. It polls with a short timeout,
        // so this returns promptly; the timeout is a backstop against a
        // wedged thread rather than an expected path.
        eventControl.stop()
        if eventThreadStarted {
            let onEventThread = Thread.current === eventThread
            if onEventThread || eventThreadFinished.wait(timeout: .now() + 2) == .timedOut {
                // The handle is still potentially in use. Destroying it here
                // would recreate the shutdown race this ordering prevents.
                if !onEventThread {
                    print("CinePier: mpv event thread did not stop within 2s; deferring handle cleanup.")
                }
                let cleanup = DeferredHandleCleanup(
                    handle: handle, finished: eventThreadFinished)
                DispatchQueue.global(qos: .utility).async { cleanup.run() }
                return
            }
        }
        // Sole owner now — safe to destroy.
        mpv_terminate_destroy(handle)
    }

    private func createRenderContext() {
        handleLock.lock(); defer { handleLock.unlock() }
        guard let handle else { return }
        var context: OpaquePointer?
        let status = "sw".withCString { apiType -> Int32 in
            var params = [
                mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE,
                                 data: UnsafeMutableRawPointer(mutating: apiType)),
                mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
            ]
            return mpv_render_context_create(&context, handle, &params)
        }
        guard status >= 0, let context else {
            print("CinePier: mpv_render_context_create failed (\(status)) — no video output.")
            return
        }
        renderContext = context
        renderClock = handle

        // mpv tells us when a new frame is ready; render it on our
        // dedicated queue. Neither the callback nor the enqueued block may
        // retain self — a block holding the last reference would run
        // deinit on the render queue (see WeakBox/renderQueueKey).
        let box = WeakBox(queue: renderQueue)
        box.player = self
        let retainedBox = Unmanaged.passRetained(box)
        callbackBox = retainedBox
        mpv_render_context_set_update_callback(context, { userdata in
            guard let userdata else { return }
            let box = Unmanaged<WeakBox>.fromOpaque(userdata).takeUnretainedValue()
            let notifiedAt = CACurrentMediaTime()
            box.queue.async { box.player?.renderNewFrame(notifiedAt: notifiedAt) }
        }, retainedBox.toOpaque())
    }

    // MARK: Event loop

    /// Stop flag for the event loop, in its own object so the thread can own
    /// it strongly without keeping the player alive.
    private final class EventLoopControl {
        private let lock = NSLock()
        private var _stopped = false
        var isStopped: Bool {
            lock.lock(); defer { lock.unlock() }
            return _stopped
        }
        func stop() { lock.lock(); _stopped = true; lock.unlock() }
    }
    private let eventControl = EventLoopControl()
    private let eventThreadFinished = DispatchSemaphore(value: 0)
    private var eventThreadStarted = false

    /// Owns a raw mpv handle after the player itself has gone away. Used only
    /// when the event thread misses its shutdown deadline: destruction is
    /// deferred until that thread truly exits instead of racing it.
    private final class DeferredHandleCleanup: @unchecked Sendable {
        let handle: OpaquePointer
        let finished: DispatchSemaphore

        init(handle: OpaquePointer, finished: DispatchSemaphore) {
            self.handle = handle
            self.finished = finished
        }

        func run() {
            finished.wait()
            mpv_terminate_destroy(handle)
        }
    }

    private func startEventThread() {
        handleLock.lock(); defer { handleLock.unlock() }
        guard let handle else { return }
        eventThreadStarted = true
        // Captured strongly: these must outlive the player so `shutdown()`
        // can join the thread even as the last reference goes away.
        let control = eventControl
        let finished = eventThreadFinished
        let thread = Thread { [weak self] in
            defer { finished.signal() }
            while true {
                // Poll rather than block forever, so shutdown() can stop the
                // loop without needing to interrupt libmpv from outside.
                guard !control.isStopped else { return }
                guard let event = mpv_wait_event(handle, 0.1) else { continue }
                self?.sampleMetricsIfNeeded()
                if event.pointee.event_id == MPV_EVENT_NONE { continue }
                if event.pointee.event_id == MPV_EVENT_SHUTDOWN {
                    // Do NOT destroy the handle here — shutdown() owns that,
                    // and doing it on both sides is what caused the crash.
                    return
                }
                self?.handleEvent(event)
            }
        }
        eventThread = thread
        thread.name = "CinePier.MPVEvents"
        thread.start()
    }

    private func isCurrent(_ epoch: UInt64) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return !shuttingDown && epoch == loadEpoch
    }

    private func deliver(_ epoch: UInt64, _ callback: @escaping (MPVPlayer) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(epoch) else { return }
            callback(self)
        }
    }

    private func sampleMetricsIfNeeded() {
        let now = CACurrentMediaTime()
        guard now - lastMetricsTime >= 1 else { return }
        lastMetricsTime = now
        handleLock.lock()
        let active = session
        handleLock.unlock()
        guard let active, active.entry == startedEntry, isCurrent(active.epoch) else { return }
        stateLock.lock()
        let ready = fileReady
        stateLock.unlock()
        guard ready else { return }
        var forward: Int64 = -1, total: Int64 = -1
        if active.source.isStream {
            handleLock.lock()
            if let handle { srv_mpv_cache_bytes(handle, &forward, &total) }
            handleLock.unlock()
        }
        let sample = PlaybackMetrics(
            bytesPerSecond: getInt64("cache-speed"),
            bufferSeconds: getDouble("demuxer-cache-duration"),
            forwardBytes: forward, totalBytes: total,
            videoBitrate: getDouble("video-bitrate"),
            avSync: getDouble("avsync"),
            decoderDrops: getInt64("decoder-frame-drop-count"),
            outputDrops: getInt64("frame-drop-count"))
        let estimate = getDouble("estimated-vf-fps")
        stateLock.lock()
        if loadEpoch == active.epoch && fileReady && !seeking {
            cadence.observe(fps: estimate, decoderDrops: sample.decoderDrops)
        }
        stateLock.unlock()
        deliver(active.epoch) { $0.onMetrics?(sample) }
    }

    private func handleEvent(_ event: UnsafeMutablePointer<mpv_event>) {
        if event.pointee.event_id == MPV_EVENT_START_FILE {
            lastIssue = nil
            lastMetricsTime = 0
            outputStarted = false
            startedEntry = event.pointee.data?.assumingMemoryBound(to: mpv_event_start_file.self).pointee.playlist_entry_id
            return
        }
        handleLock.lock()
        let active = session
        handleLock.unlock()
        guard let active, active.entry == startedEntry, isCurrent(active.epoch) else { return }
        let epoch = active.epoch
        switch event.pointee.event_id {
        case MPV_EVENT_LOG_MESSAGE:
            guard active.source.isStream, let data = event.pointee.data,
                  let raw = data.assumingMemoryBound(to: mpv_event_log_message.self).pointee.text else { return }
            let line = String(cString: raw).lowercased()
            // Error strings can contain private URLs. Only pass a category
            // to the UI, and keep verification failures non-retryable.
            guard !line.contains("://") else { return }
            if line.contains("certificate") || line.contains("ssl peer") {
                lastIssue = Failure("TLS certificate verification failed. Check the server certificate.")
            } else if lastIssue == nil {
                if line.range(of: #"\bhttp (?:error |status )?(?:401|403|410)\b"#, options: .regularExpression) != nil {
                    lastIssue = Failure("Access denied or playback link expired.", reason: .expired)
                } else if line.contains("http error 404") || line.contains("404 not found") {
                    lastIssue = Failure("The server could not find this video.")
                } else if line.contains("timeout") || line.contains("timed out") || line.contains("connection reset") {
                    lastIssue = Failure("The media connection was interrupted.", reason: .transient)
                }
            }
        case MPV_EVENT_VIDEO_RECONFIG:
            if outputStarted { publishVideoParameters(epoch) }
        case MPV_EVENT_PROPERTY_CHANGE:
            stateLock.lock()
            let ready = fileReady
            stateLock.unlock()
            guard ready else { return }
            guard let data = event.pointee.data else { return }
            let property = data.assumingMemoryBound(to: mpv_event_property.self).pointee
            let name = String(cString: property.name)

            switch name {
            case "time-pos":
                if property.format == MPV_FORMAT_DOUBLE, let raw = property.data {
                    let seconds = raw.assumingMemoryBound(to: Double.self).pointee
                    // Coalesce: mpv emits this many times per second, and
                    // main-queue blocks pile up while a menu is being
                    // tracked. Keep at most one dispatch in flight, always
                    // delivering the newest value.
                    stateLock.lock()
                    guard epoch == loadEpoch, !seeking, seconds.isFinite else { stateLock.unlock(); return }
                    let alreadyScheduled = _pendingTimePos != nil
                    _pendingTimePos = seconds
                    observedPlaybackTime = seconds.isFinite ? seconds : 0
                    stateLock.unlock()
                    if !alreadyScheduled {
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            self.stateLock.lock()
                            guard epoch == self.loadEpoch else { self.stateLock.unlock(); return }
                            let latest = self._pendingTimePos
                            self._pendingTimePos = nil
                            self.stateLock.unlock()
                            if let latest { self.onTimeChanged?(latest) }
                        }
                    }
                }
            case "duration":
                let seconds = property.format == MPV_FORMAT_DOUBLE
                    ? property.data?.assumingMemoryBound(to: Double.self).pointee : nil
                deliver(epoch) { $0.onDurationChanged?(seconds ?? 0) }
            case "pause", "paused-for-cache", "seekable", "eof-reached":
                guard property.format == MPV_FORMAT_FLAG, let data = property.data else { return }
                let flag = data.assumingMemoryBound(to: Int32.self).pointee != 0
                if name == "eof-reached" {
                    if flag { deliverPlaybackEnd(epoch) }
                    return
                }
                deliver(epoch) { player in
                    switch name {
                    case "pause": player.onPauseChanged?(flag)
                    case "paused-for-cache": player.onBufferingChanged?(flag)
                    case "seekable": player.onSeekableChanged?(flag)
                    default: break
                    }
                }
            case "sub-text":
                guard let timeline = settledSeek else { return }
                // Event storage expires at the next mpv_wait_event. Copy
                // the observed string here. NONE means no current text.
                let text: String
                if property.format == MPV_FORMAT_STRING, let data = property.data,
                   let value = data.assumingMemoryBound(to: UnsafeMutablePointer<CChar>?.self).pointee {
                    text = String(cString: value)
                } else {
                    text = ""
                }
                deliver(epoch) { player in
                    if player.settledSeek == timeline { player.onSubtitleTextChanged?(text) }
                }
            case "track-list":
                publishTracks(epoch)
            case "video-params", "video-out-params":
                if outputStarted { publishVideoParameters(epoch) }
            default: break
            }

        case MPV_EVENT_FILE_LOADED:
            let tracks = readTracks()
            if active.requiresAudio && !tracks.contains(where: { $0.kind == .audio && $0.isSelected }) {
                deliver(epoch) {
                    $0.stop()
                    $0.onError?(Failure("The separate audio stream did not load. Refresh the website link or choose another quality."))
                }
                return
            }
            let fps = getDouble("container-fps") ?? 0
            guard let text = configureOverlay(tracks, epoch: epoch) else { return }
            stateLock.lock()
            guard epoch == loadEpoch else { stateLock.unlock(); return }
            fileReady = true
            cadence = SourceCadence(container: fps)
            stateLock.unlock()
            let length = getDouble("duration") ?? 0
            let canSeek = getPropertyString("seekable") == "yes"
            let paused = getPropertyString("pause") == "yes"
            let buffering = getPropertyString("paused-for-cache") == "yes"
            deliver(epoch) { player in
                player.onTracksChanged?(tracks)
                player.onSubtitleTextChanged?(text)
                player.onDurationChanged?(length)
                player.onSeekableChanged?(canSeek)
                player.onLoaded?()
                player.onPauseChanged?(paused)
                player.onBufferingChanged?(buffering)
                player.stateLock.lock()
                if player.loadEpoch == epoch { player.initialStatePublished = true }
                player.stateLock.unlock()
                player.renderQueue.async { [weak player] in player?.renderNewFrame() }
            }

        case MPV_EVENT_SEEK:
            stateLock.lock()
            if submittedSeek?.epoch == epoch { submittedSeek?.started = true }
            stateLock.unlock()
        case MPV_EVENT_PLAYBACK_RESTART:
            // FILE_LOADED can still describe the retiring video output.
            // Even a stale REDRAW can be pending after a paused seek.
            // Keep videoSize nil until mpv starts this entry's timeline.
            outputStarted = true
            publishVideoParameters(epoch)
            stateLock.lock()
            let seek = submittedSeek
            stateLock.unlock()
            if let seek, seek.epoch == epoch, seek.started {
                completeSeek(seek, failed: false)
            }
        case MPV_EVENT_END_FILE:
            guard let data = event.pointee.data else { return }
            let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
            startedEntry = nil
            guard end.playlist_entry_id == active.entry else { return }
            if end.reason == MPV_END_FILE_REASON_ERROR || end.reason == MPV_END_FILE_REASON_REDIRECT {
                let issue: Failure
                if !active.source.isStream {
                    issue = Failure(String(cString: mpv_error_string(end.error)))
                } else if let lastIssue {
                    issue = lastIssue
                } else if active.source.originalURL.pathExtension.lowercased() == "mpd" {
                    issue = Failure("MPEG-DASH playback failed. Check the MPD and whether this FFmpeg build includes the DASH demuxer.")
                } else if end.reason == MPV_END_FILE_REASON_REDIRECT {
                    issue = Failure("External playlists cannot be opened here. Enter a direct media URL or a website.")
                } else if end.error == MPV_ERROR_LOADING_FAILED.rawValue {
                    issue = Failure("Connection failed. Check the media link and server.", reason: .transient)
                } else {
                    issue = Failure("This stream could not be decoded. Check protocol and container support in this mpv/FFmpeg build.")
                }
                deliver(epoch) { $0.onError?(issue) }
            } else if end.reason == MPV_END_FILE_REASON_EOF {
                deliverPlaybackEnd(epoch)
            }
        default: break
        }
    }

    /// Events already queued for the UI can predate a newer seek in the
    /// same file. A pending seek has no stable subtitle or EOF position.
    private var settledSeek: UInt64? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return seeking ? nil : lastSeekGeneration
    }

    private func deliverPlaybackEnd(_ epoch: UInt64) {
        guard let timeline = settledSeek else { return }
        deliver(epoch) { player in
            if player.settledSeek == timeline { player.onPlaybackEnded?() }
        }
    }

    // MARK: Transport

    @discardableResult
    private func invalidate(startPaused: Bool = false) -> UInt64 {
        stateLock.lock()
        pauseRequested = startPaused
        loadEpoch &+= 1
        let epoch = loadEpoch
        fileReady = false
        initialStatePublished = false
        cadence = SourceCadence(container: nil)
        videoSize = nil
        videoColor = nil
        surfaceDrops = 0
        boundarySkips = 0
        colorBoundary = 0
        requestDelayLocked(0, renew: true)
        pendingSeek = nil
        submittedSeek = nil
        holdForSeek = false
        frames.clear()
        transitionImage = nil
        timedDrawUntil = 0
        receiver = nil
        mediaGeneration &+= 1
        observedPlaybackTime = 0
        _pendingTimePos = nil
        stateLock.unlock()
        renderQueue.async { [weak self] in
            self?.pixelBufferPool = nil
        }
        return epoch
    }

    func stop() {
        invalidate()
        transportQueue.async { [weak self] in
            guard let self else { return }
            self.handleLock.lock(); defer { self.handleLock.unlock() }
            self.session = nil
            self.command(["stop"])
        }
    }

    func load(_ source: MediaSource, headers: HTTPHeaders = HTTPHeaders(), audio: MediaSource? = nil,
              network: NetworkConfiguration = NetworkConfiguration(), startPaused: Bool = false) {
        let epoch = invalidate(startPaused: startPaused)
        transportQueue.async { [weak self] in
            guard let self, self.isCurrent(epoch) else { return }
            self.open(source, headers: headers, audio: audio, network: network, startPaused: startPaused, epoch: epoch)
        }
    }

    private func open(_ source: MediaSource, headers: HTTPHeaders, audio: MediaSource?,
                      network: NetworkConfiguration, startPaused: Bool, epoch: UInt64) {
        handleLock.lock(); defer { handleLock.unlock() }
        stateLock.lock()
        let available = renderContext != nil && !shuttingDown
        stateLock.unlock()
        guard let handle, available else {
            deliver(epoch) { $0.onError?(Failure("The mpv playback engine is unavailable.")) }
            return
        }
        session = nil
        var options = [String: String]()
        if source.isStream {
            guard networkAvailable, let scheme = source.originalURL.scheme,
                  getPropertyString("protocol-list")?.split(separator: ",").contains(Substring(scheme)) == true else {
                command(["stop"])
                deliver(epoch) { $0.onError?(Failure("This build of libmpv cannot safely open the requested protocol.")) }
                return
            }
            options = network.effective(live: source.kind == .liveStream).mpvOptions
            options["autoload-files"] = "no"
            for name in options.keys where getPropertyString("option-info/\(name)/name") == nil {
                command(["stop"])
                deliver(epoch) { $0.onError?(Failure(missingNetworkOption: name)) }
                return
            }
            options.merge(headers.playbackOptions) { _, value in value }
            if let audio {
                guard let scheme = audio.originalURL.scheme, ["http", "https"].contains(scheme) else {
                    deliver(epoch) { $0.onError?(Failure("Unsupported external audio protocol.")) }
                    return
                }
                // With autoload-files=no, mpv 0.42 opens an explicit
                // sidecar but leaves aid=no. Video-only variants have one
                // external track. Require and verify its selection.
                options["audio-files-append"] = audio.playbackArgument
                options["aid"] = "1"
            }
        }
        // Start a paused replacement paused, before the audio device starts.
        options["pause"] = startPaused ? "yes" : "no"
        let values = options.flatMap { [$0.key, $0.value] }
        let strings = values.map { strdup($0) }
        defer { strings.forEach { free($0) } }
        var pairs: [UnsafePointer<CChar>?] = strings.map { UnsafePointer($0) }
        var entry: Int64 = -1
        guard !strings.contains(nil),
              srv_mpv_load(handle, source.playbackArgument, &pairs, options.count, &entry) >= 0 else {
            command(["stop"])
            deliver(epoch) { $0.onError?(Failure("mpv rejected the playback request. Check the installed libmpv version.")) }
            return
        }
        session = Session(entry: entry, epoch: epoch, source: source, requiresAudio: audio != nil)
    }

    // Keep libmpv calls off the main thread, including the wait for a
    // concurrent loadfile or decoder operation to release handleLock.
    private func setTransportProperty(_ name: String, _ value: String, perFile: Bool = true) {
        stateLock.lock()
        defer { stateLock.unlock() }
        enqueuePropertyLocked(name, value, perFile: perFile)
    }

    private func enqueuePropertyLocked(_ name: String, _ value: String, perFile: Bool = true) {
        let epoch = loadEpoch
        transportQueue.async { [weak self] in
            guard let self, !perFile || self.isCurrent(epoch) else { return }
            self.handleLock.lock(); defer { self.handleLock.unlock() }
            guard let handle = self.handle else { return }
            mpv_set_property_string(handle, name, value)
        }
    }

    func setPlaybackRate(_ rate: Double) {
        guard rate.isFinite, (0.25...4).contains(rate) else { return }
        setTransportProperty("speed", String(rate), perFile: false)
    }

    func setPaused(_ paused: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        pauseRequested = paused
        if paused {
            timedDrawUntil = 0
            receiver = nil
            requestDelayLocked(0)
            frames.paused(at: CACurrentMediaTime())
        }
        enqueuePropertyLocked("pause", paused ? "yes" : "no")
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        stateLock.lock()
        guard fileReady else { stateLock.unlock(); return }
        mediaGeneration &+= 1
        let schedule = !seeking
        colorBoundary = 0
        lastSeekGeneration = mediaGeneration
        pendingSeek = SeekRequest(epoch: loadEpoch, generation: lastSeekGeneration, seconds: max(0, seconds))
        _pendingTimePos = nil
        holdForSeek = holdForSeek || frames.latest != nil || transitionImage != nil
        frames.clear()
        transitionImage = nil
        timedDrawUntil = 0
        receiver = nil
        requestDelayLocked(0, renew: true)
        stateLock.unlock()
        if schedule { transportQueue.async { [weak self] in self?.submitSeek() } }
    }

    private func submitSeek() {
        stateLock.lock()
        guard let seek = pendingSeek, submittedSeek == nil, fileReady,
              seek.epoch == loadEpoch else { stateLock.unlock(); return }
        submittedSeek = seek
        pendingSeek = nil
        stateLock.unlock()
        if !command(["seek", String(seek.seconds), "absolute+exact"]) {
            completeSeek(seek, failed: true)
        }
    }

    private func completeSeek(_ seek: SeekRequest, failed: Bool) {
        let position = getDouble("time-pos")
        let atEnd = getPropertyString("eof-reached") == "yes"
        stateLock.lock()
        guard seek.epoch == loadEpoch, submittedSeek?.generation == seek.generation else {
            stateLock.unlock()
            return
        }
        submittedSeek = nil
        if pendingSeek != nil {
            stateLock.unlock()
            transportQueue.async { [weak self] in self?.submitSeek() }
            return
        }
        if let position, position.isFinite { observedPlaybackTime = position }
        stateLock.unlock()
        // A seek within the same cue may produce no sub-text change.
        // Restore a snapshot even if all intermediate notifications were discarded.
        let text = getPropertyString("sub-text") ?? ""
        let redraw = !failed && getPropertyString("pause") == "yes" ? seek.generation : nil
        deliver(seek.epoch) { player in
            guard player.settledSeek == seek.generation else { return }
            player.onSubtitleTextChanged?(text)
            if failed { player.onSeekableChanged?(false) }
            if let position, position.isFinite { player.onTimeChanged?(position) }
            player.onSeekingChanged?(false)
            if atEnd { player.onPlaybackEnded?() }
            // A seek issued by onLoaded can finish before that callback
            // returns. Enqueue from here, after initial state was delivered.
            // Paused libmpv may have cleared the update flag by then.
            player.renderQueue.async { [weak player] in player?.renderNewFrame(redrawAfterSeek: redraw) }
        }
    }

    func setVolume(_ percent: Double) {
        guard percent.isFinite else { return }
        setTransportProperty("volume", String(min(100, max(0, percent))), perFile: false)
    }

    func setMuted(_ muted: Bool) {
        setTransportProperty("mute", muted ? "yes" : "no", perFile: false)
    }

    /// Queue property changes off the Metal draw path. Delay only our own
    /// contribution, preserving any audio-delay configured in mpv.
    func setInterpolationEnabled(_ enabled: Bool, receiver: FramePairReceiver? = nil,
                                 forLoad epoch: UInt64? = nil, generation: UInt64? = nil) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let epoch, loadEpoch != epoch { return }
        if let generation, mediaGeneration != generation { return }
        if enabled && pauseRequested { return }
        self.receiver = enabled ? receiver : nil
        receiveUntil = CACurrentMediaTime() + 0.25
        standaloneDelay = enabled && receiver == nil
        if !enabled { requestDelayLocked(0) }
    }

    func detach(_ feed: FramePairReceiver) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard receiver === feed else { return }
        receiver = nil
        requestDelayLocked(0)
    }

    /// stateLock serializes requests from draw, publication and transport.
    /// The render queue never calls client properties or waits on handleLock.
    private func requestDelayLocked(_ delay: Double, renew: Bool = false) {
        guard renew || abs(requestedDelay - delay) > 0.002 else { return }
        delayRevision &+= 1
        let revision = delayRevision
        requestedDelay = delay
        transportQueue.async { [weak self] in self?.applyInterpolationDelay(delay, revision: revision) }
    }

    private func applyInterpolationDelay(_ delay: Double, revision: UInt64, attempt: Int = 0) {
        handleLock.lock(); defer { handleLock.unlock() }
        guard let handle, abs(appliedInterpolationDelay - delay) > 0.002 else { return }
        stateLock.lock()
        let current = !shuttingDown && revision == delayRevision
        stateLock.unlock()
        guard current else { return }
        if appliedInterpolationDelay == 0 {
            baselineAudioDelay = getDouble("audio-delay") ?? 0
        }
        if writeAudioDelay(handle, baselineAudioDelay + delay) {
            appliedInterpolationDelay = delay
        } else if attempt < 2 {
            // mpv may reject a property write during track setup. A newer
            // request (including a seek or a new load) retires this retry.
            transportQueue.asyncAfter(deadline: .now() + .milliseconds(attempt == 0 ? 50 : 150)) { [weak self] in
                self?.applyInterpolationDelay(delay, revision: revision, attempt: attempt + 1)
            }
        } else {
            print("CinePier: mpv couldn't apply motion audio compensation after three attempts.")
        }
    }

    /// Read the property map once on the event thread. In particular, never
    /// block the draw or software render queue on synchronous client calls.
    private func videoParameters(_ name: String) -> [String: String] {
        guard let handle else { return [:] }
        var node = mpv_node()
        guard mpv_get_property(handle, name, MPV_FORMAT_NODE, &node) >= 0 else { return [:] }
        defer { mpv_free_node_contents(&node) }
        guard node.format == MPV_FORMAT_NODE_MAP, let list = node.u.list?.pointee else { return [:] }
        var result = [String: String]()
        for i in 0..<Int(list.num) {
            guard let raw = list.keys[i] else { continue }
            let key = String(cString: raw)
            let value = list.values[i]
            switch value.format {
            case MPV_FORMAT_STRING: result[key] = String(cString: value.u.string)
            case MPV_FORMAT_DOUBLE: result[key] = String(value.u.double_)
            case MPV_FORMAT_INT64: result[key] = String(value.u.int64)
            default: break
            }
        }
        return result
    }

    private func publishVideoParameters(_ epoch: UInt64) {
        handleLock.lock()
        defer { handleLock.unlock() }
        guard session?.epoch == epoch, let w = getInt64("dwidth"), let h = getInt64("dheight"),
              w > 0, h > 0 else { return }
        let size = PixelSize(Int(w), Int(h))
        let raw = videoParameters("video-params")
        let output = videoParameters("video-out-params")
        let preserved = preservesRGB && output["primaries"] == "bt.709" && output["gamma"] == "bt.1886"
            && output["colormatrix"] == raw["colormatrix"] && output["colorlevels"] == raw["colorlevels"]
        let pixelFormat = raw["pixelformat"]
        let peak = raw["max-luma"].flatMap(Double.init) ?? 0
        let info = ColorInfo(gamma: raw["gamma"], primaries: raw["primaries"],
                             maxLuminance: (0...10000).contains(peak) ? peak : 0,
                             bitDepth: VideoMath.bitDepth(fromPixelFormat: pixelFormat),
                             pixelFormat: pixelFormat, matrix: raw["colormatrix"], range: raw["colorlevels"],
                             signalPreserved: preserved)
        stateLock.lock()
        guard loadEpoch == epoch, fileReady, size != videoSize || info != videoColor else {
            stateLock.unlock()
            return
        }
        // video-params can describe an upcoming picture while the VO still
        // holds the previous transfer. Post-filter matrix and range can
        // confirm a change, but the neutral tags hide PQ→HLG at equal range.
        // With no per-frame transfer in the SW API, retire ambiguous updates
        // at a running encoding boundary. A new file or seek already flushed
        // the VO. Pause freezes the last confirmed image and its tags.
        if let old = videoColor, !seeking, size != videoSize || !old.sameEncoding(as: info) {
            if transitionImage == nil, let confirmed = frames.paused(at: CACurrentMediaTime()) {
                colorBoundary = 2
                transitionImage = confirmed
            }
            mediaGeneration &+= 1
            frames.clear()
            timedDrawUntil = 0
            receiver = nil
            requestDelayLocked(0)
        }
        videoColor = info
        videoSize = size
        let publish = transitionImage == nil
        stateLock.unlock()
        if publish { deliverColor(info, epoch: epoch) }
        renderQueue.async { [weak self] in self?.renderNewFrame() }
    }

    private func deliverColor(_ info: ColorInfo, epoch: UInt64) {
        deliver(epoch) { player in
            player.stateLock.lock()
            let current = player.videoColor == info && player.transitionImage == nil
            player.stateLock.unlock()
            if current { player.onColorInfoChanged?(info) }
        }
    }

    func setAudioTrack(_ id: Int64) {
        setTransportProperty("aid", String(id))
    }

    /// Switch the active embedded subtitle track by id, or pass `nil` to turn
    /// embedded subtitles off. (These are the container's own subtitles,
    /// rendered by mpv into the frame — separate from the app's AI subtitles.)
    func setSubtitleTrack(_ id: Int64?) {
        setTransportProperty("sid", id.map(String.init) ?? "no")
    }

    /// Reads mpv's current `track-list` and delivers it on the main queue.
    /// Safe to call from the event thread — the mpv client API is thread-safe.
    private func publishTracks(_ epoch: UInt64) {
        let timeline = settledSeek
        let tracks = readTracks()
        guard let text = configureOverlay(tracks, epoch: epoch) else { return }
        deliver(epoch) {
            $0.onTracksChanged?(tracks)
            if let timeline, $0.settledSeek == timeline { $0.onSubtitleTextChanged?(text) }
        }
    }

    private func configureOverlay(_ tracks: [Track], epoch: UInt64) -> String? {
        // Bitmap subtitles stay in mpv. Hold the session lock from the
        // identity check through the global sub-visibility write.
        let overlay = tracks.contains { $0.isSelected && $0.isTextSubtitle }
        handleLock.lock(); defer { handleLock.unlock() }
        guard let handle, session?.epoch == epoch, isCurrent(epoch) else { return nil }
        mpv_set_property_string(handle, "sub-visibility", overlay ? "no" : "yes")
        return overlay ? (getPropertyString("sub-text") ?? "") : ""
    }

    private func readTracks() -> [Track] {
        handleLock.lock(); defer { handleLock.unlock() }
        guard let handle else { return [] }
        var count: Int64 = 0
        guard mpv_get_property(handle, "track-list/count", MPV_FORMAT_INT64, &count) >= 0,
              count > 0 else { return [] }

        var tracks: [Track] = []
        for index in 0..<count {
            var id: Int64 = 0
            mpv_get_property(handle, "track-list/\(index)/id", MPV_FORMAT_INT64, &id)
            let type = getPropertyString("track-list/\(index)/type") ?? "unknown"
            let title = getPropertyString("track-list/\(index)/title")
            let lang = getPropertyString("track-list/\(index)/lang")
            var isDefault: Int32 = 0
            mpv_get_property(handle, "track-list/\(index)/default", MPV_FORMAT_FLAG, &isDefault)
            var isSelected: Int32 = 0
            mpv_get_property(handle, "track-list/\(index)/selected", MPV_FORMAT_FLAG, &isSelected)
            tracks.append(Track(id: id,
                                kind: Track.Kind(rawValue: type) ?? .unknown,
                                title: title,
                                lang: lang,
                                isDefault: isDefault != 0,
                                isSelected: isSelected != 0,
                                codec: getPropertyString("track-list/\(index)/codec")))
        }
        return tracks
    }

    /// mpv returns a heap-allocated C string that must be freed with mpv_free.
    /// Empty strings become nil so the UI can fall back to a generic label.
    private func getPropertyString(_ name: String) -> String? {
        handleLock.lock(); defer { handleLock.unlock() }
        guard let handle, let cString = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(cString) }
        let value = String(cString: cString)
        return value.isEmpty ? nil : value
    }

    /// Read back the effective libmpv settings without exposing arbitrary
    /// player options, URLs or HTTP headers to diagnostics.
    var tlsConfiguration: (verifiesPeer: Bool, caFile: String?) {
        (getPropertyString("options/tls-verify") == "yes", getPropertyString("options/tls-ca-file"))
    }

    /// Point-in-time audio clock diagnostics. Never query libmpv from
    /// draw, GPU completion or presentation callbacks.
    var discardsAudio: Bool { getPropertyString("options/ao") == "null" }
    var activeAudioDriver: String? { getPropertyString("current-ao") }
    var audioPresentationTime: Double? { getDouble("audio-pts") }

    /// Point-in-time diagnostic readback. Never poll from a draw callback.
    var effectiveControls: (rate: Double?, volume: Double?, muted: Bool?) {
        (getDouble("speed"), getDouble("volume"), getPropertyString("mute").map { $0 == "yes" })
    }

    /// Cached observed playback position for timeline clients. Rendering
    /// uses frame-target/arrival clocks, not this asynchronous property.
    var playbackTime: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return observedPlaybackTime
    }

    // MARK: Frame output

    /// Runs exclusively on `renderQueue` (triggered by mpv's update
    /// callback). If mpv has a new video frame ready, software-renders it
    /// into a pooled CVPixelBuffer and publishes it via `latestFrame`,
    /// which the Metal draw loop consumes without doing any mpv work itself.
    private func renderNewFrame(redrawAfterSeek: UInt64? = nil, notifiedAt: Double? = nil,
                                retry: UInt64? = nil, pressureAttempts: Int = 0) {
        stateLock.lock()
        let context = renderContext
        let isShuttingDown = shuttingDown || !fileReady || !initialStatePublished || seeking || (retry != nil && retry != mediaGeneration)
        let generation = mediaGeneration
        // While paused, the VO may already have moved its pending image
        // to cur_frame before PLAYBACK_RESTART. No more callbacks will
        // arrive in that case. videoSize gates this redraw on the current
        // entry having started, and the seek guard still applies.
        let redrawMissing = frames.latest == nil && transitionImage == nil &&
            (pauseRequested || redrawAfterSeek == generation)
        let now = CACurrentMediaTime()
        let canPrepare = (receiver != nil && receiveUntil >= now) || timedDrawUntil >= now
        let leadLimit = maximumLead
        let clock = renderClock
        let dimensions = videoSize
        let color = videoColor
        let changing = transitionImage != nil
        stateLock.unlock()
        guard let context, let clock, let dimensions, !isShuttingDown else { return }

        let flags = mpv_render_context_update(context)
        let updated = flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0
        guard retry != nil || redrawMissing || updated else { return }

        var frameInfo = mpv_render_frame_info()
        let infoStatus = withUnsafeMutablePointer(to: &frameInfo) { pointer in
            mpv_render_context_get_info(context, mpv_render_param(
                type: MPV_RENDER_PARAM_NEXT_FRAME_INFO, data: UnsafeMutableRawPointer(pointer)))
        }
        // The mpv time API is explicitly safe on render threads. The
        // handle remains live through this queued invocation (see shutdown).
        let targetHostTime = infoStatus >= 0
            ? MotionClock.target(frameInfo.target_time, nowUS: mpv_get_time_us(clock), host: CACurrentMediaTime())
            : nil
        let repeated = frameInfo.flags & UInt64(MPV_RENDER_FRAME_INFO_REDRAW.rawValue | MPV_RENDER_FRAME_INFO_REPEAT.rawValue) != 0
        if changing {
            stateLock.lock()
            let hold = generation != mediaGeneration || pauseRequested || repeated || colorBoundary > 0
            if updated && generation == mediaGeneration && !pauseRequested && !repeated && colorBoundary > 0 {
                colorBoundary -= 1
                boundarySkips &+= 1
            }
            stateLock.unlock()
            if hold {
                if updated { skipUpdate(context) }
                return
            }
        }
        let width = dimensions.width
        let height = dimensions.height
        guard VideoMath.canAllocatePlaybackFrame(width: width, height: height) else {
            stateLock.lock()
            guard mediaGeneration == generation else { stateLock.unlock(); return }
            fileReady = false
            frames.clear()
            transitionImage = nil
            receiver = nil
            let epoch = loadEpoch
            stateLock.unlock()
            deliver(epoch) { $0.onError?(Failure("The video dimensions exceed this renderer’s frame size limit.")) }
            return
        }

        let preferred = PipelineFormat.storage(for: color)
        let storage: PipelineFormat.Storage = rejectedFormats.contains(preferred) ? .bgr0 : preferred
        if pixelBufferPool?.size != dimensions || pixelBufferPool?.storage != storage {
            pixelBufferPool = PlaybackSurfacePool(size: dimensions, storage: storage)
        }
        guard let pool = pixelBufferPool else {
            failVideoOutput(generation)
            return
        }
        let lease: CVPixelBuffer?
        do {
            lease = try pool.acquire() ?? retryAfterTrimming(pool, generation: generation)
        } catch {
            failVideoOutput(generation)
            return
        }
        guard let pixelBuffer = lease else {
            // Never overwrite an in-flight texture. Only real VO updates
            // consume a frame. A paused retry need not advance mpv again.
            if updated { skipUpdate(context) }
            stateLock.lock()
            if updated && !repeated && generation == mediaGeneration { surfaceDrops &+= 1 }
            let retryPaused = pauseRequested && generation == mediaGeneration
            stateLock.unlock()
            if retryPaused, pausedRetry != generation {
                guard let delay = PlaybackSurfacePool.retryDelay(after: pressureAttempts) else {
                    failVideoOutput(generation)
                    return
                }
                pausedRetry = generation
                renderQueue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                    guard let self, self.pausedRetry == generation else { return }
                    self.pausedRetry = nil
                    self.stateLock.lock()
                    let paused = self.pauseRequested && generation == self.mediaGeneration
                    self.stateLock.unlock()
                    if paused { self.renderNewFrame(retry: generation, pressureAttempts: pressureAttempts + 1) }
                }
            }
            return
        }
        pausedRetry = nil
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else {
            failVideoOutput(generation)
            return
        }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            failVideoOutput(generation)
            return
        }

        var size: [Int32] = [Int32(width), Int32(height)]
        var stride: Int = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let formatName = storage.rawValue

        // Only release a frame early with a trustworthy nearby target.
        // PlaybackFrames keeps it invisible until that time. mpv retains
        // its usual blocking clock for redraws and untimed inputs.
        let renderStartedAt = CACurrentMediaTime()
        let lead = (targetHostTime ?? renderStartedAt) - renderStartedAt
        var block: Int32 = canPrepare && !repeated && lead > 0 && lead <= leadLimit ? 0 : 1
        let status = formatName.withCString { format -> Int32 in
            size.withUnsafeMutableBufferPointer { sizePointer in
                withUnsafeMutablePointer(to: &stride) { stridePointer -> Int32 in
                    var params = [
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE,
                                         data: UnsafeMutableRawPointer(sizePointer.baseAddress)),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT,
                                         data: UnsafeMutableRawPointer(mutating: format)),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE,
                                         data: UnsafeMutableRawPointer(stridePointer)),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER,
                                         data: baseAddress),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                    ]
                    return withUnsafeMutablePointer(to: &block) { pointer in
                        params.insert(mpv_render_param(type: MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,
                                                       data: UnsafeMutableRawPointer(pointer)), at: 0)
                        return mpv_render_context_render(context, &params)
                    }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        guard status >= 0 else {
            // bgra and rgba64le are optional mpv formats. Retry even a
            // paused first picture, exactly once, with documented bgr0.
            guard storage != .bgr0 else { failVideoOutput(generation); return }
            rejectedFormats.insert(storage)
            pixelBufferPool = nil
            renderQueue.async { [weak self] in self?.renderNewFrame(retry: generation) }
            return
        }

        let arrivalHostTime = CACurrentMediaTime()
        stateLock.lock()
        guard generation == mediaGeneration, dimensions == videoSize,
              !(transitionImage != nil && pauseRequested) else { stateLock.unlock(); return }
        let oldFrame = frames.latest
        let nominal = cadence.interval
        let timeSeconds = repeated ? (oldFrame?.timeSeconds ?? arrivalHostTime) : (targetHostTime ?? arrivalHostTime)
        let consumer = receiveUntil >= arrivalHostTime ? receiver : nil
        if pauseRequested || (!standaloneDelay && consumer == nil) {
            requestDelayLocked(0)
        } else if let oldFrame, oldFrame.generation == generation {
            // mpv audio-delay is a media-time offset. Playback speed affects
            // the corresponding host duration, not this value.
            let interval = timeSeconds - oldFrame.timeSeconds
            if let nominal {
                requestDelayLocked(nominal)
            } else if requestedDelay == 0, (1.0 / 120...0.1).contains(interval) {
                requestDelayLocked(interval)
            }
        }
        let redraw = repeated && oldFrame != nil
        frameSequence.publish(redraw: redraw)
        let frame = Frame(pixelBuffer: pixelBuffer,
                          timeSeconds: timeSeconds,
                          arrivalHostTime: arrivalHostTime,
                          nominalInterval: nominal,
                          serial: frameSequence.publication,
                          inputSerial: frameSequence.input,
                          redraw: redraw,
                          generation: generation,
                          notifiedAt: notifiedAt,
                          renderStartedAt: renderStartedAt,
                          hasTarget: !repeated && targetHostTime != nil,
                          color: color, surfaceDrops: surfaceDrops, boundarySkips: boundarySkips)
        frames.append(frame)
        holdForSeek = false
        // A seek can supersede the hold and resume in the same pending
        // encoding. Re-confirm metadata on every generation's first frame.
        let publish = oldFrame == nil
        let epoch = loadEpoch
        transitionImage = nil
        colorBoundary = 0
        stateLock.unlock()
        if publish, let color { deliverColor(color, epoch: epoch) }
        if !redraw, let oldFrame { consumer?.receive(previous: oldFrame, current: frame) }
    }

    /// Most recently rendered frame; consumed by the Metal draw loop.
    /// Thread-safe.
    var latestFrame: Frame? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return frames.latest ?? transitionImage
    }

    private func skipUpdate(_ context: OpaquePointer) {
        var skip: Int32 = 1
        withUnsafeMutablePointer(to: &skip) { value in
            var params = [mpv_render_param(type: MPV_RENDER_PARAM_SKIP_RENDERING, data: UnsafeMutableRawPointer(value)),
                          mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)]
            _ = mpv_render_context_render(context, &params)
        }
    }

    private func retryAfterTrimming(_ pool: PlaybackSurfacePool, generation: UInt64) throws -> CVPixelBuffer? {
        stateLock.lock()
        if generation == mediaGeneration { frames.trim() }
        stateLock.unlock()
        return try pool.acquire()
    }

    private func failVideoOutput(_ generation: UInt64) {
        stateLock.lock()
        guard mediaGeneration == generation else { stateLock.unlock(); return }
        let epoch = loadEpoch
        fileReady = false
        frames.clear()
        transitionImage = nil
        receiver = nil
        requestDelayLocked(0)
        stateLock.unlock()
        deliver(epoch) { $0.onError?(Failure("Unable to allocate or render the video surface.")) }
    }

    @discardableResult
    private func command(_ args: [String]) -> Bool {
        handleLock.lock(); defer { handleLock.unlock() }
        guard let handle else { return false }
        let cStrings = args.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        var argv: [UnsafePointer<CChar>?] = cStrings.map { UnsafePointer($0) }
        argv.append(nil)
        return !cStrings.contains(nil) && mpv_command(handle, &argv) >= 0
    }

    private func getDouble(_ name: String) -> Double? {
        handleLock.lock(); defer { handleLock.unlock() }
        guard let handle else { return nil }
        var value: Double = 0
        guard mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &value) >= 0 else { return nil }
        return value
    }

    private func getInt64(_ name: String) -> Int64? {
        handleLock.lock(); defer { handleLock.unlock() }
        guard let handle else { return nil }
        var value: Int64 = 0
        guard mpv_get_property(handle, name, MPV_FORMAT_INT64, &value) >= 0 else { return nil }
        return value
    }
}
