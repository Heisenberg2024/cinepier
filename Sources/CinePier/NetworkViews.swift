import SwiftUI
import CinePierCore

struct CacheOptions: View {
    @Environment(\.playerStrings) private var l10n
    @Binding var config: NetworkConfiguration
    let live: Bool

    private var settings: NetworkConfiguration.Effective { config.effective(live: live) }

    var body: some View {
        Picker(l10n("Cache"), selection: Binding(get: { config.mode }, set: { mode in
            config = NetworkConfiguration()
            config.mode = mode
        })) {
            ForEach(NetworkConfiguration.Mode.allCases, id: \.self) { Text(l10n($0.rawValue)).tag($0) }
        }
        .pickerStyle(.segmented)

        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
            GridRow {
                step(l10n("Packet budget"), settings.memoryMiB, "MiB", \.memoryMiB, 8...512, by: 8)
                step(l10n("Timeout"), settings.timeoutSeconds, l10n("s"), \.timeoutSeconds, 3...60)
            }
            GridRow {
                step(l10n("Read ahead"), settings.forwardSeconds, l10n("s"), \.forwardSeconds, 1...120)
                step(l10n("Retries"), settings.retryCount, "", \.retryCount, 0...3)
            }
            GridRow {
                step(l10n("Back buffer ≈"), settings.backwardSeconds, l10n("s"), \.backwardSeconds, 0...60)
                Toggle(l10n("Disk cache"), isOn: Binding(get: { settings.disk }, set: { config.useDisk = $0 }))
                    .disabled(live)
            }
        }
        Text(l10n(settings.disk
             ? "The temporary disk cache can grow for the entire session. Close the video to release it."
             : "Auto favors short buffers for live streams. Back buffer time is estimated from the packet budget. Disk caching is off for live streams."))
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func step(_ title: String, _ current: Int, _ unit: String,
                      _ key: WritableKeyPath<NetworkConfiguration, Int?>,
                      _ limits: ClosedRange<Int>, by amount: Int = 1) -> some View {
        Stepper(value: Binding(get: { current }, set: { config[keyPath: key] = $0 }),
                in: limits, step: amount) {
            HStack {
                Text(title)
                Spacer()
                Text(unit.isEmpty ? String(current) : "\(current) \(unit)").monospacedDigit()
            }
        }
    }
}

struct NetworkStatus: View {
    @Environment(\.playerStrings) private var l10n
    @ObservedObject var model: PlayerViewModel
    @Binding var showingDetails: Bool

    private var status: String {
        switch model.playbackState {
        case .resolving: return l10n("Resolving website…")
        case .reconnecting: return l10n.format("Reconnecting (%lld/%lld)…", model.retryAttempt, model.activeCache.retryCount)
        case .preparing, .connecting, .buffering, .seeking:
            return l10n(model.playbackState.rawValue.capitalized) + "…"
        default: return l10n(model.playbackState.rawValue.capitalized)
        }
    }

    var body: some View {
        let pending = [.resolving, .connecting, .reconnecting, .preparing, .buffering].contains(model.playbackState)
        if pending { ProgressView().controlSize(.small) }
        Button(status, systemImage: "network") { showingDetails.toggle() }
            .help(l10n("Network playback statistics"))
            .popover(isPresented: $showingDetails) { details.playerPopover() }
        if pending {
            Button(l10n("Cancel")) { model.closeMedia() }
        }
    }

    private var details: some View {
        let absent = l10n("N/A")
        let metrics = model.metrics
        let cache = model.activeCache
        return VStack(alignment: .leading, spacing: 10) {
            Label(status, systemImage: "network").font(.headline)
            Divider()
            LabeledContent(l10n("Download"), value: metrics.bytesPerSecond.map { bytes($0) + "/" + l10n("s") } ?? absent)
            LabeledContent(l10n("Buffered ahead"), value: metrics.bufferSeconds.map { String(format: "%.1f", $0) + " " + l10n("s") } ?? absent)
            LabeledContent(l10n("Cached packets"), value: metrics.totalBytes.map(bytes) ?? absent)
            LabeledContent(l10n("Video bitrate"), value: metrics.videoBitrate.map { String(format: "%.2f Mb/s", $0 / 1e6) } ?? absent)
            LabeledContent(l10n("A/V offset (mpv)"), value: metrics.avSync.map { String(format: "%+.1f ms", $0 * 1000) } ?? absent)
            LabeledContent(l10n("Seek"), value: l10n(model.canSeek ? "Available" : "Unavailable"))
            Divider()
            Text(l10n.format("Packet budget %lld MiB · %lld s ahead · %lld s timeout",
                             cache.memoryMiB, cache.forwardSeconds, cache.timeoutSeconds))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: 300).padding(16).monospacedDigit()
    }

    private func bytes(_ value: Int64) -> String {
        value.formatted(.byteCount(style: .binary, spellsOutZero: false).locale(l10n.locale))
    }
}
