import SwiftUI
import SuperResCore

// Keep the menu and panel on the same bindings. In a menu only changes to
// MenuState should invalidate the picker while the pointer is tracking it.
struct ImageModePicker: View {
    let model: PlayerViewModel

    var body: some View {
        Picker("AI Image Enhancer", selection: Binding(
            get: { model.imageMode },
            set: { if $0 != .max || model.maxAvailable { model.imageMode = $0 } }
        )) {
            Text("Off").tag(ImageMode.off)
            Text("Auto").tag(ImageMode.auto)
            Text("Classic").tag(ImageMode.classic)
            Text("Neural").tag(ImageMode.neural).disabled(model.superResolutionUnsupported)
            Text("Max (Export)").tag(ImageMode.max).disabled(!model.maxAvailable)
        }
        .disabled(model.colorInfo?.isHDR == true)
        .help(model.maxHelp)
    }
}

struct ScaleModePicker: View {
    let model: PlayerViewModel

    var body: some View {
        Picker("Super Resolution", selection: Binding(
            get: { model.resolutionMode }, set: { model.resolutionMode = $0 }
        )) {
            Text("Off").tag(ScaleMode.off)
            Text("Auto").tag(ScaleMode.auto)
            Text("1.3×").tag(ScaleMode.x13)
            Text("1.5×").tag(ScaleMode.x15)
            Text("2.0×").tag(ScaleMode.x2)
        }
        .disabled(model.superResolutionUnsupported || model.colorInfo?.isHDR == true)
        .help("Auto uses the visible video size, frame rate, GPU time and system pressure.")
    }
}

struct PictureControls: View {
    @ObservedObject var model: PlayerViewModel

    var body: some View {
        HStack(spacing: 12) {
            Text("Image Enhancement").frame(width: 136, alignment: .leading)
            ImageModePicker(model: model)
                .labelsHidden().pickerStyle(.segmented)
                .frame(minWidth: 309, maxWidth: 400)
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
            .disabled(model.imageMode == .off || model.colorInfo?.isHDR == true)
            .help(model.imageMode == .auto ? "Auto stays at or below this strength." : "Mix the enhanced image with the original.")
        }
        HStack(spacing: 12) {
            Text("Super Resolution").frame(width: 136, alignment: .leading)
            ScaleModePicker(model: model)
                .labelsHidden().pickerStyle(.segmented)
                .frame(minWidth: 220, maxWidth: 400)
            Spacer(minLength: 0)
            Text("Motion").foregroundStyle(.secondary)
            Picker("AI Frame Interpolation", selection: $model.frameInterpolationMultiplier) {
                Text("Off").tag(1)
                Text("2×").tag(2)
                Text("3×").tag(3)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 149)
        }

        HStack(spacing: 12) {
            Text("Compare").frame(width: 136, alignment: .leading)
            ComparisonPicker(model: model)
                .labelsHidden().pickerStyle(.segmented)
                .frame(minWidth: 320, maxWidth: 400)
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
