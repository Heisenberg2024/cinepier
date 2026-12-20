import SwiftUI
import CinePierCore

extension MediaSource {
    var sourceLabel: String {
        switch kind {
        case .localFile: return "Local file"
        case .networkFile: return "Mounted volume"
        case .remoteURL: return "Network video"
        case .websiteURL: return "Website"
        case .liveStream: return "Live stream"
        }
    }

    var sourceSymbol: String {
        switch kind {
        case .localFile: return "film"
        case .networkFile: return "externaldrive.connected.to.line.below"
        case .remoteURL: return "link"
        case .websiteURL: return "globe"
        case .liveStream: return "dot.radiowaves.left.and.right"
        }
    }
}

struct RepeatPicker: View {
    @Environment(\.playerStrings) private var l10n
    let model: PlayerViewModel
    @ObservedObject private var menuState: PlayerViewModel.MenuState

    init(model: PlayerViewModel) {
        self.model = model
        self.menuState = model.menuState
    }

    var body: some View {
        Picker(l10n("Repeat"), selection: Binding(get: { model.playlist.repeatMode }, set: model.setRepeat)) {
            ForEach(Playlist.RepeatMode.allCases, id: \.self) { mode in
                Text(l10n(mode.rawValue)).tag(mode)
            }
        }
    }
}

struct PlaylistPanel: View {
    @Environment(\.playerStrings) private var l10n
    @ObservedObject var model: PlayerViewModel
    @State private var history = false
    @Environment(\.accessibilityReduceTransparency) private var opaque

    private var solid: Bool { model.isPlaying || opaque }

    private var surface: AnyShapeStyle {
        solid ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.thickMaterial)
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Picker(l10n("Library"), selection: $history) {
                    Text(l10n("Playlist")).tag(false)
                    Text(l10n("History")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel(l10n("Playlist or history"))
                Button(l10n("Close"), systemImage: "xmark") { model.showingQueue = false }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .help(l10n("Hide playlist and history"))
            }
            if history { recent } else { playlist }
            Divider()
            Toggle(l10n("Private Playback"), isOn: $model.privatePlayback)
                .toggleStyle(.switch)
                .controlSize(.small)
                .help(l10n("Hide recent items and stop saving history and positions for this playlist."))
        }
        .padding(16)
        .frame(maxHeight: .infinity)
        .background(surface, in: .rect(cornerRadius: 22))
        .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(.primary.opacity(0.12)) }
        .shadow(color: solid ? .clear : .black.opacity(0.22), radius: solid ? 0 : 12, y: 4)
    }

    private var playlist: some View {
        Group {
            HStack {
                let count = model.playlist.items.count
                Text(count == 1 ? l10n("1 item") : l10n.format("%lld items", count))
                    .monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                RepeatPicker(model: model).fixedSize()
            }
            .controlSize(.small)
            if model.playlist.items.isEmpty {
                placeholder(l10n("Empty playlist"), symbol: "text.badge.plus", hint: "Drop files here or open a network address.")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(model.playlist.items) { item in
                                playlistRow(item)
                            }
                        }
                    }
                    .onChange(of: model.playlist.currentID, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
            HStack {
                Button(l10n("Add Files…"), systemImage: "plus") { model.presentOpenPanel(appending: true) }
                Button(l10n("URL…"), systemImage: "link") { model.presentAddress() }
                Spacer()
                Button(l10n("Clear"), role: .destructive) { model.closeMedia() }
                    .disabled(model.playlist.items.isEmpty)
                    .help(l10n("Stop playback and clear this playlist."))
            }
            .disabled(model.isExportingVideo)
        }
    }

    private func playlistRow(_ item: Playlist.Item) -> some View {
        let active = item.id == model.playlist.currentID
        let title = active && item.source.kind == .websiteURL ? model.videoTitle : item.label
        return HStack(spacing: 2) {
            Button {
                if active && model.canPlayPause { model.togglePlayPause() }
                else { model.playItem(item.id) }
            } label: {
                row(title, subtitle: l10n(item.source.sourceLabel),
                    symbol: active ? (model.isPlaying ? "speaker.wave.2.fill" : "play.fill") : item.source.sourceSymbol)
            }
            .buttonStyle(.plain)
            .accessibilityValue(active ? l10n("Current item") : "")
            Menu {
                Button(l10n("Move Up"), systemImage: "arrow.up") { model.moveItem(item.id, by: -1) }
                    .disabled(model.playlist.items.first?.id == item.id)
                Button(l10n("Move Down"), systemImage: "arrow.down") { model.moveItem(item.id, by: 1) }
                    .disabled(model.playlist.items.last?.id == item.id)
                Divider()
                Button(l10n("Remove"), systemImage: "minus.circle", role: .destructive) { model.removeItem(item.id) }
            } label: {
                Label(l10n.format("Manage %@", item.label), systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(active ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 10))
        .disabled(model.isExportingVideo)
    }

    private var recent: some View {
        Group {
            if model.privatePlayback {
                placeholder(l10n("Private playback"), symbol: "eye.slash", hint: "History is hidden. This playlist won’t save positions.")
            } else if model.recent.isEmpty {
                placeholder(l10n("No recent videos"), symbol: "clock", hint: "Network addresses are saved only when you choose to remember them.")
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(model.recent) { item in
                            HStack {
                                Button {
                                    model.showingQueue = false
                                    model.load(item.source)
                                } label: {
                                    let subtitle = item.position > 0
                                        ? l10n.format("Resume at %@", timeString(item.position))
                                        : l10n(item.source.sourceLabel)
                                    row(item.label, subtitle: subtitle, symbol: item.source.sourceSymbol)
                                }
                                .buttonStyle(.plain)
                                .disabled(model.isExportingVideo)
                                Button(l10n("Remove from History"), systemImage: "minus.circle") {
                                    model.removeRecent(item.source)
                                }
                                .labelStyle(.iconOnly).buttonStyle(.plain)
                                .help(l10n("Forget this item and its saved position."))
                            }
                            .padding(.horizontal, 9).padding(.vertical, 6)
                        }
                    }
                }
            }
            Button(l10n("Clear All History"), role: .destructive) { model.clearHistory() }
                .disabled(model.recent.isEmpty)
        }
    }

    private func row(_ title: String, subtitle: String, symbol: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func placeholder(_ title: String, symbol: String, hint: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.title2)
            Text(title).font(.headline)
            Text(l10n(hint)).multilineTextAlignment(.center).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}
