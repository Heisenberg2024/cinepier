import SwiftUI
import CinePierCore

enum PlaybackPanel { case picture, tracks, more, network }

extension View {
    func playerPopover() -> some View {
        presentationBackground(Color(nsColor: .windowBackgroundColor))
    }
}

/// All popovers are anchored to controls in this bar. Keep the bar alive
/// while a popover owns focus, even if the pointer has left the window.
struct PlaybackControls: View {
    @Environment(\.playerStrings) private var l10n
    @ObservedObject var model: PlayerViewModel
    @Binding var panel: PlaybackPanel?
    @Environment(\.accessibilityReduceTransparency) private var opaque

    // A live glass backdrop over a 4K60 movie adds compositor work on
    // each presentation, even when the controls themselves did not change.
    private let background = Color.playerSurface
    private var solid: Bool { model.isPlaying || opaque }
    private var canChangeItem: Bool { !model.isExportingVideo && !model.showingOpenURL }
    private var bypass: Bool { model.colorInfo?.bypassSDREffects == true }

    private func showing(_ choice: PlaybackPanel) -> Binding<Bool> {
        Binding(get: { panel == choice }, set: { value in
            if value { panel = choice }
            else if panel == choice { panel = nil }
        })
    }

    var body: some View {
        VStack(spacing: 4) {
            if let error = model.playbackErrorMessage {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Color.playerError)
                        .lineLimit(3).help(error)
                    Spacer()
                    if model.playbackState == .failed {
                        Button(l10n("Retry")) { model.retryPlayback() }.disabled(model.isExportingVideo)
                    }
                    Button(l10n("Close")) {
                        if model.playbackState == .failed { model.closeMedia() }
                        else { model.playbackIssue = nil }
                    }
                }
                .font(.callout)
            }
            if let status = model.statusMessage {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(status.label(in: l10n)).font(.callout).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if model.isExportingVideo {
                        Button(l10n("Cancel Export")) { model.cancelVideoExport() }
                    } else if model.isGeneratingSubtitles {
                        Button(l10n("Cancel")) { model.cancelSubtitleGeneration() }
                    }
                }
            }
            header
            PlaybackTransportView(viewModel: model)
            HStack(spacing: 10) {
                volumeAndSpeed.frame(maxWidth: .infinity, alignment: .leading)
                transport
                actions.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 19)
        .padding(.vertical, 12)
        .background(solid ? background : background.opacity(0.45), in: .rect(cornerRadius: 26))
        .glassEffect(solid ? .identity : .regular.tint(background.opacity(0.52)), in: .rect(cornerRadius: 26))
        .shadow(color: solid ? .clear : .black.opacity(0.25), radius: solid ? 0 : 14, y: 5)
    }

    private var header: some View {
        HStack(spacing: 8) {
            if model.privatePlayback {
                Image(systemName: "eye.slash.fill").foregroundStyle(Color.playerAccent)
                    .help(l10n("Private playback is on")).accessibilityLabel(l10n("Private playback"))
            }
            Text(model.videoTitle).font(.system(size: 13, weight: .medium))
                .lineLimit(1).truncationMode(.middle).help(model.videoTitle)
            if let notice = model.hdrNotice {
                Text(notice).font(.caption).foregroundStyle(Color.playerWarning)
                    .lineLimit(1).truncationMode(.middle).help(notice)
            }
            Spacer(minLength: 0)
            if model.mediaSource?.isStream == true {
                NetworkStatus(model: model, showingDetails: showing(.network))
            } else if model.playbackState == .preparing {
                ProgressView().controlSize(.small)
                Button(l10n("Cancel")) { model.closeMedia() }
            }
            if !model.qualities.isEmpty {
                Picker(l10n("Video quality"), selection: Binding(get: { model.quality }, set: { model.retryPlayback(quality: $0) })) {
                    ForEach(model.qualities, id: \.self) { quality in
                        Text(l10n(quality.label)).tag(quality)
                    }
                }
                .labelsHidden().fixedSize()
                .disabled(!model.isLoaded && model.playbackState != .failed)
                .help(l10n("Website quality"))
            }
            PlayerButton(l10n("Performance HUD"), symbol: "waveform.path.ecg", active: model.showsHUD) {
                model.showsHUD.toggle()
            }
            .help(l10n("Performance HUD (⌘I)"))
            PlayerButton(l10n("Playlist & History"), symbol: "list.bullet", active: model.showingQueue) {
                model.showingQueue.toggle()
            }
            .help(l10n("Playlist and history (⌘⇧P)"))
            PlayerButton(l10n("More"), symbol: "ellipsis", active: panel == .more) { panel = .more }
                .help(l10n("Open, export and timing details"))
                .popover(isPresented: showing(.more), arrowEdge: .top) {
                    MoreControls(model: model, panel: $panel).playerPopover()
                }
        }
    }

    private var volumeAndSpeed: some View {
        HStack(spacing: 8) {
            let silent = model.isMuted || model.volume == 0
            PlayerButton(l10n(model.isMuted ? "Unmute" : "Mute"), symbol: silent ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                model.toggleMute()
            }
            .help(l10n("Mute (M)"))
            Slider(value: $model.volume, in: 0...100)
                .frame(minWidth: 54, idealWidth: 85, maxWidth: 100)
                .tint(.primary)
                .disabled(model.isMuted)
                .accessibilityLabel(l10n("Volume"))
            Menu(String(format: "%g×", model.playbackRate)) {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { rate in
                    Button(String(format: "%g×", rate)) { model.setPlaybackRate(rate) }
                }
            }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel(l10n("Playback speed"))
        }
    }

    private var transport: some View {
        HStack(spacing: 10) {
            PlayerButton(l10n("Previous"), symbol: "backward.end.fill") { model.previousItem() }
                .disabled(!canChangeItem || model.playlist.previous == nil)
            PlayerButton(l10n("Back 10 Seconds"), symbol: "gobackward.10") { model.step(by: -10) }
                .disabled(!model.canSeek)
            PlayerButton(l10n(model.wantsPlayback ? "Pause" : "Play"), symbol: model.wantsPlayback ? "pause.fill" : "play.fill",
                         prominent: true) { model.togglePlayPause() }
                .disabled(!model.canPlayPause)
                .help(l10n("Play or pause (Space)"))
            PlayerButton(l10n("Forward 10 Seconds"), symbol: "goforward.10") { model.step(by: 10) }
                .disabled(!model.canSeek)
            PlayerButton(l10n("Next"), symbol: "forward.end.fill") { model.nextItem() }
                .disabled(!canChangeItem || model.playlist.next == nil)
        }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            PlayerButton(l10n("Audio & Subtitles"), symbol: "captions.bubble", active: panel == .tracks) { panel = .tracks }
                .popover(isPresented: showing(.tracks), arrowEdge: .top) { TrackControls(model: model).playerPopover() }
            PlayerButton(l10n("AI Effects"), symbol: "sparkles", active: model.hasEffects && !bypass) { model.toggleEffects() }
                .disabled(bypass)
                .help(l10n(bypass ? "AI effects are off for this color signal." :
                      model.hasEffects ? "Turn off all AI effects" : "Restore AI effects"))
            PlayerButton(l10n("Picture Settings"), symbol: "slider.horizontal.3", active: panel == .picture) { panel = .picture }
                .help(l10n.format("Picture settings · %@", l10n(model.preset.title)))
                .popover(isPresented: showing(.picture), arrowEdge: .top) { PictureControls(model: model).playerPopover() }
            PlayerButton(l10n("Full Screen"), symbol: "arrow.up.left.and.arrow.down.right") { WindowControl.toggleFullScreen() }
                .help(l10n("Full screen (F)"))
        }
    }
}

private struct PlayerButton: View {
    let title: String
    let symbol: String
    let active: Bool
    let prominent: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, symbol: String, active: Bool = false, prominent: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.active = active
        self.prominent = prominent
        self.action = action
    }

    private var foreground: Color {
        if prominent { return scheme == .dark ? .black : .white }
        return active ? .playerAccent : .primary
    }

    private var fill: Color {
        if prominent { return scheme == .dark ? .white : .black }
        return .primary.opacity(hovering && enabled ? 0.18 : active ? 0.10 : 0)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: prominent ? 18 : 15, weight: .medium))
                .foregroundStyle(foreground)
                .frame(width: prominent ? 40 : 29, height: prominent ? 40 : 29)
                .background(fill, in: Circle())
                .opacity(enabled ? 1 : 0.38)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .help(title)
    }
}

private struct MoreControls: View {
    @Environment(\.playerStrings) private var l10n
    @ObservedObject var model: PlayerViewModel
    @Binding var panel: PlaybackPanel?

    @State private var timing = false

    var body: some View {
        if timing {
            VStack(spacing: 0) {
                HStack {
                    Button(l10n("Back"), systemImage: "chevron.left") { timing = false }
                    Spacer()
                    Button(l10n("Done")) { panel = nil }
                }.controlSize(.small).padding(14)
                Divider()
                ScrollView { MotionDetails(model: model) }
            }.frame(width: 422, height: 562)
        } else {
            options
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button(l10n("Open File…"), systemImage: "folder") { panel = nil; model.presentOpenPanel() }
                Button(l10n("Open URL…"), systemImage: "link") { panel = nil; model.presentAddress() }
            }
            .disabled(model.isExportingVideo)
            if let cover = model.thumbnail { Link(l10n("View Cover…"), destination: cover) }
            SettingsLink {
                Label(l10n("Settings…"), systemImage: "gearshape")
            }
            Toggle(l10n("Private Playback"), isOn: $model.privatePlayback)
            Divider()
            Toggle(l10n("Performance HUD"), isOn: $model.showsHUD)
            Button(l10n("Frame timing"), systemImage: "timer") { timing = true }
            Divider()
            if model.isExportingVideo {
                ProgressView(value: model.exportProgress)
                Button(l10n("Cancel Export")) { model.cancelVideoExport() }
            } else {
                HStack {
                    Button(l10n("Test 10s")) { panel = nil; model.exportEnhancedVideo(durationLimit: 10) }
                    Button(l10n("Export Video…")) { panel = nil; model.exportEnhancedVideo() }
                }
                .disabled(model.videoExportRestriction != nil)
                if let reason = model.videoExportRestriction {
                    Text(l10n(reason)).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .frame(width: 265, alignment: .leading)
        .padding(18)
    }
}
