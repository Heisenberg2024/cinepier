import Darwin
import QuartzCore
import SwiftUI
import CinePierCore

/// Completed work, distinct presentations and repeated presentations have
/// different denominators. A missing drawable callback is not a 0 fps sample.
struct HUDWindow {
    let data: MotionReadout

    init?(_ sample: MotionReadout?, playing: Bool, now: Double) {
        guard playing, let sample, sample.playing, sample.interval > 0, sample.interval.isFinite,
              (0...2.5).contains(now - sample.sampledAt) else { return nil }
        data = sample
    }

    private var measured: Bool { data.frames.presented > 0 }
    private var distinct: Int { data.frames.presentedReal + data.frames.presentedSynth }
    var distinctFPS: Double? { measured ? data.perSecond(distinct) : nil }
    var displayedInputFPS: Double? { measured ? data.perSecond(data.frames.presentedReal) : nil }
    var displayedAIFPS: Double? { measured ? data.perSecond(data.frames.presentedSynth) : nil }
    var repeats: Int? { measured ? data.frames.presented - distinct : nil }
    var generatedFPS: Double? { data.perSecond(data.frames.generated) }
    var flowSeconds: Double? {
        data.flow.computed > 0 ? data.flow.computeSeconds / Double(data.flow.computed) : nil
    }
}

struct HUDSnapshot: Equatable {
    struct Row: Identifiable, Equatable {
        var id: String { label }
        let label: String
        let value: String
        let section: Bool
    }

    let status: String
    let rows: [Row]

    init(_ model: PlayerViewModel, strings l10n: PlayerStrings = .english) {
        let absent = l10n("N/A")
        let fpsUnit = " " + l10n("fps")
        func number(_ value: Double?, by scale: Double = 1, unit: String = "") -> String {
            guard let value, value.isFinite else { return absent }
            return String(format: "%.2f", value * scale) + unit
        }
        func count(_ value: Int?) -> String { value.map(String.init) ?? absent }
        func size(_ value: PixelSize) -> String { "\(value.width)×\(value.height)" }
        func ms(_ value: Double?) -> String { number(value, by: 1000) }
        func mib(_ value: Int64?) -> String { number(value.map(Double.init), by: 1 / 1_048_576, unit: " MiB") }

        let motion = model.currentMotion
        let sample = HUDWindow(motion, playing: model.isPlaying, now: CACurrentMediaTime())
        let window = sample?.data
        let f = window?.frames
        let fps = motion.flatMap { $0.nominalFPS > 0 ? $0.nominalFPS : nil }
        let plan = window?.sampledPlan ?? motion?.plan
        let target = plan.flatMap { $0.targetFPS > 0 ? $0.targetFPS : nil }
        let picture = model.currentPicture
        let color = model.colorInfo
        let metrics = model.metrics
        let video = model.videoCodec?.uppercased() ?? absent
        let audio = model.audioCodec?.uppercased() ?? absent
        let bitrate = number(metrics.videoBitrate, by: 1e-6, unit: " Mb/s")
        let drops = metrics.decoderDrops == nil && metrics.outputDrops == nil ? nil : window?.mpvDrops
        var values: [Row] = []
        func row(_ label: String, _ value: String, section: Bool = false) {
            values.append(Row(label: l10n(label), value: value, section: section))
        }

        status = l10n(model.playbackState.rawValue.capitalized) + (window.map { "  ·  \(number($0.interval)) \(l10n("s"))" } ?? "")
        row("Video / Audio", "\(video) · \(audio) · \(bitrate)")
        row("Source", "\(picture.map { size($0.input) } ?? absent) · \(number(fps, unit: fpsUnit))")
        row("Color", "\(color?.primaries ?? absent) · \(color?.gamma ?? absent) · \(color.map(l10n.colorSummary) ?? absent)")
        row("Output", model.actualOutput.map(l10n.displaySummary) ?? absent)
        row("Enhancement", picture.map {
            $0.plan.engine == .off ? l10n("Off") :
                String(format: "%@ · %.0f%%", l10n($0.plan.engine.rawValue.capitalized), $0.plan.strength * 100)
        } ?? absent, section: true)
        row("Super resolution", picture.map {
            let factor = $0.input.width > 0 ? Double($0.output.width) / Double($0.input.width) : nil
            return "\(size($0.input)) → \(size($0.output)) · \(number(factor, unit: "×"))"
        } ?? absent)
        row("Interpolation", l10n(window?.engine ?? (model.isPlaying ? absent : "inactive")))
        row("Target / Shown", "\(number(target)) / \(number(sample?.distinctFPS))\(fpsUnit)")
        row("Shown real / AI", "\(number(sample?.displayedInputFPS)) / \(number(sample?.displayedAIFPS))\(fpsUnit)")
        row("Input / Generated", "\(count(window?.inputs)) / \(count(f?.generated)) · \(number(sample?.generatedFPS, unit: " " + l10n("AI fps")))")
        row("Gap / Drop / Repeat", "\(count(window?.missed)) / \(count(drops)) / \(count(sample?.repeats))")
        row("Flow / FI / SR (ms)", "\(ms(sample?.flowSeconds)) / \(ms(f?.interpolationGPU.mean)) / \(ms(f?.scalingGPU.mean))", section: true)
        row("GPU / Present (ms)", "\(ms(f?.gpu.mean)) / \(ms(f?.submitToPresent.mean))")
        row("A/V offset", number(metrics.avSync, by: 1000, unit: " ms"))
        if model.mediaSource?.isStream == true {
            let speed = number(metrics.bytesPerSecond.map(Double.init), by: 1e-6, unit: " MB/s")
            row("Download / Cache", "\(speed) · \(number(metrics.bufferSeconds, unit: " " + l10n("s"))) · \(mib(metrics.totalBytes))")
        }
        let process = ProcessInfo.processInfo
        row("App / System RAM", "\(Self.footprint ?? absent) / \(process.physicalMemory >> 30) GiB")
        row("Thermal", l10n(Self.thermal(process.thermalState)))
        rows = values
    }

    private static var footprint: String? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? "\(info.phys_footprint >> 20) MiB" : nil
    }

    private static func thermal(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "N/A"
        }
    }
}

/// The task exists only while the overlay is visible. Reuse the renderer's
/// one-second windows without scheduling draws, counters or mpv requests.
struct PerformanceHUD: View {
    @Environment(\.playerStrings) private var l10n
    let model: PlayerViewModel
    let compact: Bool
    // Pass the phase by value so the overlay refreshes synchronously with
    // playback changes, without observing all published player properties.
    private let phase: PlaybackStateMachine.Phase
    private struct SnapshotKey: Equatable {
        let phase: PlaybackStateMachine.Phase
        let strings: PlayerStrings
    }
    @State private var snapshot: HUDSnapshot?

    init(model: PlayerViewModel, compact: Bool) {
        self.model = model
        self.compact = compact
        phase = model.playbackState
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(l10n("Performance"), systemImage: "waveform.path.ecg")
                    .fontWeight(.semibold).foregroundStyle(Color.playerAccent)
                Spacer()
                Text(snapshot?.status ?? l10n("Collecting…"))
            }
            .font(.system(size: 12))
            .padding(.bottom, 3)
            if let snapshot {
                if compact {
                    HStack(alignment: .top, spacing: 20) {
                        column(snapshot.rows.prefix(8))
                        column(snapshot.rows.dropFirst(8))
                    }
                } else {
                    column(snapshot.rows[...])
                }
            }
        }
        .font(.system(size: compact ? 10.5 : 11.5, design: .monospaced))
        .foregroundStyle(.primary)
        .padding(14)
        .frame(width: compact ? 684 : 386)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.95), in: .rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.16)) }
        .allowsHitTesting(false)
        .task(id: SnapshotKey(phase: phase, strings: l10n)) { @MainActor in
            while !Task.isCancelled {
                let latest = HUDSnapshot(model, strings: l10n)
                if latest != snapshot { snapshot = latest }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func column(_ rows: ArraySlice<HUDSnapshot.Row>) -> some View {
        VStack(spacing: 4) {
            ForEach(rows) { row in
                if row.section && !compact {
                    Rectangle().fill(.primary.opacity(0.18)).frame(height: 1).padding(.vertical, 2)
                }
                HStack(spacing: 8) {
                    Text(row.label).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text(row.value)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.84)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
