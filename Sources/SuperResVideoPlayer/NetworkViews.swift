import SwiftUI
import SuperResCore

struct CacheOptions: View {
    @Binding var config: NetworkConfiguration
    let live: Bool

    private var settings: NetworkConfiguration.Effective { config.effective(live: live) }

    var body: some View {
        Picker("Cache", selection: Binding(get: { config.mode }, set: { mode in
            config = NetworkConfiguration()
            config.mode = mode
        })) {
            ForEach(NetworkConfiguration.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)

        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
            GridRow {
                step("Packet budget", settings.memoryMiB, "MiB", \.memoryMiB, 8...512, by: 8)
                step("Timeout", settings.timeoutSeconds, "s", \.timeoutSeconds, 3...60)
            }
            GridRow {
                step("Read ahead", settings.forwardSeconds, "s", \.forwardSeconds, 1...120)
                step("Retries", settings.retryCount, "", \.retryCount, 0...3)
            }
            GridRow {
                step("Back buffer ≈", settings.backwardSeconds, "s", \.backwardSeconds, 0...60)
                Toggle("Disk cache", isOn: Binding(get: { settings.disk }, set: { config.useDisk = $0 }))
                    .disabled(live)
            }
        }
        Text(settings.disk
             ? "The temporary disk cache can grow for the entire session. Close the video to release it."
             : "Auto favors short buffers for live streams. Back buffer time is estimated from the packet budget. Disk caching is off for live streams.")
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
                Text("\(current) \(unit)").monospacedDigit()
            }
        }
    }
}

struct NetworkStatus: View {
    @ObservedObject var model: PlayerViewModel
    @Binding var showingDetails: Bool

    private var status: String {
        switch model.playbackState {
        case .resolving: return "Resolving website…"
        case .reconnecting: return "Reconnecting (\(model.retryAttempt)/\(model.activeCache.retryCount))…"
        case .preparing, .connecting, .buffering, .seeking:
            return model.playbackState.rawValue.capitalized + "…"
        default: return model.playbackState.rawValue.capitalized
        }
    }

    var body: some View {
        let pending = [.resolving, .connecting, .reconnecting, .preparing, .buffering].contains(model.playbackState)
        if pending { ProgressView().controlSize(.small) }
        Button(status, systemImage: "network") { showingDetails.toggle() }
            .help("Network playback statistics")
            .popover(isPresented: $showingDetails) { details.playerPopover() }
        if pending {
            Button("Cancel") { model.closeMedia() }
        }
    }

    private var details: some View {
        let metrics = model.metrics
        let cache = model.activeCache
        return VStack(alignment: .leading, spacing: 10) {
            Label(status, systemImage: "network").font(.headline)
            Divider()
            LabeledContent("Download", value: metrics.bytesPerSecond.map { bytes($0) + "/s" } ?? "N/A")
            LabeledContent("Buffered ahead", value: metrics.bufferSeconds.map { String(format: "%.1f s", $0) } ?? "N/A")
            LabeledContent("Cached packets", value: metrics.totalBytes.map(bytes) ?? "N/A")
            LabeledContent("Video bitrate", value: metrics.videoBitrate.map { String(format: "%.2f Mb/s", $0 / 1e6) } ?? "N/A")
            LabeledContent("A/V offset (mpv)", value: metrics.avSync.map { String(format: "%+.1f ms", $0 * 1000) } ?? "N/A")
            LabeledContent("Seek", value: model.canSeek ? "Available" : "Unavailable")
            Divider()
            Text("Packet budget \(cache.memoryMiB) MiB · \(cache.forwardSeconds) s ahead · \(cache.timeoutSeconds) s timeout")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: 300).padding(16).monospacedDigit()
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }
}
