import SwiftUI
import CinePierCore

enum PlaybackPanel { case picture, tracks, more, network }

extension View {
    // Popovers inherit the dark transport appearance. Keep their labels
    // readable even over a bright HDR frame on a light system desktop.
    func playerPopover() -> some View {
        self.preferredColorScheme(.dark)
            .presentationBackground(Color(white: 0.12).opacity(0.96))
    }
}

/// All popovers are anchored to controls in this bar. Keep the bar alive
/// while a popover owns focus, even if the pointer has left the window.
struct PlaybackControls: View {
    @ObservedObject var model: PlayerViewModel
    @Binding var panel: PlaybackPanel?
    @Environment(\.accessibilityReduceTransparency) private var opaque

    // A live glass backdrop over a 4K60 movie adds compositor work on
    // each presentation, even when the controls themselves did not change.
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
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        .lineLimit(3).help(error)
                    Spacer()
                    if model.playbackState == .failed {
                        Button("Retry") { model.retryPlayback() }.disabled(model.isExportingVideo)
                    }
                    Button("Close") {
                        if model.playbackState == .failed { model.closeMedia() }
                        else { model.playbackErrorMessage = nil }
                    }
                }
                .font(.callout)
            }
            if let status = model.statusMessage {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(status).font(.callout).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if model.isExportingVideo {
                        Button("Cancel Export") { model.cancelVideoExport() }
                    } else if model.isGeneratingSubtitles {
                        Button("Cancel") { model.cancelSubtitleGeneration() }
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
        .background(solid ? Color(white: 0.095) : .black.opacity(0.34), in: .rect(cornerRadius: 26))
        .glassEffect(solid ? .identity : .regular.tint(.black.opacity(0.52)), in: .rect(cornerRadius: 26))
        .shadow(color: solid ? .clear : .black.opacity(0.25), radius: solid ? 0 : 14, y: 5)
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        HStack(spacing: 8) {
            if model.privatePlayback {
                Image(systemName: "eye.slash.fill").foregroundStyle(.mint)
                    .help("Private playback is on").accessibilityLabel("Private playback")
            }
            Text(model.videoTitle).font(.system(size: 13, weight: .medium))
                .lineLimit(1).truncationMode(.middle).help(model.videoTitle)
            if let notice = model.hdrNotice {
                Text(notice).font(.caption).foregroundStyle(.orange)
                    .lineLimit(1).truncationMode(.middle).help(notice)
            }
            Spacer(minLength: 0)
            if model.mediaSource?.isStream == true {
                NetworkStatus(model: model, showingDetails: showing(.network))
            } else if model.playbackState == .preparing {
                ProgressView().controlSize(.small)
                Button("Cancel") { model.closeMedia() }
            }
            if !model.qualities.isEmpty {
                Picker("Quality", selection: Binding(get: { model.quality }, set: { model.retryPlayback(quality: $0) })) {
                    ForEach(model.qualities, id: \.self) { quality in
                        Text(quality.label).tag(quality)
                    }
                }
                .labelsHidden().fixedSize()
                .disabled(!model.isLoaded && model.playbackState != .failed)
                .help("Website quality")
            }
            PlayerButton("Performance HUD", symbol: "waveform.path.ecg", active: model.showsHUD) {
                model.showsHUD.toggle()
            }
            .help("Performance HUD (⌘I)")
            PlayerButton("Playlist & History", symbol: "list.bullet", active: model.showingQueue) {
                model.showingQueue.toggle()
            }
            .help("Playlist and history (⌘⇧P)")
            PlayerButton("More", symbol: "ellipsis", active: panel == .more) { panel = .more }
                .help("Open, export and timing details")
                .popover(isPresented: showing(.more), arrowEdge: .top) {
                    MoreControls(model: model, panel: $panel).playerPopover()
                }
        }
    }

    private var volumeAndSpeed: some View {
        HStack(spacing: 8) {
            let silent = model.isMuted || model.volume == 0
            PlayerButton(model.isMuted ? "Unmute" : "Mute", symbol: silent ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                model.toggleMute()
            }
            .help("Mute (M)")
            Slider(value: $model.volume, in: 0...100)
                .frame(minWidth: 54, idealWidth: 85, maxWidth: 100)
                .tint(.white)
                .disabled(model.isMuted)
                .accessibilityLabel("Volume")
            Menu(String(format: "%g×", model.playbackRate)) {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { rate in
                    Button(String(format: "%g×", rate)) { model.setPlaybackRate(rate) }
                }
            }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("Playback speed")
        }
    }

    private var transport: some View {
        HStack(spacing: 10) {
            PlayerButton("Previous", symbol: "backward.end.fill") { model.previousItem() }
                .disabled(!canChangeItem || model.playlist.previous == nil)
            PlayerButton("Back 10 Seconds", symbol: "gobackward.10") { model.step(by: -10) }
                .disabled(!model.canSeek)
            PlayerButton(model.wantsPlayback ? "Pause" : "Play", symbol: model.wantsPlayback ? "pause.fill" : "play.fill",
                         prominent: true) { model.togglePlayPause() }
                .disabled(!model.canPlayPause)
                .help("Play or pause (Space)")
            PlayerButton("Forward 10 Seconds", symbol: "goforward.10") { model.step(by: 10) }
                .disabled(!model.canSeek)
            PlayerButton("Next", symbol: "forward.end.fill") { model.nextItem() }
                .disabled(!canChangeItem || model.playlist.next == nil)
        }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            PlayerButton("Audio & Subtitles", symbol: "captions.bubble", active: panel == .tracks) { panel = .tracks }
                .popover(isPresented: showing(.tracks), arrowEdge: .top) { TrackControls(model: model).playerPopover() }
            PlayerButton("AI Effects", symbol: "sparkles", active: model.hasEffects && !bypass) { model.toggleEffects() }
                .disabled(bypass)
                .help(bypass ? "AI effects are off for this color signal." :
                      model.hasEffects ? "Turn off all AI effects" : "Restore AI effects")
            PlayerButton("Picture Settings", symbol: "slider.horizontal.3", active: panel == .picture) { panel = .picture }
                .help("Picture settings · \(model.preset.title)")
                .popover(isPresented: showing(.picture), arrowEdge: .top) { PictureControls(model: model).playerPopover() }
            PlayerButton("Full Screen", symbol: "arrow.up.left.and.arrow.down.right") { WindowControl.toggleFullScreen() }
                .help("Full screen (F)")
        }
    }
}

private struct PlayerButton: View {
    let title: String
    let symbol: String
    let active: Bool
    let prominent: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, symbol: String, active: Bool = false, prominent: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.active = active
        self.prominent = prominent
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: prominent ? 18 : 15, weight: .medium))
                .foregroundStyle(prominent ? Color.black : active ? .mint : .white)
                .frame(width: prominent ? 40 : 29, height: prominent ? 40 : 29)
                .background(prominent ? .white : .white.opacity(hovering && enabled ? 0.18 : active ? 0.10 : 0), in: Circle())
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
    @ObservedObject var model: PlayerViewModel
    @Binding var panel: PlaybackPanel?

    @State private var timing = false

    var body: some View {
        if timing {
            VStack(spacing: 0) {
                HStack {
                    Button("Back", systemImage: "chevron.left") { timing = false }
                    Spacer()
                    Button("Done") { panel = nil }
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
                Button("Open File…", systemImage: "folder") { panel = nil; model.presentOpenPanel() }
                Button("Open URL…", systemImage: "link") { panel = nil; model.presentAddress() }
            }
            .disabled(model.isExportingVideo)
            if let cover = model.thumbnail { Link("View Cover…", destination: cover) }
            Toggle("Private Playback", isOn: $model.privatePlayback)
            Divider()
            Toggle("Performance HUD", isOn: $model.showsHUD)
            Button("Frame timing", systemImage: "timer") { timing = true }
            Divider()
            if model.isExportingVideo {
                ProgressView(value: model.exportProgress)
                Button("Cancel Export") { model.cancelVideoExport() }
            } else {
                HStack {
                    Button("Test 10s") { panel = nil; model.exportEnhancedVideo(durationLimit: 10) }
                    Button("Export Video…") { panel = nil; model.exportEnhancedVideo() }
                }
                .disabled(model.videoExportRestriction != nil)
                if let reason = model.videoExportRestriction {
                    Text(reason).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .frame(width: 265, alignment: .leading)
        .padding(18)
    }
}
