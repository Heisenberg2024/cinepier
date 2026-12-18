import SwiftUI
import SuperResCore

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
        Self(title: "AI Image Enhancer", selection: model.imageMode, enabled: model.colorInfo?.bypassSDREffects != true,
             choices: [.init("Off", .off), .init("Auto", .auto), .init("Classic", .classic),
                       .init("Neural", .neural, enabled: !model.superResolutionUnsupported),
                       .init("Max (Export)", .max, enabled: model.maxAvailable, help: model.maxHelp)]) {
            guard $0 != .max || model.maxAvailable,
                  $0 != .neural || !model.superResolutionUnsupported else { return }
            model.imageMode = $0
        }
    }
}

extension PictureOptions where Value == ScaleMode {
    static func scale(_ model: PlayerViewModel) -> Self {
        Self(title: "Super Resolution", selection: model.resolutionMode,
             enabled: !model.superResolutionUnsupported && model.colorInfo?.bypassSDREffects != true,
             choices: [.init("Off", .off), .init("Auto", .auto), .init("1.3×", .x13),
                       .init("1.5×", .x15), .init("2.0×", .x2)]) { model.resolutionMode = $0 }
    }
}

extension PictureOptions where Value == ComparisonMode {
    static func compare(_ model: PlayerViewModel) -> Self {
        Self(title: "Compare", selection: model.compareMode, enabled: model.isLoaded,
             choices: [.init("Enhanced", .enhanced), .init("Original", .original),
                       .init("Left / Right", .leftRight), .init("Top / Bottom", .topBottom)]) {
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
        control.setAccessibilityLabel(options.title)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.options = options
        apply(to: control)
    }

    func apply(to control: NSSegmentedControl) {
        for (index, choice) in options.choices.enumerated() {
            control.setEnabled(options.enabled && choice.enabled, forSegment: index)
            control.setToolTip(choice.help, forSegment: index)
        }
        let index = options.choices.firstIndex { $0.value == options.selection } ?? -1
        if index != control.selectedSegment { control.selectedSegment = index }
    }
}

struct PictureControls: View {
    @ObservedObject var model: PlayerViewModel

    var body: some View {
        HStack(spacing: 12) {
            Text("Image Enhancement").frame(width: 136, alignment: .leading)
            PictureSegments(options: .image(model))
                .frame(minWidth: 308, maxWidth: 400)
                .help(model.maxHelp)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Text(model.imageMode == .auto ? "Limit" : "Strength")
                    .foregroundStyle(.secondary)
                Slider(value: $model.enhancementStrength, in: 0...1, step: 0.01)
                    .frame(minWidth: 64, idealWidth: 106, maxWidth: 150)
                    .accessibilityLabel(model.imageMode == .auto ? "Maximum strength" : "Enhancement strength")
                Text(model.enhancementStrength, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit().frame(width: 39, alignment: .trailing)
            }
            .disabled(model.imageMode == .off || model.colorInfo?.bypassSDREffects == true)
            .help(model.imageMode == .auto ? "Auto stays at or below this strength." : "Mix the enhanced image with the original.")
        }
        HStack(spacing: 12) {
            Text("Super Resolution").frame(width: 136, alignment: .leading)
            PictureSegments(options: .scale(model))
                .frame(minWidth: 308, maxWidth: 400)
                .help("Auto uses the visible video size, frame rate, GPU time and system pressure.")
            Spacer(minLength: 0)
            Text("Motion").foregroundStyle(.secondary)
            Menu(model.motionMode.title) { PictureOptions.motion(model).actions }
                .frame(width: 149)
                .accessibilityLabel("AI Frame Interpolation")
                .help("Choose a multiplier or a target. The actual engine and rate appear below.")
        }

        HStack(spacing: 12) {
            Text("Compare").frame(width: 136, alignment: .leading)
            PictureSegments(options: .compare(model))
                .frame(minWidth: 308, maxWidth: 400)
                .help("Drag to compare the same frame before and after image enhancement and scaling. Motion stays in sync.")
            Spacer(minLength: 0)
            Text("Hold V").foregroundStyle(.secondary)
                .help("Hold V to preview the original picture. Release to return to the selected comparison.")
            Button("All AI Off") { model.disableAllEffects() }
                .disabled(!model.hasEffects && model.compareMode == .enhanced)
                .help("Turn off image enhancement, super resolution and motion interpolation.")
        }

        if model.imageMode == .max {
            Text(model.maxHelp).font(.caption).foregroundStyle(.secondary)
        }
        if model.superResolutionUnsupported {
            Text("This GPU cannot run MetalFX scaling. Neural uses Classic and Super Resolution is off.")
                .font(.caption).foregroundStyle(.orange)
        }
    }
}
