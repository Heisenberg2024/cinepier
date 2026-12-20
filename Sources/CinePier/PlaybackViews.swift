import SwiftUI

/// The only controls subtree that observes the rapidly changing playback
/// clock. The larger settings/export/subtitle controls tree stays untouched
/// while the video position advances.
struct PlaybackTransportView: View {
    @Environment(\.playerStrings) private var l10n
    @ObservedObject var viewModel: PlayerViewModel
    @ObservedObject private var clock: PlaybackClock

    init(viewModel: PlayerViewModel) {
        self.viewModel = viewModel
        self.clock = viewModel.playbackClock
    }

    var body: some View {
        let item = viewModel.playlist.currentID
        HStack {
            Text(timeString(clock.currentTime))
                .frame(minWidth: 43, alignment: .leading)
            Slider(
                value: Binding(
                    get: { min(viewModel.duration, max(0, clock.currentTime)) },
                    set: { seconds in
                        guard viewModel.playlist.currentID == item else { return }
                        if viewModel.isScrubbing { clock.currentTime = seconds }
                        else { viewModel.seek(toSeconds: seconds) }
                    }
                ),
                in: 0...max(viewModel.duration, 0.01),
                onEditingChanged: { editing in
                    viewModel.editTimeline(editing, for: item)
                }
            )
            .disabled(!viewModel.canSeek)
            .help(l10n(viewModel.canSeek ? "Seek" : "This stream has no seekable timeline."))
            .accessibilityLabel(l10n("Playback position"))
            Text(viewModel.isLive ? l10n("LIVE") : viewModel.duration > 0 ? timeString(viewModel.duration) : "—")
                .frame(minWidth: 43, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(.primary.opacity(0.76))
        .controlSize(.small)
        .tint(.primary)
    }
}

/// Small clock-driven overlay kept separate from ContentView so a subtitle
/// lookup does not invalidate the video view or controls hierarchy.
struct SubtitleOverlayView: View {
    @ObservedObject var viewModel: PlayerViewModel
    @ObservedObject private var clock: PlaybackClock
    let bottomPadding: CGFloat

    init(viewModel: PlayerViewModel, bottomPadding: CGFloat) {
        self.viewModel = viewModel
        self.clock = viewModel.playbackClock
        self.bottomPadding = bottomPadding
    }

    var body: some View {
        if let text = viewModel.subtitleText(at: clock.currentTime) {
            Text(text)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                .padding(.bottom, bottomPadding)
                .padding(.horizontal, 40)
                .shadow(radius: 2)
                .allowsHitTesting(false)
        }
    }
}

func timeString(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "0:00" }
    let total = Int(seconds)
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0
        ? String(format: "%d:%02d:%02d", h, m, s)
        : String(format: "%d:%02d", m, s)
}
