import AppKit
import Combine
import UniformTypeIdentifiers
import Speech
import SuperResCore

/// Owns the libmpv playback engine (`MPVPlayer`), exposes playback state to
/// SwiftUI, and vends decoded video frames to the Metal renderer. mpv plays
/// every container/codec its bundled ffmpeg supports (MKV, WebM, FLAC, ...)
/// natively — no conversion step.
final class PlayerViewModel: ObservableObject {

    /// Refresh channel for the settings menus (video context menu + "Video"
    /// menu-bar menu). Menus must NOT observe the view model itself:
    /// `pipelineStatus` updates every second, and rebuilding an open NSMenu
    /// that often makes it flash and impossible to click. This object fires
    /// only when a value the menus actually display changes.
    final class MenuState: ObservableObject {
        fileprivate func changed() { objectWillChange.send() }
    }
    let menuState = MenuState()

    // MARK: Published UI state

    @Published private var playback = PlaybackStateMachine() {
        didSet { if playback != oldValue { menuState.changed() } }
    }
    var playbackState: PlaybackStateMachine.Phase { playback.state }
    var isPlaying: Bool { playback.state == .playing }
    var wantsPlayback: Bool { playback.wantsPlayback }
    var isLoaded: Bool { playback.ready }
    var isResolving: Bool { playback.state == .resolving }
    var isLive: Bool { mediaSource?.kind == .liveStream || resolvedLive }
    @Published private(set) var metrics = PlaybackMetrics()
    @Published private(set) var retryAttempt = 0
    private var network = NetworkConfiguration()
    var activeCache: NetworkConfiguration.Effective { network.effective(live: isLive) }
    private var retryTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    /// The playback position lives on its own observable surface because it
    /// changes many times per second. Most of ContentView observes this model
    /// and should not redraw for clock ticks.
    let playbackClock = PlaybackClock()
    var currentTime: Double {
        get { playbackClock.currentTime }
        set { playbackClock.currentTime = newValue }
    }
    @Published var duration: Double = 0 {
        // Menus only care whether a video is loaded at all (item enabling);
        // ordinary duration refinements shouldn't rebuild an open menu.
        didSet { if (oldValue == 0) != (duration == 0) { menuState.changed() } }
    }
    @Published var videoTitle: String = "No video loaded"
    @Published var isScrubbing = false
    // mpv auto-pauses at EOF. Keep explicit pause intent separate so a
    // paused seek to the last frame cannot unexpectedly start another movie.
    private var userPaused = false
    private var endedWhileScrubbing = false

    /// Playback volume, 0...100 (mpv's software volume). Persisted; mute is
    /// deliberately not (a fresh launch shouldn't start silent).
    @Published var volume: Double = 100 {
        didSet {
            mpv.setVolume(volume)
            preferences.set(volume, .volume)
        }
    }
    @Published var isMuted = false {
        // Drives the Playback menu's Mute/Unmute label.
        didSet {
            mpv.setMuted(isMuted)
            if oldValue != isMuted { menuState.changed() }
        }
    }

    /// Set when a file fails to open/decode, so the UI can say why nothing
    /// is playing instead of silently showing a black view.
    @Published var playbackErrorMessage: String?
    @Published private(set) var seekable = false {
        didSet { if oldValue != seekable { menuState.changed() } }
    }
    @Published private(set) var playbackRate = 1.0
    var canPlayPause: Bool { isLoaded }
    var canSeek: Bool { isLoaded && duration > 0 && seekable }
    var canProcessLocalFile: Bool { isLoaded && duration > 0 && currentVideoURL != nil }
    /// Output headroom and the SDR preview do not change source encoding.
    /// Remember an HDR segment even when playback returns to SDR.
    @Published private var sourceExportRestriction: String? {
        didSet { if oldValue != sourceExportRestriction { menuState.changed() } }
    }
    var videoExportRestriction: String? {
        guard mediaSource?.localFile != nil else { return localOnlyReason }
        if let sourceExportRestriction { return sourceExportRestriction }
        guard canProcessLocalFile, colorInfo != nil else { return "Waiting for video and color information." }
        return nil
    }
    var localOnlyReason: String {
        mediaSource?.localFile == nil ? "Export and AI subtitle generation require a local file." : ""
    }

    func setPlaybackRate(_ rate: Double) {
        guard rate.isFinite, (0.25...4).contains(rate) else { return }
        mpv.setPlaybackRate(rate)
        playbackRate = rate
        menuState.changed()
    }

    // MARK: Audio / subtitle track selection (the container's own streams)

    @Published private(set) var videoCodec: String?
    var audioCodec: String? {
        audioTracks.first(where: { $0.id == currentAudioTrackID })?.codec
    }

    /// Selectable audio tracks in the current file (languages, commentary).
    @Published private(set) var audioTracks: [MPVPlayer.Track] = [] {
        didSet { if oldValue != audioTracks { menuState.changed() } }
    }
    /// Embedded subtitle tracks in the current file — mpv renders these into
    /// the frame, separate from the app's AI-generated subtitles.
    @Published private(set) var subtitleTracks: [MPVPlayer.Track] = [] {
        didSet { if oldValue != subtitleTracks { menuState.changed() } }
    }
    /// mpv id of the active audio track (0 = none selected yet).
    @Published private(set) var currentAudioTrackID: Int64 = 0 {
        didSet { if oldValue != currentAudioTrackID { menuState.changed() } }
    }
    /// mpv id of the active embedded subtitle track (0 = off).
    @Published private(set) var currentSubtitleTrackID: Int64 = 0 {
        didSet { if oldValue != currentSubtitleTrackID { menuState.changed() } }
    }

    /// Source metadata is independent of what the active layer presented.
    @Published private(set) var colorInfo: MPVPlayer.ColorInfo? {
        didSet {
            if colorInfo?.isHDR == true, sourceExportRestriction == nil {
                sourceExportRestriction = VideoExporter.hdrExportReason
            }
            if oldValue?.bypassSDREffects != colorInfo?.bypassSDREffects { menuState.changed() }
            if let oldValue, let colorInfo, oldValue.sameEncoding(as: colorInfo) { return }
            if actualOutput != nil {
                actualOutput = nil
                activeSurface?.requestPresentation()
            }
        }
    }
    @Published var hdrPreference: HDRPreference = .auto {
        didSet {
            guard oldValue != hdrPreference else { return }
            preferences.set(hdrPreference.rawValue, .hdrPreference)
        }
    }
    @Published private(set) var actualOutput: DisplayColor?
    private weak var activeSurface: SurfaceColorState?
    @Published private(set) var embeddedSubtitleText = ""

    // A new SwiftUI surface may overlap its predecessor. Only the newest
    // attached instance may publish actual presentation status.
    func attachDisplay(_ state: SurfaceColorState) {
        activeSurface = state
    }

    func updateOutput(_ value: DisplayColor?, on state: SurfaceColorState) {
        guard activeSurface === state, value != actualOutput else { return }
        actualOutput = value
    }

    var hdrNotice: String? {
        guard let colorInfo, colorInfo.bypassSDREffects else { return nil }
        guard colorInfo.isHDR, VideoSignal(colorInfo) != nil else {
            return "Unverified color signal · SDR fallback · AI off"
        }
        guard let actualOutput else { return "\(colorInfo.description) · Waiting for display · AI off" }
        let output = actualOutput.extended
            ? String(format: "EDR %.2f×", actualOutput.headroom) : "SDR tone mapping"
        return "\(colorInfo.description) · \(output) · Experimental · AI off"
    }

    /// One-line description of whatever long-running background work is in
    /// flight (audio extraction, model downloads, transcription,
    /// translation, export), shown in the UI's status row. nil = idle.
    @Published var statusMessage: String?

    /// Live per-second summary from the Metal renderer: input→output
    /// resolution and real vs. synthesized frame counts — ground truth that
    /// Super Resolution / frame interpolation are actually running.
    @Published var pipelineStatus: String?
    @Published var currentPicture: PictureReadout?
    @Published var currentMotion: MotionReadout? {
        didSet {
            if oldValue?.nominalFPS != currentMotion?.nominalFPS || oldValue?.screenHz != currentMotion?.screenHz {
                menuState.changed()
            }
        }
    }

    // Comparison is transient. It never changes the media, mpv clock,
    // interpolation schedule, saved preferences or export configuration.
    @Published var compareMode: ComparisonMode = .enhanced {
        didSet { if oldValue != compareMode { menuState.changed() } }
    }
    @Published var dividerPosition = 0.5
    @Published var previewOriginal = false
    var comparison: PictureComparison {
        PictureComparison(mode: previewOriginal ? .original : compareMode, position: dividerPosition)
    }
    var hasEffects: Bool { imageEnhancementEnabled || superResolutionEnabled || frameInterpolationMultiplier > 1 }

    @Published var showsHUD = false {
        didSet { if oldValue != showsHUD { menuState.changed() } }
    }

    // Keep the existing setting keys for upgrades. Suppress intermediate
    // Custom saves while installing a whole profile or migrating defaults.
    @Published private(set) var preset: QualityPreset = .auto {
        didSet { if oldValue != preset { menuState.changed() } }
    }
    private var installingPreset = true
    private var lastActivePreset: QualityPreset = .auto
    private var customPreset: QualityPreset.Settings?
    var hasCustomPreset: Bool { customPreset != nil }

    private var qualitySettings: QualityPreset.Settings {
        .init(image: imageMode, strength: enhancementStrength, scale: resolutionMode, motion: motionMode)
    }

    private func manualQualityChange() {
        guard !installingPreset else { return }
        let values = qualitySettings
        guard let encoded = try? JSONEncoder().encode(values) else { return }
        customPreset = values
        preferences.set(encoded, .customQuality)
        preferences.set(QualityPreset.custom.rawValue, .qualityPreset)
        if preset != .custom { preset = .custom }
        if hasEffects { lastActivePreset = .custom }
    }

    func selectPreset(_ choice: QualityPreset) {
        guard let values = choice.settings(custom: customPreset, previousStrength: enhancementStrength) else { return }
        if hasEffects { lastActivePreset = preset }
        installingPreset = true
        defer { installingPreset = false }
        if imageMode != values.image { imageMode = values.image }
        if resolutionMode != values.scale { resolutionMode = values.scale }
        if enhancementStrength != values.strength { enhancementStrength = values.strength }
        if motionMode != values.motion { motionMode = values.motion }
        if !hasEffects {
            compareMode = .enhanced
            previewOriginal = false
        }
        preferences.set(choice.rawValue, .qualityPreset)
        preset = choice
        if hasEffects { lastActivePreset = choice }
    }

    func disableAllEffects() {
        selectPreset(.original)
    }

    func toggleEffects() {
        if hasEffects {
            disableAllEffects()
        } else {
            selectPreset(lastActivePreset)
            if !hasEffects { selectPreset(.auto) }
        }
    }

    func resetPresets() {
        customPreset = nil
        preferences.store.removeObject(forKey: Key.customQuality.rawValue)
        selectPreset(.auto)
        menuState.changed()
    }

    private func restorePreset() {
        if let data = preferences.store.data(forKey: Key.customQuality.rawValue),
           let values = try? JSONDecoder().decode(QualityPreset.Settings.self, from: data),
           (0...1).contains(values.strength) {
            customPreset = values
        }
        installingPreset = false
        if let choice = preferences.string(.qualityPreset).flatMap(QualityPreset.init),
           choice.settings(custom: customPreset, previousStrength: enhancementStrength) == qualitySettings {
            preset = choice
            if hasEffects { lastActivePreset = choice }
        } else if [.imageEnhancementEnabled, .enhancementEngine, .enhancementStrength,
                    .superResolutionEnabled, .upscaleFactor, .scaleMode, .frameInterpolationMultiplier,
                    .motionMode].contains(where: preferences.has) {
            // In particular, an absent motion key used to mean Off.
            manualQualityChange()
        } else {
            selectPreset(.auto)
        }
    }

    // MARK: Video export state

    // Drives the enabled state of Open/Export items in the menus.
    @Published var isExportingVideo = false {
        didSet { if oldValue != isExportingVideo { menuState.changed() } }
    }
    @Published var exportProgress: Double = 0
    private var videoExporter: VideoExporter?

    /// Export gets its own importer so loading a new video (which cancels
    /// `mediaImporter` for subtitles) can't silently kill an export's
    /// repackaging phase.
    private var exportImporter: MediaImporter?

    /// AI Image Enhancer: same-resolution cleanup applied before Super
    /// Resolution. Auto decisions are scoped to the current frame source.
    /// These enhancement/quality settings persist across launches (see
    /// `Defaults` and `restoreSettings()`).
    @Published var imageEnhancementEnabled = true {
        didSet {
            preferences.set(imageEnhancementEnabled, .imageEnhancementEnabled)
            if oldValue != imageEnhancementEnabled { manualQualityChange(); menuState.changed() }
        }
    }
    @Published var enhancementEngine: ImageMode = .auto {
        didSet {
            preferences.set(enhancementEngine.rawValue, .enhancementEngine)
            if oldValue != enhancementEngine { manualQualityChange(); menuState.changed() }
        }
    }
    @Published var enhancementStrength: Double = 0.65 {
        didSet {
            guard enhancementStrength != oldValue else { return }
            preferences.set(enhancementStrength, .enhancementStrength)
            manualQualityChange()
        }
    }

    /// Toggle for enabling/disabling MetalFX Super Resolution upscaling.
    @Published var superResolutionEnabled = true {
        didSet {
            preferences.set(superResolutionEnabled, .superResolutionEnabled)
            if oldValue != superResolutionEnabled { manualQualityChange(); menuState.changed() }
        }
    }

    var imageMode: ImageMode {
        get { imageEnhancementEnabled ? enhancementEngine : .off }
        set {
            if newValue != .off { enhancementEngine = newValue }
            imageEnhancementEnabled = newValue != .off
        }
    }

    @Published private var scaleWhenEnabled: ScaleMode = .auto {
        didSet {
            preferences.set(scaleWhenEnabled.rawValue, .scaleMode)
            if oldValue != scaleWhenEnabled { manualQualityChange(); menuState.changed() }
        }
    }

    var resolutionMode: ScaleMode {
        get { superResolutionEnabled ? scaleWhenEnabled : .off }
        set {
            if newValue != .off { scaleWhenEnabled = newValue }
            superResolutionEnabled = newValue != .off
        }
    }

    // A fixed numeric choice always selects a manual tier. The enabled
    // state remains independent, including when restoring old preferences.
    var upscaleFactor: Double {
        get { scaleWhenEnabled.factor ?? 1 }
        set {
            if let mode = ScaleMode.allCases.first(where: { $0.factor == newValue && $0 != .off }) {
                scaleWhenEnabled = mode
            }
        }
    }

    var pictureRequest: PictureRequest {
        PictureRequest(image: imageMode, scale: resolutionMode, strength: enhancementStrength)
    }

    @Published var motionMode: MotionMode = .off {
        didSet {
            preferences.set(motionMode.rawValue, .motionMode)
            if oldValue != motionMode { manualQualityChange(); menuState.changed() }
        }
    }

    /// Compatibility with the original manual controls and saved 1/2/3 preference.
    var frameInterpolationMultiplier: Int {
        get { motionMode == .off ? 1 : motionMode == .x3 ? 3 : 2 }
        set { motionMode = MotionMode(multiplier: newValue) }
    }

    /// Set by `Renderer` if MetalFX spatial scaling is unsupported on this GPU.
    @Published var superResolutionUnsupported = false {
        didSet { if oldValue != superResolutionUnsupported { menuState.changed() } }
    }

    private let hasMaxModel = NeuralEnhancer.isModelAvailable
    var maxAvailable: Bool { hasMaxModel && videoExportRestriction == nil }
    var maxHelp: String {
        if let sourceExportRestriction { return sourceExportRestriction }
        if !hasMaxModel { return "Max is for local export and requires the optional Real-ESRGAN model. Playback previews Neural." }
        if !canProcessLocalFile { return "Max requires a local video for export. Playback previews Neural." }
        return "Max uses Real-ESRGAN only during export. Playback previews Neural."
    }

    /// Set by `Renderer` if the native MTLFXFrameInterpolator is unavailable
    /// (interpolation still works via the custom warp fallback).
    @Published var nativeFrameInterpolationUnsupported = false

    // MARK: AI Subtitle Generator state

    @Published var subtitleCues: [SubtitleCue] = [] {
        // Menus only show whether cues exist (AI Subtitles enabled state).
        didSet { subtitleTimeline = nil; if oldValue.isEmpty != subtitleCues.isEmpty { menuState.changed() } }
    }
    @Published var subtitlesEnabled = true {
        didSet { if oldValue != subtitlesEnabled { menuState.changed() } }
    }
    @Published var isGeneratingSubtitles = false {
        didSet { if oldValue != isGeneratingSubtitles { menuState.changed() } }
    }
    private var subtitleTimeline: SubtitleTimeline?
    @Published var subtitleGenerationProgress: Double = 0
    @Published var subtitleErrorMessage: String?

    /// Spoken language to transcribe. Restored from the last session if it's
    /// still supported, else the system's current locale.
    @Published var subtitleLanguage: Locale = .current {
        didSet { preferences.set(subtitleLanguage.identifier, .subtitleLanguage) }
    }

    /// Locales this Mac's Speech framework can recognize, for the language picker.
    private(set) var availableSubtitleLocales: [Locale] = []

    /// BCP-47 identifiers of languages whose on-device speech model is
    /// already installed — shown as "(downloaded)" in the language picker.
    @Published private(set) var installedSpeechLocaleIdentifiers: Set<String> = []

    // MARK: Subtitle translation state

    /// BCP-47 language identifier to translate subtitles into
    /// ("zh-Hant", "en", ...); empty string = translation off.
    /// Translation runs on-device via Apple Intelligence — see
    /// `SubtitleTranslator` and `startSubtitleTranslation()`.
    @Published var translationTargetIdentifier: String = ""

    /// Translated versions of `subtitleCues` (same timings, translated
    /// text). When non-empty, these are displayed and exported instead.
    @Published var translatedCues: [SubtitleCue] = [] {
        didSet { subtitleTimeline = nil }
    }

    @Published var isTranslatingSubtitles = false

    /// The cues currently shown/exported: translated if available.
    var displayedSubtitleCues: [SubtitleCue] {
        translatedCues.isEmpty ? subtitleCues : translatedCues
    }

    private var subtitleGenerator = SubtitleGenerator()
    private var subtitleGenerationTask: Task<Void, Never>?

    /// Extracts audio from containers the Speech framework can't read
    /// directly (it uses AVFoundation internally, so MKV etc. need their
    /// audio track pulled out first — the video stream is never touched).
    private let mediaImporter = MediaImporter()

    let fileIntake = FileIntake()
    @Published var externalError: String?
    private(set) var pendingAddress: MediaSource?
    private(set) var confirmingBrowserLink = false
    @Published var showingOpenURL = false {
        didSet {
            if !showingOpenURL { pendingAddress = nil; confirmingBrowserLink = false }
            menuState.changed()
        }
    }
    @Published var showingQueue = false {
        didSet {
            if showingQueue && !privatePlayback { recent = history.entries }
            menuState.changed()
        }
    }
    @Published private(set) var playlist = Playlist() {
        didSet { menuState.changed() }
    }
    @Published var privatePlayback = false {
        didSet {
            guard oldValue != privatePlayback else { return }
            preferences.set(privatePlayback, .privatePlayback)
            if privatePlayback {
                rememberSession = false
                fileIntake.forget()
                playlist.forget()
            }
            recent = privatePlayback ? [] : history.entries
            menuState.changed()
        }
    }
    @Published private(set) var recent: [PlaybackHistory.Entry] = [] {
        // A five-second position update shouldn't close an open menu.
        didSet { if oldValue.map(\.source) != recent.map(\.source) { menuState.changed() } }
    }
    private var history: PlaybackHistory
    private var rememberSession = false
    private var lastSavedTime = 0.0
    private var preparationTask: Task<Void, Never>?
    private var requestID = UUID()
    private var restorePosition: Double?
    private var restorePaused = false
    @Published private(set) var qualities: [WebsiteMedia.Quality] = []
    @Published private(set) var quality = WebsiteMedia.Quality.auto
    @Published private(set) var thumbnail: URL?
    @Published private(set) var resolvedLive = false
    deinit {
        preparationTask?.cancel()
        retryTask?.cancel()
        watchdog?.cancel()
    }
    @Published private(set) var mediaSource: MediaSource? {
        didSet { menuState.changed() }
    }
    private var currentVideoURL: URL? { mediaSource?.localFile }

    /// Bumped on every generate/cancel/load so a stale completion handler
    /// can't overwrite state for a newer transcription.
    private var subtitleGenerationID = 0
    private var speechModelDownloadTask: Task<Void, Never>?
    private var speechModelDownloadID = 0

    // MARK: Playback engine

    /// libmpv-backed engine. The Metal renderer reads frames from it
    /// directly (via the settings snapshot pushed in MetalVideoView).
    ///
    let mpv: MPVPlayer

    /// Keys + typed accessors for the settings that persist across launches.
    private enum Key: String {
        case imageEnhancementEnabled, enhancementEngine, enhancementStrength
        case superResolutionEnabled, upscaleFactor, scaleMode, frameInterpolationMultiplier, motionMode
        case volume, subtitleLanguage, hdrPreference, qualityPreset, customQuality, privatePlayback
    }

    private struct Preferences {
        let store: UserDefaults
        func set(_ value: Any, _ key: Key) {
            store.set(value, forKey: key.rawValue)
        }
        func has(_ key: Key) -> Bool {
            store.object(forKey: key.rawValue) != nil
        }
        func double(_ key: Key) -> Double { store.double(forKey: key.rawValue) }
        func integer(_ key: Key) -> Int { store.integer(forKey: key.rawValue) }
        func bool(_ key: Key) -> Bool { store.bool(forKey: key.rawValue) }
        func string(_ key: Key) -> String? { store.string(forKey: key.rawValue) }
    }

    private let preferences: Preferences

    /// Restores persisted quality/enhancement settings.
    ///
    /// Called as a method from `init` (not by direct assignment inside it),
    /// so the property observers *do* fire — each restored value writes
    /// itself straight back to defaults, which is harmless, and `volume`
    /// reaches mpv on its own. The explicit `mpv.setVolume` in `init` is
    /// belt-and-braces for the case where nothing was persisted.
    private func restoreSettings() {
        if let raw = preferences.string(.hdrPreference), let preference = HDRPreference(rawValue: raw) {
            hdrPreference = preference
        }
        if preferences.has(.imageEnhancementEnabled) {
            imageEnhancementEnabled = preferences.bool(.imageEnhancementEnabled)
        }
        if let raw = preferences.string(.enhancementEngine), let engine = ImageMode(rawValue: raw), engine != .off {
            enhancementEngine = engine
        }
        if preferences.has(.enhancementStrength) {
            let value = preferences.double(.enhancementStrength)
            enhancementStrength = value.isFinite ? min(1, max(0, value)) : 0.65
        }
        if preferences.has(.superResolutionEnabled) {
            superResolutionEnabled = preferences.bool(.superResolutionEnabled)
        }
        if let raw = preferences.string(.scaleMode), let mode = ScaleMode(rawValue: raw), mode != .off {
            scaleWhenEnabled = mode
        } else if preferences.has(.upscaleFactor) {
            upscaleFactor = preferences.double(.upscaleFactor)
        }
        if let saved = preferences.string(.motionMode), let mode = MotionMode(rawValue: saved) {
            motionMode = mode
        } else if preferences.has(.frameInterpolationMultiplier) {
            let saved = preferences.integer(.frameInterpolationMultiplier)
            if (1...3).contains(saved) { frameInterpolationMultiplier = saved }
        }
        if preferences.has(.volume) {
            volume = min(100, max(0, preferences.double(.volume)))
        }
    }

    init(store: UserDefaults = .standard, mpv: MPVPlayer = MPVPlayer()) {
        self.mpv = mpv
        preferences = Preferences(store: store)
        history = PlaybackHistory(store: store)
        let supported = SubtitleGenerator.supportedLocales
        availableSubtitleLocales = supported
        let current = Locale.current
        // Prefer the language used last time, else the system locale —
        // assigning the matched *supported* Locale instance (not `current`),
        // since Locale equality is stricter than identifier equality and the
        // Picker's tag matching needs an instance from `availableSubtitleLocales`.
        let preferredIdentifier = preferences.string(.subtitleLanguage) ?? current.identifier
        subtitleLanguage = supported.first(where: { $0.identifier == preferredIdentifier })
            ?? supported.first(where: { $0.identifier == current.identifier })
            ?? supported.first
            ?? current

        privatePlayback = preferences.bool(.privatePlayback)
        recent = privatePlayback ? [] : history.entries
        restoreSettings()
        restorePreset()
        // Observers don't fire during init — push the restored volume through.
        mpv.setVolume(volume)
        wirePlayerCallbacks()

        // Let the subtitle generator surface its internal phases (model
        // download, transcription) in the status row.
        subtitleGenerator.onStatus = { [weak self] status in
            guard let self, self.isGeneratingSubtitles else { return }
            self.statusMessage = status
        }

        Task { @MainActor in
            await self.refreshInstalledSpeechLocales()
        }
    }

    /// Attaches the view model's handlers to `mpv`. Called from `init` and
    /// again whenever the engine is rebuilt for an output-mode change.
    private func wirePlayerCallbacks() {
        // mpv event callbacks (all delivered on the main queue).
        mpv.onLoaded = { [weak self] in
            guard let self, let source = self.mediaSource else { return }
            self.playback.loaded()
            if self.rememberSession && !self.privatePlayback {
                self.history.opened(source)
                self.recent = self.history.entries
                if self.restorePosition == nil {
                    self.restorePosition = self.history.resume(source, duration: self.duration)
                }
            }
            if self.canSeek, !self.resolvedLive, let seconds = self.restorePosition, seconds > 0 {
                self.seek(toSeconds: seconds)
            }
            self.restorePosition = nil
            self.restorePaused = false
        }
        mpv.onSeekableChanged = { [weak self] in self?.seekable = $0 }
        mpv.onTimeChanged = { [weak self] seconds in
            guard let self, !self.isScrubbing else { return }
            let followsClock = self.subtitlesEnabled && self.currentSubtitleTrackID == 0
                && !self.displayedSubtitleCues.isEmpty
            self.playbackClock.receive(seconds, immediate: !self.isPlaying || followsClock)
            if abs(seconds - self.lastSavedTime) >= 5 { self.saveProgress() }
        }
        mpv.onDurationChanged = { [weak self] seconds in
            guard let self else { return }
            // Live TS often advertises the running length of received packets.
            // There is no fixed timeline until a DVR window is explicitly known.
            let length = (!self.isLive && seconds.isFinite && seconds > 0) ? seconds : 0
            if self.duration != length { self.duration = length }
        }
        mpv.onMetrics = { [weak self] in self?.metrics = $0 }
        mpv.onSeekingChanged = { [weak self] in self?.playback.setSeeking($0) }
        mpv.onBufferingChanged = { [weak self] in self?.playback.setBuffering($0) }
        mpv.onPlaybackEnded = { [weak self] in
            guard let self, self.isLoaded, self.playbackState != .finished else { return }
            if self.isScrubbing {
                self.endedWhileScrubbing = true
                return
            }
            let position = max(self.currentTime, self.mpv.playbackTime)
            if self.mediaSource?.isStream == true,
               PlaybackStateMachine.interrupted(position: position, duration: self.duration, live: self.isLive) {
                self.handleFailure(.init("The network stream ended unexpectedly.", reason: .transient))
                return
            }
            self.saveProgress(finished: true)
            self.playback.transition(.finished)
            guard !self.userPaused, !self.isGeneratingSubtitles, !self.isTranslatingSubtitles,
                  !self.isExportingVideo, let next = self.playlist.afterEnd, self.playlist.select(next) else { return }
            self.startCurrent()
        }
        mpv.onPauseChanged = { [weak self] paused in
            guard let self, self.isLoaded else { return }
            self.playback.setPaused(paused)
            if paused { self.saveProgress() }
        }
        mpv.onError = { [weak self] failure in self?.handleFailure(failure) }
        mpv.onColorInfoChanged = { [weak self] info in
            guard let self else { return }
            guard self.colorInfo != info else { return }
            self.colorInfo = info
        }
        mpv.onSubtitleTextChanged = { [weak self] text in
            // mpv can invalidate sub-text on every frame, even without a
            // subtitle track. @Published invalidates the entire controls tree.
            guard let self, self.embeddedSubtitleText != text else { return }
            self.embeddedSubtitleText = text
        }
        mpv.onTracksChanged = { [weak self] tracks in
            guard let self else { return }
            self.embeddedSubtitleText = ""
            self.videoCodec = tracks.first { $0.kind == .video && $0.isSelected }?.codec
            self.audioTracks = tracks.filter { $0.kind == .audio }
            self.subtitleTracks = tracks.filter { $0.kind == .sub }
            // Reflect whatever mpv auto-selected so the pickers open on the
            // right row (a subtitle track may be auto-selected as default).
            self.currentAudioTrackID = self.audioTracks.first(where: { $0.isSelected })?.id ?? 0
            self.currentSubtitleTrackID = self.subtitleTracks.first(where: { $0.isSelected })?.id ?? 0
        }
    }

    // MARK: Speech model management

    @MainActor
    func refreshInstalledSpeechLocales() async {
        let installed = await SpeechTranscriber.installedLocales
        installedSpeechLocaleIdentifiers = Set(installed.map { $0.identifier(.bcp47) })
    }

    /// Called when the user picks a transcription language: if its on-device
    /// speech model isn't installed yet, download it right away (instead of
    /// surprising the user with a long stall when they hit Generate).
    func ensureSpeechModelDownloaded() {
        speechModelDownloadTask?.cancel()
        speechModelDownloadID += 1
        let myDownloadID = speechModelDownloadID
        if statusMessage?.hasPrefix("Downloading speech model") == true {
            statusMessage = nil
        }

        let locale = subtitleLanguage
        let bcp47 = locale.identifier(.bcp47)
        guard !installedSpeechLocaleIdentifiers.contains(bcp47),
              !isGeneratingSubtitles else { return }

        speechModelDownloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let supported = await SpeechTranscriber.supportedLocales
                .contains { $0.identifier(.bcp47) == bcp47 }
            guard self.speechModelDownloadID == myDownloadID,
                  !Task.isCancelled,
                  supported else {
                if self.speechModelDownloadID == myDownloadID {
                    self.speechModelDownloadTask = nil
                }
                return // legacy-engine language; nothing to pre-download
            }

            let name = locale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
            do {
                let transcriber = SpeechTranscriber(
                    locale: locale,
                    transcriptionOptions: [],
                    reportingOptions: [],
                    attributeOptions: [.audioTimeRange]
                )
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    guard self.speechModelDownloadID == myDownloadID,
                          !Task.isCancelled else { return }
                    self.statusMessage = "Downloading speech model for \(name)… (one-time)"
                    print("SuperResVideoPlayer: downloading speech model for \(bcp47)…")
                    try await request.downloadAndInstall()
                    print("SuperResVideoPlayer: speech model for \(bcp47) installed")
                }
                guard self.speechModelDownloadID == myDownloadID,
                      !Task.isCancelled else { return }
                await self.refreshInstalledSpeechLocales()
                if self.speechModelDownloadID == myDownloadID {
                    if self.statusMessage?.hasPrefix("Downloading speech model") == true {
                        self.statusMessage = nil
                    }
                    self.speechModelDownloadTask = nil
                }
            } catch is CancellationError {
                if self.speechModelDownloadID == myDownloadID {
                    if self.statusMessage?.hasPrefix("Downloading speech model") == true {
                        self.statusMessage = nil
                    }
                    self.speechModelDownloadTask = nil
                }
            } catch {
                guard self.speechModelDownloadID == myDownloadID else { return }
                if self.statusMessage?.hasPrefix("Downloading speech model") == true {
                    self.statusMessage = nil
                }
                guard !Task.isCancelled else {
                    self.speechModelDownloadTask = nil
                    return
                }
                self.subtitleErrorMessage = "Couldn't download the speech model for \(name): \(error.localizedDescription)"
                self.speechModelDownloadTask = nil
            }
        }
    }

    // MARK: Ordered playback and recent items

    func presentAddress(_ source: MediaSource? = nil, fromBrowser: Bool = false) {
        guard !isExportingVideo, !showingOpenURL else { return }
        fileIntake.cancel()
        pendingAddress = source
        confirmingBrowserLink = fromBrowser
        showingOpenURL = true
    }

    func load(url: URL) {
        do {
            try load(url.isFileURL ? MediaSource(file: url) : MediaSource(network: url.absoluteString))
        } catch {
            playbackErrorMessage = error.localizedDescription
        }
    }

    func openFiles(_ urls: [URL], appending: Bool = false, remember: Bool = true, external: Bool = false) {
        guard !isExportingVideo, !showingOpenURL else { return }
        let files = urls.compactMap { try? MediaSource(file: $0) }
        guard !files.isEmpty else {
            externalError = "No readable file URLs were provided. Choose a movie with Open File."
            return
        }
        let items = files.map { Playlist.Item($0, remember: remember && !privatePlayback, externalFile: external) }
        accept(items, appending: appending)
    }

    func clearHistory() {
        history.clear()
        fileIntake.forget()
        recent = []
        rememberSession = false
        playlist.forget()
    }

    func removeRecent(_ source: MediaSource) {
        history.remove(source)
        fileIntake.forget()
        if source.historyID == mediaSource?.historyID { rememberSession = false }
        playlist.forget(source)
        recent = privatePlayback ? [] : history.entries
    }

    private func saveProgress(finished: Bool = false) {
        lastSavedTime = currentTime
        guard let mediaSource, rememberSession, !privatePlayback, canSeek else { return }
        let position = finished || playbackState == .finished ? 0 : currentTime
        history.save(mediaSource, position: position, duration: duration)
        if showingQueue && recent.first?.position != history.entries.first?.position {
            recent = history.entries
        }
    }

    func load(_ source: MediaSource, headers: HTTPHeaders = HTTPHeaders(), remember: Bool = true,
              extractor: URL? = nil, quality: WebsiteMedia.Quality = .auto,
              network: NetworkConfiguration = NetworkConfiguration(),
              resumeAt: Double? = nil, startPaused: Bool = false) {
        let item = Playlist.Item(source, headers: headers, remember: remember && !privatePlayback,
                                 extractor: extractor, quality: quality, network: network)
        accept([item], appending: false, resumeAt: resumeAt, startPaused: startPaused)
    }

    func enqueue(_ source: MediaSource, headers: HTTPHeaders = HTTPHeaders(), remember: Bool = false,
                 extractor: URL? = nil, network: NetworkConfiguration = NetworkConfiguration()) {
        let item = Playlist.Item(source, headers: headers, remember: remember && !privatePlayback,
                                 extractor: extractor, network: network)
        accept([item], appending: true)
    }

    private func accept(_ items: [Playlist.Item], appending: Bool,
                        resumeAt: Double? = nil, startPaused: Bool = false) {
        guard !isExportingVideo, !items.isEmpty else { return }
        if let page = items.first(where: { $0.source.kind == .websiteURL && $0.extractor == nil }) {
            presentAddress(page.source)
            return
        }
        fileIntake.cancel()
        if appending && !playlist.items.isEmpty {
            playlist.append(items)
            return
        }
        if !appending && showingQueue { showingQueue = false }
        var replacement = Playlist()
        replacement.repeatMode = playlist.repeatMode
        replacement.append(items)
        playlist = replacement
        startCurrent(resumeAt: resumeAt, startPaused: startPaused)
    }

    func setRepeat(_ mode: Playlist.RepeatMode) {
        if playlist.repeatMode != mode { playlist.repeatMode = mode }
    }

    func playItem(_ id: UUID) {
        guard !isExportingVideo, playlist.select(id) else { return }
        fileIntake.cancel()
        startCurrent()
    }

    func previousItem() { if let id = playlist.previous { playItem(id) } }
    func nextItem() { if let id = playlist.next { playItem(id) } }

    func moveItem(_ id: UUID, by step: Int) { playlist.move(id, by: step) }

    func removeItem(_ id: UUID) {
        guard !isExportingVideo else { return }
        let current = playlist.currentID
        playlist.remove(id)
        guard current != playlist.currentID else { return }
        if playlist.currentID == nil { closeMedia() }
        else { startCurrent() }
    }

    private func startCurrent(resumeAt: Double? = nil, startPaused: Bool = false) {
        guard let item = playlist.current else { return }
        let source = item.source
        resetMedia()
        playback.transition(.preparing)
        network = item.network
        restorePosition = resumeAt
        restorePaused = startPaused
        userPaused = startPaused
        videoTitle = source.displayName
        mediaSource = source
        rememberSession = item.remember && !privatePlayback
        if source.originalURL.isFileURL {
            prepareFile(source, external: item.externalFile)
        } else if source.kind == .websiteURL, let extractor = item.extractor {
            quality = item.quality
            resolveWebsite(source, extractor: extractor, headers: item.headers)
        } else {
            playback.transition(.connecting)
            watchConnection()
            mpv.load(source, headers: item.headers, network: network, startPaused: startPaused)
        }
    }

    private func prepareFile(_ source: MediaSource, external: Bool) {
        // A Finder URL might refer to a sleeping NAS. Never stat it from
        // an AppKit handler. Recheck the volume even for a recent item.
        mpv.stop()
        let token = requestID
        preparationTask = Task { @MainActor [weak self] in
            let file: MediaSource? = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let url = source.originalURL
                    guard !external || FileIntake.checkedMovie(url)?.path == url.path,
                          FileManager.default.isReadableFile(atPath: url.path) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let local = (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal
                    let mounted = local.map { !$0 } ?? (source.kind == .networkFile || url.path.hasPrefix("/Volumes/"))
                    continuation.resume(returning: try? MediaSource(file: url, mounted: mounted))
                }
            }
            guard let self, self.requestID == token, !Task.isCancelled else { return }
            self.preparationTask = nil
            guard let file else {
                self.playback.transition(.failed)
                self.playbackErrorMessage = "This file is unavailable. Check the volume and read permissions."
                return
            }
            self.mediaSource = file
            self.mpv.load(file, startPaused: self.restorePaused)
        }
    }

    private func resolveWebsite(_ source: MediaSource, extractor: URL, headers: HTTPHeaders) {
        mpv.stop()
        playback.transition(.resolving)
        let token = requestID
        preparationTask = Task { @MainActor [weak self] in
            defer {
                if self?.requestID == token {
                    self?.preparationTask = nil
                }
            }
            do {
                let media = try await YTDLPService(executable: extractor).resolve(source, headers: headers)
                guard let self, self.requestID == token, !Task.isCancelled else { return }
                self.qualities = media.qualities
                self.thumbnail = media.thumbnail
                self.resolvedLive = media.isLive
                if media.isLive { self.rememberSession = false }
                self.videoTitle = media.title ?? source.displayName
                let selection = try media.select(self.quality)
                let merged = try selection.headers.combined(with: headers, overriding: true)
                self.playback.transition(.connecting)
                self.watchConnection()
                self.mpv.load(selection.video, headers: merged, audio: selection.audio,
                              network: self.network, startPaused: self.restorePaused)
            } catch {
                guard let self, self.requestID == token, !Task.isCancelled else { return }
                self.playback.transition(.failed)
                self.playbackErrorMessage = (error as? LocalizedError)?.errorDescription ?? "Could not resolve the website."
            }
        }
    }

    private func watchConnection() {
        let token = requestID
        let timeout = Double(network.effective(live: isLive).timeoutSeconds)
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            var lastTime: Double?
            var changed = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, self.requestID == token else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let position = self.mpv.playbackTime
                if position != lastTime || self.playbackState == .paused || self.playbackState == .finished || self.isScrubbing {
                    lastTime = position
                    changed = now
                } else if now - changed > timeout + 1 {
                    self.handleFailure(.init("The media server stopped responding.", reason: .transient))
                    return
                }
            }
        }
    }

    private func handleFailure(_ failure: MPVPlayer.Failure) {
        guard let source = mediaSource, playbackState != .reconnecting, playbackState != .failed else { return }
        watchdog?.cancel()
        let settings = network.effective(live: isLive)
        let shouldRetry = failure.reason == .transient || (failure.reason == .expired && source.kind == .websiteURL)
        if isLoaded {
            saveProgress()
            restorePosition = currentTime
            restorePaused = !wantsPlayback && playbackState != .finished
        }
        mpv.stop()
        pipelineStatus = nil
        currentPicture = nil
        currentMotion = nil
        embeddedSubtitleText = ""
        metrics = PlaybackMetrics()
        guard source.isStream, shouldRetry, let delay = settings.retryDelay(after: retryAttempt) else {
            playback.transition(.failed)
            playbackErrorMessage = failure.message
            return
        }
        playback.transition(.reconnecting)
        retryAttempt += 1
        let token = requestID
        retryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.requestID == token, !Task.isCancelled else { return }
            let count = self.retryAttempt
            self.retryPlayback()
            self.retryAttempt = count
        }
    }

    func retryPlayback(quality newQuality: WebsiteMedia.Quality? = nil) {
        guard mediaSource != nil, !isExportingVideo else { return }
        if let newQuality { playlist.setQuality(newQuality) }
        let position = restorePosition ?? currentTime
        let paused = restorePaused || (isLoaded && !wantsPlayback && playbackState != .finished)
        startCurrent(resumeAt: position, startPaused: paused)
    }

    func closeMedia() {
        if isExportingVideo { cancelVideoExport() }
        fileIntake.cancel()
        mpv.stop()
        resetMedia()
        playlist = Playlist()
        recent = privatePlayback ? [] : history.entries
        showingQueue = false
        showingOpenURL = false
        externalError = nil
    }

    private func resetMedia() {
        previewOriginal = false
        compareMode = .enhanced
        dividerPosition = 0.5
        saveProgress()
        requestID = UUID()
        preparationTask?.cancel()
        preparationTask = nil
        retryTask?.cancel()
        retryTask = nil
        watchdog?.cancel()
        watchdog = nil
        retryAttempt = 0
        metrics = PlaybackMetrics()
        playback.transition(.idle)
        qualities = []
        thumbnail = nil
        quality = .auto
        resolvedLive = false
        restorePosition = nil
        restorePaused = false
        rememberSession = false
        lastSavedTime = 0
        mediaSource = nil
        videoTitle = "No video loaded"
        seekable = false
        isScrubbing = false
        endedWhileScrubbing = false
        userPaused = false
        embeddedSubtitleText = ""
        pipelineStatus = nil
        currentPicture = nil
        currentMotion = nil
        currentTime = 0
        duration = 0
        playbackErrorMessage = nil
        statusMessage = nil // clear any status a superseded operation left behind

        // Track lists belong to the previous file; repopulated when mpv
        // reports the new file's streams (onTracksChanged).
        videoCodec = nil
        audioTracks = []
        subtitleTracks = []
        currentAudioTrackID = 0
        currentSubtitleTrackID = 0
        sourceExportRestriction = nil
        colorInfo = nil
        // A new video invalidates any subtitles (and in-flight
        // transcription) generated for the previous one.
        subtitleGenerationTask?.cancel()
        subtitleGenerator.cancel()
        mediaImporter.cancel()
        subtitleGenerationID += 1
        subtitleCues = []
        subtitleGenerationProgress = 0
        subtitleErrorMessage = nil
        isGeneratingSubtitles = false
        translationTask?.cancel()
        translationID += 1
        translatedCues = []
        translationTargetIdentifier = ""
        isTranslatingSubtitles = false
    }

    // MARK: Transport controls

    func togglePlayPause() {
        guard canPlayPause else { return }
        userPaused = wantsPlayback
        if wantsPlayback {
            mpv.setPaused(true)
            playback.setPaused(true)
        } else {
            // Resuming from the very end: rewind first, otherwise unpausing
            // at EOF (keep-open) just sits on the last frame.
            if playbackState == .finished && !canSeek {
                retryPlayback()
                return
            }
            if canSeek, playbackState == .finished || currentTime >= duration - 0.05 {
                seek(toSeconds: 0)
            }
            mpv.setPaused(false)
            playback.setPaused(false)
        }
    }

    func editTimeline(_ editing: Bool, for item: UUID?) {
        guard item == playlist.currentID else { return }
        if editing {
            isScrubbing = canSeek
            return
        }
        guard isScrubbing else { return }
        isScrubbing = false
        seek(toSeconds: currentTime)
        if endedWhileScrubbing && !userPaused && currentTime < duration {
            mpv.setPaused(false)
            playback.setPaused(false)
        }
        endedWhileScrubbing = false
    }

    func seek(toSeconds seconds: Double) {
        guard canSeek, seconds.isFinite else { return }
        let target = min(max(seconds, 0), duration)
        playback.setSeeking(true)
        if !embeddedSubtitleText.isEmpty { embeddedSubtitleText = "" }
        mpv.seek(to: target)
        currentTime = target
    }

    /// Relative seek used by the ←/→ keyboard shortcuts.
    func step(by seconds: Double) {
        guard duration > 0 else { return }
        seek(toSeconds: min(max(0, currentTime + seconds), duration))
    }

    func adjustVolume(by delta: Double) {
        volume = min(100, max(0, volume + delta))
        if volume > 0, isMuted { isMuted = false }   // nudging volume unmutes
    }

    func toggleMute() {
        isMuted.toggle()
    }

    // MARK: Track selection

    /// Switch the active audio track (by mpv id from `audioTracks`).
    func selectAudioTrack(_ id: Int64) {
        mpv.setAudioTrack(id)
        currentAudioTrackID = id
    }

    /// Zero-based position of the selected audio track among the file's
    /// audio streams (container order — mpv lists them in that order, and
    /// ffmpeg's `0:a:N` / AVFoundation's track array use the same order).
    /// Used so subtitle generation and export operate on the *listened-to*
    /// track, not blindly the first one.
    var selectedAudioStreamIndex: Int {
        audioTracks.firstIndex(where: { $0.id == currentAudioTrackID }) ?? 0
    }

    /// Switch the active embedded subtitle track, or pass 0 to turn them off.
    func selectSubtitleTrack(_ id: Int64) {
        mpv.setSubtitleTrack(id == 0 ? nil : id)
        currentSubtitleTrackID = id
    }


    // MARK: AI Subtitle Generator

    /// Transcribes the current video's audio in the background and
    /// populates `subtitleCues`. For containers the Speech framework can't
    /// read (MKV, WebM, ...), the audio track is extracted to a temporary
    /// 16 kHz WAV first via ffmpeg — fast, and the video itself is untouched.
    func generateSubtitles() {
        guard canProcessLocalFile, let url = currentVideoURL, !isGeneratingSubtitles else { return }

        isGeneratingSubtitles = true
        subtitleErrorMessage = nil
        subtitleGenerationProgress = 0
        subtitleGenerationID += 1
        let myGeneration = subtitleGenerationID
        translationTask?.cancel()
        translationID += 1
        isTranslatingSubtitles = false
        translatedCues = []

        let locale = subtitleLanguage
        let totalDuration = duration
        // Transcribe the track the user is actually listening to (Audio
        // picker), not blindly the file's first audio stream.
        let audioStreamIndex = selectedAudioStreamIndex

        subtitleGenerationTask = Task { @MainActor in
            guard self.subtitleGenerationID == myGeneration, !Task.isCancelled else { return }
            // Extraction (when needed) is roughly the first 15% of the
            // progress bar; transcription fills the rest.
            func extractAudio() async throws -> URL {
                let audioURL = try await mediaImporter.extractAudio(from: url, audioStreamIndex: audioStreamIndex) { [weak model = self] progress in
                    guard let self = model, self.subtitleGenerationID == myGeneration else { return }
                    self.subtitleGenerationProgress = progress * 0.15
                }
                print("SuperResVideoPlayer: extracted audio to \(audioURL.path)")
                return audioURL
            }

            func transcribe(_ audioURL: URL, progressBase: Double) async throws -> [SubtitleCue] {
                try Task.checkCancellation()
                // Isolate every attempt, including the extracted-audio retry,
                // from late callbacks belonging to an earlier recognizer.
                let generator = SubtitleGenerator()
                self.subtitleGenerator = generator
                generator.onStatus = { [weak model = self] status in
                    guard let self = model, self.subtitleGenerationID == myGeneration else { return }
                    self.statusMessage = status
                }
                return try await generator.generate(
                    for: audioURL,
                    locale: locale,
                    totalDuration: totalDuration
                ) { [weak model = self] progress in
                    guard let self = model, self.subtitleGenerationID == myGeneration else { return }
                    self.subtitleGenerationProgress = progressBase + progress * (1 - progressBase)
                }
            }

            do {
                let cues: [SubtitleCue]
                // The speech engines read via AVAudioFile, which can't open
                // video containers (mp4/mov included) — only pure audio
                // files. So extract audio first for anything that isn't
                // already an audio file.
                if !MediaImporter.isPureAudioFile(url) {
                    self.statusMessage = "Extracting audio track…"
                    let audioURL = try await extractAudio()
                    guard self.subtitleGenerationID == myGeneration else { return }
                    self.statusMessage = "Transcribing audio…"
                    cues = try await transcribe(audioURL, progressBase: 0.15)
                } else {
                    do {
                        self.statusMessage = "Transcribing audio…"
                        cues = try await transcribe(url, progressBase: 0)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let underlying where MediaImporter.isFFmpegAvailable {
                        // The file looked Speech-readable but wasn't (e.g. a
                        // mislabeled container) — extract audio and retry once.
                        print("SuperResVideoPlayer: transcription failed on original file (\(underlying.localizedDescription)); retrying with extracted audio")
                        guard self.subtitleGenerationID == myGeneration else { return }
                        self.statusMessage = "Extracting audio track…"
                        let audioURL = try await extractAudio()
                        guard self.subtitleGenerationID == myGeneration else { return }
                        self.statusMessage = "Transcribing audio…"
                        cues = try await transcribe(audioURL, progressBase: 0.15)
                    }
                }
                guard self.subtitleGenerationID == myGeneration else { return }
                self.translatedCues = [] // stale for the new cues; ContentView retranslates if a target is set
                self.subtitleCues = cues
                self.subtitlesEnabled = true
                self.isGeneratingSubtitles = false
                self.statusMessage = nil
                // Generation may have installed a model as a side effect.
                await self.refreshInstalledSpeechLocales()
            } catch {
                guard self.subtitleGenerationID == myGeneration else { return }
                self.statusMessage = nil
                if let importError = error as? MediaImportError, case .cancelled = importError {
                    self.isGeneratingSubtitles = false
                    return
                }
                self.subtitleErrorMessage = error.localizedDescription
                self.isGeneratingSubtitles = false
            }
        }
    }

    /// Stops an in-flight transcription (or the audio extraction preceding it).
    func cancelSubtitleGeneration() {
        subtitleGenerationTask?.cancel()
        subtitleGenerator.cancel()
        mediaImporter.cancel()
        subtitleGenerationID += 1
        isGeneratingSubtitles = false
        subtitleGenerationProgress = 0
        statusMessage = nil
    }

    // MARK: Enhanced video export

    /// Prompts for a destination, then re-renders the whole video offline
    /// with the current Super Resolution / frame interpolation settings.
    /// `durationLimit` (seconds) caps the render — used by the test export
    /// to preview the current engine settings quickly.
    func exportEnhancedVideo(durationLimit: Double? = nil) {
        guard canProcessLocalFile, let source = currentVideoURL, !isExportingVideo else { return }
        if let reason = videoExportRestriction {
            playbackErrorMessage = reason
            return
        }

        let selectedRequest = requestID
        let panel = NSSavePanel()
        let baseName = (videoTitle as NSString).deletingPathExtension
        let stem = baseName.isEmpty ? "Enhanced" : baseName
        if let durationLimit {
            panel.title = "Export Test Clip (\(Int(durationLimit))s)"
            panel.nameFieldStringValue = "\(stem) (test).mp4"
        } else {
            panel.title = "Export Enhanced Video"
            panel.nameFieldStringValue = "\(stem) (enhanced).mp4"
        }
        panel.allowedContentTypes = [.mpeg4Movie]

        panel.begin { [weak self] response in
            guard let self, response == .OK, let destination = panel.url,
                  !self.isExportingVideo, self.requestID == selectedRequest,
                  self.currentVideoURL == source else { return }
            self.startVideoExport(to: destination, durationLimit: durationLimit)
        }
    }

    func startVideoExport(to destination: URL, durationLimit: Double? = nil) {
        guard canProcessLocalFile, let source = currentVideoURL, !isExportingVideo else { return }
        guard source.resolvingSymlinksInPath().standardizedFileURL !=
                destination.resolvingSymlinksInPath().standardizedFileURL else {
            playbackErrorMessage = "Choose a destination other than the source video."
            return
        }
        // Recheck after the save panel closes: video metadata can finish
        // loading while the panel is open.
        if let reason = videoExportRestriction {
            playbackErrorMessage = reason
            return
        }
        let token = requestID
        isExportingVideo = true
        exportProgress = 0
        playbackErrorMessage = nil

        var configuration = VideoExporter.Configuration(
            superResolutionEnabled: superResolutionEnabled,
            upscaleFactor: upscaleFactor,
            frameInterpolationMultiplier: frameInterpolationMultiplier,
            imageEnhancementEnabled: imageEnhancementEnabled,
            enhancementEngine: enhancementEngine,
            enhancementStrength: enhancementStrength,
            durationLimitSeconds: durationLimit,
            // Export the audio track the user selected in the Audio picker.
            audioTrackIndex: selectedAudioStreamIndex,
            automaticScale: resolutionMode == .auto,
            motionMode: motionMode
        )
        let exporter = VideoExporter()
        videoExporter = exporter
        let importer = MediaImporter()
        let preparation = importer.exportRequest()
        exportImporter = importer

        // Free up decode/GPU bandwidth while exporting.
        if isPlaying { togglePlayPause() }

        Task { @MainActor [self] in
            defer {
                self.isExportingVideo = false
                if self.requestID == token { self.statusMessage = nil }
                self.videoExporter = nil
                self.exportImporter = nil
            }
            func checkRequest() throws {
                guard self.requestID == token, self.videoExporter != nil else { throw VideoExportError.cancelled }
                if let reason = self.sourceExportRestriction { throw VideoExportError.unsupportedSource(reason) }
            }
            func runExport(from readableSource: URL, using activeExporter: VideoExporter) async throws {
                try checkRequest()
                self.statusMessage = "Exporting video… 0.00% (interpolation makes this slower than real time)"
                let exportStart = Date()
                try await activeExporter.export(source: readableSource, to: destination,
                                                configuration: configuration) { [weak self] progress in
                    guard let self, self.requestID == token, self.videoExporter === activeExporter else { return }
                    self.exportProgress = progress
                    var text = String(format: "Exporting video… %.2f%%", progress * 100)
                    if progress > 0.001 {
                        let elapsed = Date().timeIntervalSince(exportStart)
                        let remaining = elapsed / progress - elapsed
                        text += String(format: " — about %.0f min left", max(remaining / 60, 1))
                    }
                    self.statusMessage = text
                }
            }

            do {
                try checkRequest()
                var readableSource = source
                // AVAssetReader can't open MKV/WebM/... — repackage first
                // (stream copy where possible, so this is usually fast).
                if MediaImporter.needsAudioExtraction(source) {
                    self.statusMessage = "Checking source colors before repackaging…"
                    readableSource = try await importer.remuxVideoToMP4(
                        from: source, audioStreamIndex: configuration.audioTrackIndex,
                        request: preparation) { [weak self] progress in
                        guard let self, self.requestID == token, self.videoExporter === exporter else { return }
                        self.statusMessage = "Repackaging video for export… \(Int(progress * 100))%"
                    }
                    // The remuxed file carries only the selected track, so
                    // downstream stages must read its (sole) first track.
                    configuration.audioTrackIndex = 0
                }

                do {
                    try await runExport(from: readableSource, using: exporter)
                } catch let error as VideoExportError {
                    // AVAssetReader can't decode some streams (e.g. 10-bit
                    // HEVC) even from an .mp4. Our pipeline is 8-bit anyway,
                    // so transcode to a baseline H.264 8-bit intermediate
                    // and retry once.
                    guard case .unreadableSource = error, MediaImporter.isFFmpegAvailable else { throw error }
                    try checkRequest()
                    print("SuperResVideoPlayer: export reader failed (\(error.localizedDescription)); transcoding to a compatible format and retrying")
                    self.statusMessage = "Checking source colors before conversion…"
                    let compatible = try await importer.transcodeForExport(
                        from: readableSource, audioStreamIndex: configuration.audioTrackIndex,
                        request: preparation) { [weak self] progress in
                        guard let self, self.requestID == token, self.videoExporter === exporter else { return }
                        self.statusMessage = "Preparing source for export… \(Int(progress * 100))%"
                    }
                    // Single audio track from here on (see remux above).
                    configuration.audioTrackIndex = 0
                    try checkRequest()
                    let retryExporter = VideoExporter()
                    self.videoExporter = retryExporter
                    try await runExport(from: compatible, using: retryExporter)
                }
                guard self.requestID == token else { return }
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            } catch {
                guard self.requestID == token, self.videoExporter != nil else { return }
                if let exportError = error as? VideoExportError, case .unsupportedSource(let reason) = exportError {
                    // The offline reader can reach an HDR section ahead of mpv.
                    self.sourceExportRestriction = reason
                }
                if let exportError = error as? VideoExportError, case .cancelled = exportError { return }
                if let importError = error as? MediaImportError, case .cancelled = importError { return }
                self.playbackErrorMessage = error.localizedDescription
            }
        }
    }

    func cancelVideoExport() {
        videoExporter?.cancel()
        videoExporter = nil
        exportImporter?.cancel()
    }

    /// Returns the AI subtitle line that should be visible at `time`, if any
    /// (the translated line, when translation is active).
    ///
    /// Embedded text tracks take priority over generated cues and are drawn
    /// after enhancement. Bitmap tracks stay in mpv's frame and suppress
    /// this overlay. Selecting Off restores the generated subtitle timeline.
    func subtitleText(at time: Double) -> String? {
        guard subtitlesEnabled else { return nil }
        if currentSubtitleTrackID != 0 {
            guard subtitleTracks.contains(where: { $0.id == currentSubtitleTrackID && $0.isTextSubtitle }),
                  !embeddedSubtitleText.isEmpty else { return nil }
            return embeddedSubtitleText
        }
        if subtitleTimeline == nil {
            subtitleTimeline = SubtitleTimeline(cues: displayedSubtitleCues)
        }
        return subtitleTimeline?.text(at: time)
    }

    // MARK: Subtitle translation

    private var translationTask: Task<Void, Never>?
    private var translationID = 0

    /// (Re)starts translation of the current cues into
    /// `translationTargetIdentifier` using the on-device Apple Intelligence
    /// model. Called whenever the target language or the cues change.
    /// Timings are preserved; only the text changes. Translations appear
    /// incrementally, batch by batch.
    func startSubtitleTranslation() {
        translationTask?.cancel()
        translationID += 1
        let myID = translationID

        translatedCues = []
        isTranslatingSubtitles = false

        let target = translationTargetIdentifier
        guard !target.isEmpty, !subtitleCues.isEmpty else {
            statusMessage = nil
            return
        }

        let cues = subtitleCues
        let sourceLocale = subtitleLanguage
        isTranslatingSubtitles = true
        statusMessage = "Translating subtitles with Apple Intelligence…"
        print("SuperResVideoPlayer: translating \(cues.count) cues to \(target) via Apple Intelligence")

        subtitleErrorMessage = nil
        translationTask = Task { @MainActor in
            var working = cues
            do {
                let untranslated = try await SubtitleTranslator.translate(
                    cues: cues,
                    sourceLocale: sourceLocale,
                    targetIdentifier: target
                ) { updates, completedCount in
                    guard self.translationID == myID else { return }
                    for (index, text) in updates {
                        working[index] = SubtitleCue(
                            startTime: working[index].startTime,
                            endTime: working[index].endTime,
                            text: text
                        )
                    }
                    // Publish progressively so translated lines show up
                    // while the rest are still being processed.
                    self.translatedCues = working
                    self.statusMessage = "Translating subtitles… \(completedCount)/\(cues.count)"
                }
                guard self.translationID == myID else { return }
                self.isTranslatingSubtitles = false
                self.statusMessage = nil
                print("SuperResVideoPlayer: translation finished (\(untranslated) line(s) skipped)")
                if untranslated > 0 {
                    self.subtitleErrorMessage = "\(untranslated) line(s) could not be reliably translated and kept their original text. Try translating again."
                }
            } catch is CancellationError {
                // Superseded by a newer request or switched off.
            } catch {
                guard self.translationID == myID else { return }
                print("SuperResVideoPlayer: translation failed: \(error)")
                self.isTranslatingSubtitles = false
                self.statusMessage = nil
                self.translatedCues = []
                self.subtitleErrorMessage = error.localizedDescription
            }
        }
    }

    /// Prompts for a save location and writes the current cues as a .srt file.
    func exportSRT() {
        guard !subtitleCues.isEmpty else { return }

        // Keep the title and content from the same movie even when the
        // playlist advances while the save panel is open.
        let content = SubtitleExporter.srt(from: displayedSubtitleCues)
        let panel = NSSavePanel()
        panel.title = "Export Subtitles"
        let baseName = (videoTitle as NSString).deletingPathExtension
        panel.nameFieldStringValue = baseName.isEmpty ? "Subtitles.srt" : "\(baseName).srt"
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]

        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                self.subtitleErrorMessage = "Couldn't save the .srt file: \(error.localizedDescription)"
            }
        }
    }
}
