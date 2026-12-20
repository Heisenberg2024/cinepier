import SwiftUI
import CinePierCore

extension MotionMode {
    func title(in l10n: PlayerStrings) -> String {
        switch self {
        case .off: return l10n("Off")
        case .auto: return l10n("Auto")
        case .x2: return "2×"
        case .x3: return "3×"
        default: return l10n.format("Target %lld FPS", fps ?? 0)
        }
    }
}

extension PictureOptions where Value == MotionMode {
    static func motion(_ model: PlayerViewModel, sourceFPS: Double? = nil, displayHz: Int? = nil) -> Self {
        let l10n = model.interface.strings
        let source = sourceFPS ?? model.currentMotion?.nominalFPS ?? 0
        let hz = displayHz ?? model.currentMotion?.screenHz ?? 0
        let hdr = model.colorInfo?.bypassSDREffects == true
        let options = MotionMode.allCases.map { mode -> Choice in
            let plan = MotionPlan(mode: mode, nominalFPS: source, playbackRate: model.playbackRate, displayHz: hz)
            let reason: String?
            if mode == .off {
                reason = nil
            } else if hdr {
                reason = l10n("Interpolation requires a recognized SDR transfer function.")
            } else if source <= 0 || hz <= 0 {
                reason = mode == .auto ? nil : l10n("Waiting for a video frame rate and display.")
            } else if plan.sourceFPS <= 2 {
                reason = l10n("The playback speed leaves too much time between frames for estimation.")
            } else if !plan.supported {
                let cap = min(plan.sourceFPS * 3, Double(plan.displayHz))
                reason = cap <= plan.sourceFPS ? l10n("The source already reaches the display or renderer limit.") :
                    l10n.format("Targets must exceed %.2f fps and fit within %.2f fps (3×, display and renderer limits).",
                           plan.sourceFPS, cap)
            } else {
                reason = nil
            }
            return Choice(mode.title(in: l10n), mode, enabled: reason == nil, help: reason)
        }
        return Self(title: l10n("AI Frame Interpolation"), selection: model.motionMode, enabled: true, choices: options) {
            selection in
            guard options.contains(where: { $0.value == selection && $0.enabled }) else { return }
            model.motionMode = selection
        }
    }

    /// Explicit menu buttons prevent AppKit from selecting a disabled tag.
    @ViewBuilder var actions: some View {
        ForEach(choices, id: \.value) { choice in
            if choice.value == .fps48 { Divider() }
            Button {
                select(choice.value)
            } label: {
                if selection == choice.value {
                    Label(choice.title, systemImage: "checkmark")
                } else {
                    Text(choice.title)
                }
            }
            .disabled(!choice.enabled)
            .help(choice.help ?? choice.title)
        }
        if let reason = choices.first(where: { !$0.enabled })?.help {
            Divider()
            Text(reason).font(.caption)
        }
    }
}

/// Keep changing telemetry out of the menu hierarchy. Only the open
/// popover and the compact status row receive the one-second snapshots.
struct MotionDetails: View {
    @Environment(\.playerStrings) private var l10n
    @ObservedObject var model: PlayerViewModel

    private var absent: String { l10n("N/A") }

    private func number(_ value: Double?, scale: Double = 1) -> String {
        guard let value, value.isFinite else { return absent }
        return String(format: "%.2f", value * scale)
    }

    private func ms(_ value: Double?) -> String { number(value, scale: 1000) }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(spacing: 20) {
            Text(l10n(label)).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).monospacedDigit()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(l10n("Frame timing")).font(.headline)
            if let info = model.colorInfo {
                row("Transfer · Primaries", "\(info.gamma ?? absent) · \(info.primaries ?? absent)")
                let depth = info.bitDepth > 0 ? l10n.format("%lld bit", info.bitDepth) : absent
                let range = info.range.map { l10n($0) } ?? absent
                row("Matrix · Range · Depth", "\(info.matrix ?? absent) · \(range) · \(depth)")
                row("Presented", model.actualOutput.map(l10n.displaySummary) ?? absent)
                Divider()
            }
            if let data = model.currentMotion {
                let frames = data.frames
                let timing = data.timing
                let flow = data.flow
                let present = frames.presented > 0
                let nominal = data.nominalFPS > 0 ? data.nominalFPS : nil
                row("Source fps · Speed", "\(number(nominal)) · \(number(model.playbackRate))×")
                row("Screen limit · Draw limit", "\(data.screenHz) Hz · \(data.plan.displayHz) Hz")
                row("Selected · Effective target", "\(data.mode.title(in: l10n)) · \(number(nominal == nil ? nil : data.plan.targetFPS)) \(l10n("fps"))")
                row("Load level", "\(data.level)/3")
                if data.playing, data.interval > 0 {
                    let completed = frames.completed - frames.repeats
                    let synthesized = completed > 0 ? 100 * Double(frames.generated) / Double(completed) : nil
                    Divider()
                    Text(l10n.format("Last %@ s at %@ fps target", number(data.interval),
                                     number(nominal == nil ? nil : data.sampledPlan.targetFPS))).fontWeight(.medium)
                    row("Sampled engine · Load level", "\(l10n(data.engine)) · \(data.sampledLevel)/3")
                    row("Input · Generated per second", "\(number(data.perSecond(data.inputs))) · \(number(data.perSecond(frames.generated)))")
                    row("Generated share of unique outputs", synthesized == nil ? absent : "\(number(synthesized))%")
                    row("Presented fps incl. repeats", present ? number(data.perSecond(frames.presented)) : absent)
                    row("Presented real · Generated fps", present ?
                        "\(number(data.perSecond(frames.presentedReal))) · \(number(data.perSecond(frames.presentedSynth)))" : absent)
                    row("MetalFX · Warp · Cuts", "\(frames.metalFX) · \(frames.warp) · \(flow.cuts)")
                    row("MetalFX passes incl. warm-up · Overruns", "\(frames.nativePasses) · \(frames.nativeOverruns)")
                    row("Input gaps · mpv drops · Repeats", "\(data.missed) · \(data.mpvDrops) · \(frames.repeats)")
                    row("Skipped draws · Deferred phases", "\(timing.deferredDraws) · \(timing.skippedPhases)")
                    row("Flow requests · Late · Expired", "\(flow.requests) · \(flow.late) · \(flow.expired)")
                    row("Replaced · Failed · GPU errors", "\(flow.replaced) · \(flow.failed) · \(frames.failures)")
                    Divider()
                    row("RGB surfaces · CPU upload (MiB)",
                        "\(number(Double(timing.surfaceBytes) / 1_048_576)) · \(number(Double(timing.uploadBytes) / 1_048_576))")
                    row("Intermediates (MiB) · Pool drops since load",
                        "\(number(timing.intermediateBytes.map { Double($0) / 1_048_576 })) · \(timing.surfaceDrops.map(String.init) ?? absent)")
                    if let skips = timing.boundarySkips, skips > 0 {
                        row("Skipped at color changes since load", String(skips))
                    }
                    Text(l10n("Average time (ms)")).fontWeight(.medium)
                    row("Decoder completion", absent)
                    row("mpv notification to RGB ready", ms(timing.notificationToFrame.mean))
                    row("Software render incl. mpv wait", ms(timing.softwareRender.mean))
                    row("Flow queue · Compute", "\(ms(flow.attempts > 0 ? flow.waitSeconds / Double(flow.attempts) : nil)) · \(ms(flow.computed > 0 ? flow.computeSeconds / Double(flow.computed) : nil))")
                    row("Interpolation · Scaling (GPU samples)", "\(ms(frames.interpolationGPU.mean)) · \(ms(frames.scalingGPU.mean))")
                    row("Interpolation · Scaling (CPU encode)", "\(ms(timing.interpolationEncode.mean)) · \(ms(timing.scaleEncode.mean))")
                    row("GPU per distinct output", ms(frames.gpu.mean))
                    row("RGB ready to submit · Present delay", "\(ms(timing.submissionAge.mean)) · \(ms(frames.submitToPresent.mean))")
                    row("Presentation error · mpv A/V offset", "\(ms(frames.clockError.mean)) · \(ms(model.metrics.avSync))")
                } else {
                    Text(l10n(data.playing ? "Collecting samples…" : "Timing is suspended while playback is paused."))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(l10n("Waiting for video…")).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .frame(width: 376)
        .padding(16)
        .fixedSize(horizontal: false, vertical: true)
    }
}
