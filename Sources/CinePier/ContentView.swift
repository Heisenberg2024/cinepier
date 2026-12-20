import AppKit
import SwiftUI
import CinePierCore

/// Only transitions between visible and hidden redraw the player. Movement
/// updates a deadline without creating a new task for each mouse event.
@MainActor
final class ControlsVisibility: ObservableObject {
    @Published private(set) var visible = true
    private let delay: Duration
    private var pinned = true
    private var deadline = ContinuousClock.now
    private var timer: Task<Void, Never>?

    init(delay: Duration = .milliseconds(2700)) { self.delay = delay }

    func reveal() {
        if !visible { visible = true }
        guard !pinned else { return }
        deadline = .now + delay
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while let next = self?.deadline {
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self, !self.pinned else { return }
                if self.deadline > .now { continue }
                self.visible = false
                self.timer = nil
                return
            }
        }
    }

    func pin(_ value: Bool) {
        pinned = value
        if value { stop() }
        reveal()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }
}

struct ContentView: View {
    @Environment(\.playerStrings) private var l10n
    @ObservedObject var playerViewModel: PlayerViewModel
    @StateObject private var controls = ControlsVisibility()
    @State private var overBar = false
    @State private var panel: PlaybackPanel?
    @State private var isDropTargeted = false

    private var model: PlayerViewModel { playerViewModel }
    private var pinControls: Bool {
        !model.isPlaying || overBar || panel != nil || model.showingQueue ||
        model.showingOpenURL || model.isScrubbing || model.isExportingVideo ||
        model.isGeneratingSubtitles || model.playbackErrorMessage != nil
    }

    var body: some View {
        // The Metal view keeps its identity, size and layer color space across
        // window, fullscreen, overlay, playlist and preference transitions.
        MetalVideoView(playerViewModel: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .overlay { ComparisonOverlay(model: model) }
            .contextMenu { SettingsMenuContent(viewModel: model) }
            .overlay { overlays }
            .frame(minWidth: 720, minHeight: 430)
            .onContinuousHover { phase in
                if case .active = phase { controls.reveal() }
            }
            .onChange(of: pinControls, initial: true) { _, pinned in controls.pin(pinned) }
            .onChange(of: model.mediaSource?.id) { _, _ in
                controls.reveal()
                if model.mediaSource == nil { overBar = false; panel = nil }
            }
            .onChange(of: model.showingQueue) { _, visible in
                if visible { panel = nil; overBar = false }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
                controls.reveal()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
                controls.reveal()
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                model.receiveDrop(providers, appending: model.showingQueue)
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(.tint, lineWidth: 4)
                        .background(Color.accentColor.opacity(0.12))
                        .allowsHitTesting(false)
                }
            }
            .focusedSceneValue(\.playerShortcuts, !model.showingOpenURL)
            .navigationTitle(model.mediaSource == nil ? CinePierBrand.name : model.videoTitle)
            .sheet(isPresented: $playerViewModel.showingOpenURL) { OpenURLView(model: model) }
            .alert(l10n("Unable to Open"), isPresented: Binding(
                get: { model.externalError != nil }, set: { if !$0 { model.externalError = nil } }
            )) {
                Button(l10n("OK")) { model.externalError = nil }
            } message: { Text(l10n(model.externalError ?? "")) }
            .onDisappear {
                controls.stop()
                model.closeMedia()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                model.closeMedia()
            }
            .onChange(of: model.translationTargetIdentifier) { _, _ in model.startSubtitleTranslation() }
            .onChange(of: model.subtitleLanguage) { _, _ in model.ensureSpeechModelDownloaded() }
            .onChange(of: model.subtitleCues) { _, _ in model.startSubtitleTranslation() }
    }

    private var overlays: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 1080
            let inset: CGFloat = model.showingQueue && wide ? 344 : 0
            let showControls = controls.visible && (wide || !model.showingQueue)
            ZStack(alignment: .bottom) {
                if model.mediaSource == nil {
                    WelcomeView(model: model)
                        .padding(.trailing, inset)
                } else {
                    if !model.embeddedSubtitleText.isEmpty || (model.subtitlesEnabled && !model.displayedSubtitleCues.isEmpty) {
                        SubtitleOverlayView(viewModel: model, bottomPadding: showControls ? 156 : 26)
                            .padding(.trailing, inset)
                    }
                    if model.showsHUD && (!model.showingQueue || wide) {
                        PerformanceHUD(model: model, compact: geometry.size.height < 570)
                            .id(model.mediaSource?.id)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .padding(.leading, 16)
                            .padding(.top, model.comparison.mode == .enhanced ? 16 : 48)
                    }
                    if showControls {
                        PlaybackControls(model: model, panel: $panel)
                            .frame(maxWidth: 920)
                            .onHover { overBar = $0 }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 16)
                            .padding(.trailing, inset)
                            .transition(.opacity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .animation(.easeOut(duration: 0.16), value: controls.visible)
            .overlay(alignment: .trailing) {
                if model.showingQueue {
                    if !wide {
                        Color.black.opacity(0.35).onTapGesture { model.showingQueue = false }
                    }
                    PlaylistPanel(model: model)
                        .frame(width: 330)
                        .padding(14)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.18), value: model.showingQueue)
        }
    }
}

private struct WelcomeView: View {
    @Environment(\.playerStrings) private var l10n
    @Environment(\.colorScheme) private var scheme
    private var backdrop: [Color] {
        if scheme == .dark {
            return [Color(red: 0.04, green: 0.18, blue: 0.27), Color(red: 0.03, green: 0.065, blue: 0.13),
                    Color(red: 0.02, green: 0.03, blue: 0.06)]
        }
        return [Color(red: 0.84, green: 0.94, blue: 1), Color(red: 0.94, green: 0.97, blue: 1),
                Color(red: 0.985, green: 0.99, blue: 1)]
    }

    @ObservedObject var model: PlayerViewModel

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            Image(nsImage: CinePierBrand.mark ?? NSApp.applicationIconImage)
                .resizable().scaledToFit().frame(width: 96, height: 96)
                .shadow(color: .cyan.opacity(0.15), radius: 20, y: 6)
                .accessibilityHidden(true)
            Text(CinePierBrand.name)
                .font(.system(size: 34, weight: .semibold, design: .rounded))
                .tracking(-0.8)
                .padding(.top, 14)
            Text(CinePierBrand.text("tagline", in: l10n))
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(scheme == .dark ? Color(red: 0.66, green: 0.85, blue: 0.91)
                                                  : Color(red: 0.12, green: 0.33, blue: 0.46))
                .padding(.top, 4)
            HStack(spacing: 12) {
                Button(CinePierBrand.text("openFile", in: l10n), systemImage: "folder") { model.presentOpenPanel() }
                    .buttonStyle(.glassProminent)
                    .help(CinePierBrand.text("openFileHelp", in: l10n))
                Button(CinePierBrand.text("openURL", in: l10n), systemImage: "link") { model.presentAddress() }
                    .buttonStyle(.glass)
                    .help(CinePierBrand.text("openURLHelp", in: l10n))
            }
            .controlSize(.large)
            .padding(.top, 26)
            Text(CinePierBrand.text("drop", in: l10n))
                .font(.callout).foregroundStyle(.secondary).padding(.top, 14)
            if !model.recent.isEmpty {
                Menu {
                    ForEach(model.recent) { entry in
                        Button(entry.label) { model.load(entry.source) }
                    }
                } label: { Label(CinePierBrand.text("recent", in: l10n), systemImage: "clock.arrow.circlepath") }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .padding(.top, 18)
            }
            Spacer(minLength: 14)
            HStack {
                Button(CinePierBrand.text(model.privatePlayback ? "privateOn" : "private", in: l10n),
                       systemImage: model.privatePlayback ? "eye.slash.fill" : "eye") {
                    model.privatePlayback.toggle()
                }
                .foregroundStyle(model.privatePlayback ? Color.playerAccent : .secondary)
                .help(CinePierBrand.text("privateHelp", in: l10n))
                Spacer()
                Button(CinePierBrand.text("playlist", in: l10n), systemImage: "list.bullet") { model.showingQueue.toggle() }
                    .help(CinePierBrand.text("playlistHelp", in: l10n))
            }
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RadialGradient(colors: backdrop,
                           center: UnitPoint(x: 0.5, y: 0.31), startRadius: 0, endRadius: 540)
        }
    }
}

/// Human-readable label for an audio/subtitle track: title and/or language,
/// falling back to the track number, with a default marker. Shared by the
/// controls-bar pickers, the video context menu, and the Video menu.
func videoTrackLabel(for track: MPVPlayer.Track, in l10n: PlayerStrings) -> String {
    var parts: [String] = []
    if let title = track.title, !title.isEmpty { parts.append(title) }
    if let lang = track.lang, !lang.isEmpty, lang.lowercased() != "und" {
        let language = l10n.locale.localizedString(forIdentifier: lang) ?? lang
        if parts.isEmpty { parts.append(language) }
        else if parts.first != language { parts.append("(\(language))") }
    }
    if parts.isEmpty { parts.append(l10n.format("Track %lld", track.id)) }
    var label = parts.joined(separator: " ")
    if track.isDefault { label += " — " + l10n("default") }
    return label
}

/// The player's settings, as menu items. Used in two places so settings stay
/// reachable everywhere: the right-click context menu on the video (works in
/// full screen after the controls auto-hide) and the "Video" menu in the
/// menu bar. Pickers render as submenus with checkmarks; Toggles as
/// checkmarked items.
///
/// IMPORTANT: this view must not observe `PlayerViewModel` directly.
/// Unrelated state such as pipeline statistics changes during playback, and
/// every publish would rebuild the open NSMenu — making it flash and
/// difficult to interact with. Instead it observes `viewModel.menuState`,
/// which fires only when a value these menus actually display changes; the
/// view model is held as a plain reference and all bindings are built by hand.
struct SettingsMenuContent: View {
    @Environment(\.playerStrings) private var l10n
    let viewModel: PlayerViewModel
    @ObservedObject private var menuState: PlayerViewModel.MenuState

    init(viewModel: PlayerViewModel) {
        self.viewModel = viewModel
        self.menuState = viewModel.menuState
    }

    var body: some View {
        // --- Container streams -------------------------------------------
        if viewModel.audioTracks.count > 1 {
            Picker(l10n("Audio Track"), selection: Binding(
                get: { viewModel.currentAudioTrackID },
                set: { viewModel.selectAudioTrack($0) }
            )) {
                ForEach(viewModel.audioTracks) { track in
                    Text(videoTrackLabel(for: track, in: l10n)).tag(track.id)
                }
            }
        }
        if !viewModel.subtitleTracks.isEmpty {
            Picker(l10n("Subtitle Track"), selection: Binding(
                get: { viewModel.currentSubtitleTrackID },
                set: { viewModel.selectSubtitleTrack($0) }
            )) {
                Text(l10n("Off")).tag(Int64(0))
                ForEach(viewModel.subtitleTracks) { track in
                    Text(videoTrackLabel(for: track, in: l10n)).tag(track.id)
                }
            }
        }
        if viewModel.audioTracks.count > 1 || !viewModel.subtitleTracks.isEmpty {
            Divider()
        }

        // --- Enhancement pipeline ----------------------------------------
        Menu(l10n("Picture Preset")) { PresetActions(model: viewModel) }
        PictureOptions.image(viewModel).menu
        PictureOptions.scale(viewModel).menu

        Menu(l10n("AI Frame Interpolation")) { PictureOptions.motion(viewModel).actions }
        PictureOptions.compare(viewModel).menu
        Button(l10n("Turn Off All AI Effects")) { viewModel.disableAllEffects() }
            .disabled(!viewModel.hasEffects && viewModel.compareMode == .enhanced)

        Divider()

        // --- AI subtitles -------------------------------------------------
        Toggle(l10n("AI Subtitles"), isOn: Binding(
            get: { viewModel.subtitlesEnabled },
            set: { viewModel.subtitlesEnabled = $0 }
        ))
        .disabled(viewModel.subtitleCues.isEmpty)
        if viewModel.isGeneratingSubtitles {
            Button(l10n("Cancel Subtitle Generation")) {
                viewModel.cancelSubtitleGeneration()
            }
        } else {
            Button(l10n("Generate Subtitles")) {
                viewModel.generateSubtitles()
            }
            .disabled(!viewModel.canProcessLocalFile)
        }
    }
}

#Preview {
    ContentView(playerViewModel: PlayerViewModel())
}
