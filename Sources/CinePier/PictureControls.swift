import SwiftUI
import CinePierCore

/// Menu and panel consume the same snapshot. Each value that affects a
/// segment is explicit, so a view update from another control is visible.
@MainActor
struct PictureOptions<Value: Hashable> {
    struct Choice {
        let title: String
        let value: Value
        let enabled: Bool
        let help: String?

        init(_ title: String, _ value: Value, enabled: Bool = true, help: String? = nil) {
            self.title = title
            self.value = value
            self.enabled = enabled
            self.help = help
        }
    }

    let title: String
    let selection: Value
    let enabled: Bool
    let choices: [Choice]
    let select: @MainActor @Sendable (Value) -> Void

    var menu: some View {
        Picker(title, selection: Binding(get: { selection }, set: select)) {
            ForEach(choices, id: \.value) { choice in
                Text(choice.title).tag(choice.value).disabled(!choice.enabled)
            }
        }
        .disabled(!enabled)
    }
}

extension PictureOptions where Value == ImageMode {
    static func image(_ model: PlayerViewModel) -> Self {
        let l10n = model.interface.strings
        return Self(title: l10n("AI Image Enhancer"), selection: model.imageMode, enabled: model.colorInfo?.bypassSDREffects != true,
             choices: [.init(l10n("Off"), .off), .init(l10n("Auto"), .auto), .init(l10n("Classic"), .classic),
                       .init(l10n("Neural"), .neural, enabled: !model.superResolutionUnsupported),
                       .init(l10n("Max (Export)"), .max, enabled: model.maxAvailable, help: l10n(model.maxHelp))]) {
            guard $0 != .max || model.maxAvailable,
                  $0 != .neural || !model.superResolutionUnsupported else { return }
            model.imageMode = $0
        }
    }
}

extension PictureOptions where Value == ScaleMode {
    static func scale(_ model: PlayerViewModel) -> Self {
        let l10n = model.interface.strings
        return Self(title: l10n("Super Resolution"), selection: model.resolutionMode,
             enabled: !model.superResolutionUnsupported && model.colorInfo?.bypassSDREffects != true,
             choices: [.init(l10n("Off"), .off), .init(l10n("Auto"), .auto), .init("1.3×", .x13),
                       .init("1.5×", .x15), .init("2.0×", .x2),
                       .init("4K", .fourK, help: "3840 × 2160"), .init("5K", .fiveK, help: "5120 × 2880")]) {
            model.resolutionMode = $0
        }
    }
}

extension PictureOptions where Value == ComparisonMode {
    static func compare(_ model: PlayerViewModel) -> Self {
        let l10n = model.interface.strings
        return Self(title: l10n("Compare"), selection: model.compareMode, enabled: model.isLoaded,
             choices: [.init(l10n("Enhanced"), .enhanced), .init(l10n("Original"), .original),
                       .init(l10n("Left / Right"), .leftRight), .init(l10n("Top / Bottom"), .topBottom)]) {
            model.compareMode = $0
        }
    }
}

/// SwiftUI's segmented picker can select a disabled child tag on macOS.
/// Use per-segment AppKit state and tooltips, including for offline Max.
struct PictureSegments<Value: Hashable>: NSViewRepresentable {
    let options: PictureOptions<Value>

    @MainActor final class Coordinator: NSObject {
        var options: PictureOptions<Value>
        init(_ options: PictureOptions<Value>) { self.options = options }

        @objc func change(_ control: NSSegmentedControl) {
            let index = control.selectedSegment
            guard options.enabled, options.choices.indices.contains(index), options.choices[index].enabled else {
                control.selectedSegment = options.choices.firstIndex { $0.value == options.selection } ?? -1
                return
            }
            options.select(options.choices[index].value)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(options) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: options.choices.map(\.title), trackingMode: .selectOne,
                                         target: context.coordinator, action: #selector(Coordinator.change(_:)))
        control.segmentDistribution = .fillProportionally
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.options = options
        apply(to: control)
    }

    func apply(to control: NSSegmentedControl) {
        control.setAccessibilityLabel(options.title)
        for (index, choice) in options.choices.enumerated() {
            if control.label(forSegment: index) != choice.title {
                control.setLabel(choice.title, forSegment: index)
            }
            control.setEnabled(options.enabled && choice.enabled, forSegment: index)
            control.setToolTip(choice.help, forSegment: index)
        }
        let index = options.choices.firstIndex { $0.value == options.selection } ?? -1
        if index != control.selectedSegment { control.selectedSegment = index }
    }
}

struct PresetActions: View {
    @Environment(\.playerStrings) private var l10n
    let model: PlayerViewModel
    // A Menu caches its content independently of the surrounding popover.
    // Only subscribe to choices that can change its checkmarks or availability.
    @ObservedObject private var menuState: PlayerViewModel.MenuState

    init(model: PlayerViewModel) {
        self.model = model
        self.menuState = model.menuState
    }

    var body: some View {
        ForEach(QualityPreset.allCases, id: \.self) { preset in
            Button {
                model.selectPreset(preset)
            } label: {
                Label(l10n(preset.title), systemImage: model.preset == preset ? "checkmark" : preset.symbol)
            }
            .help(l10n(preset == .custom && !model.hasCustomPreset
                  ? "Change any picture or motion setting to save Custom." : preset.summary))
            .disabled((preset == .custom && !model.hasCustomPreset) ||
                      ((preset == .balanced || preset == .quality) && model.superResolutionUnsupported) ||
                      model.colorInfo?.bypassSDREffects == true)
        }
    }
}

struct PictureControls: View {
    @Environment(\.playerStrings) private var l10n
    @ObservedObject var model: PlayerViewModel

    private var bypass: Bool { model.colorInfo?.bypassSDREffects == true }
    private var picture: String? {
        guard let result = model.currentPicture else { return nil }
        let plan = result.plan
        let engine = plan.engine == .off ? l10n("Off") :
            String(format: "%@ %.0f%%", l10n(plan.engine.rawValue.capitalized), plan.strength * 100)
        let output = result.output
        return "\(engine) · \(output.width)×\(output.height)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(l10n("Picture"), systemImage: "wand.and.stars").font(.headline)
                Spacer()
                Menu(l10n(model.preset.title)) { PresetActions(model: model) }
                    .frame(width: 162)
                    .accessibilityLabel(l10n("Picture preset"))
                    .disabled(bypass)
            }
            if let notice = model.hdrNotice {
                Label(notice, systemImage: "sun.max").font(.callout).foregroundStyle(Color.playerWarning)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                note(l10n(model.preset.summary))
            }
            Divider()
            if let info = model.colorInfo, VideoSignal(info)?.transfer.hdr == true {
                VStack(alignment: .leading, spacing: 7) {
                    HDROutputPicker(model: model)
                    note(l10n("Auto uses EDR when the display and signal allow it. HDR playback is experimental. SDR effects stay off."))
                }
                Divider()
            }
            VStack(alignment: .leading, spacing: 7) {
                Text(l10n("Image Enhancement")).fontWeight(.medium)
                PictureSegments(options: .image(model))
                    .frame(maxWidth: .infinity).help(l10n(model.maxHelp))
                HStack(spacing: 10) {
                    Text(l10n(model.imageMode == .auto ? "Strength limit" : "Strength")).foregroundStyle(.secondary)
                    Slider(value: $model.enhancementStrength, in: 0...1, step: 0.01)
                        .accessibilityLabel(l10n(model.imageMode == .auto ? "Maximum strength" : "Enhancement strength"))
                    Text(model.enhancementStrength, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().frame(width: 39, alignment: .trailing)
                }
                .disabled(model.imageMode == .off || bypass)
                note(l10n(model.maxHelp))
            }
            VStack(alignment: .leading, spacing: 7) {
                Text(l10n("Super Resolution")).fontWeight(.medium)
                PictureSegments(options: .scale(model))
                    .frame(maxWidth: .infinity)
                if model.superResolutionUnsupported {
                    note(l10n("MetalFX scaling is unavailable. Neural falls back to Classic."))
                } else if !bypass {
                    if model.resolutionMode == .auto {
                        note(l10n("Auto fits the window and native display resolution up to 5K. High frame rates or heavy load may reduce the target."))
                    } else if model.resolutionMode.target != nil {
                        note(l10n("4K and 5K preserve the aspect ratio and never shrink larger videos. The selection also applies to exports."))
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(l10n("Frame Interpolation")).fontWeight(.medium)
                    Spacer()
                    Menu(model.motionMode.title(in: l10n)) { PictureOptions.motion(model).actions }
                        .frame(width: 162).accessibilityLabel(l10n("AI Frame Interpolation"))
                        .disabled(bypass)
                }
                if model.nativeFrameInterpolationUnsupported && !bypass {
                    note(l10n("MetalFX interpolation is unavailable. Supported phases use Warp."))
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(l10n("Compare")).fontWeight(.medium)
                    Spacer()
                    Text(l10n("Hold V for original")).foregroundStyle(.secondary).font(.caption)
                }
                PictureSegments(options: .compare(model)).frame(maxWidth: .infinity)
                    .help(l10n("Drag the divider to compare the same frame. Motion stays in sync."))
            }
            HStack {
                Button(l10n("Restore Defaults")) { model.resetPresets() }
                    .help(l10n("Select Auto and clear saved Custom settings."))
                    .disabled(bypass)
                Spacer()
                if let picture {
                    Text(picture).lineLimit(1).monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(20)
        .frame(width: 408)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
