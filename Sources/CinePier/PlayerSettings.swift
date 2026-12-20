import SwiftUI

struct PlayerSettings: View {
    @ObservedObject var model: PlayerViewModel
    @ObservedObject var interface: InterfacePreferences
    @Environment(\.playerStrings) private var l10n

    var body: some View {
        Form {
            Section(l10n("General")) {
                Picker(l10n("Appearance"), selection: $interface.appearance) {
                    Text(l10n("System")).tag(PlayerAppearance.system)
                    Text(l10n("Light")).tag(PlayerAppearance.light)
                    Text(l10n("Dark")).tag(PlayerAppearance.dark)
                }
                .pickerStyle(.segmented)
                Picker(l10n("Interface Language"), selection: $interface.language) {
                    Text(l10n("System")).tag(InterfaceLanguage.system)
                    Text(verbatim: "简体中文").tag(InterfaceLanguage.simplifiedChinese)
                    Text(verbatim: "English").tag(InterfaceLanguage.english)
                }
            }
            Section(l10n("Playback")) {
                LabeledContent(l10n("Volume")) {
                    Slider(value: $model.volume, in: 0...100)
                        .accessibilityLabel(l10n("Volume"))
                        .frame(width: 180)
                    Text(model.volume / 100, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().frame(width: 46, alignment: .trailing)
                }
                LabeledContent(l10n("Picture Preset")) {
                    Menu(l10n(model.preset.title)) { PresetActions(model: model) }
                        .fixedSize()
                        .disabled(model.colorInfo?.bypassSDREffects == true)
                }
                PictureOptions.scale(model).menu
                    .pickerStyle(.menu)
                HDROutputPicker(model: model)
            }
            Section {
                Toggle(l10n("Private Playback"), isOn: $model.privatePlayback)
            } header: {
                Text(l10n("Privacy"))
            } footer: {
                Text(l10n("Hide recent media and stop saving history and progress."))
            }
        }
        .formStyle(.grouped)
        .frame(width: 490)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle(l10n("Settings"))
    }
}

struct HDROutputPicker: View {
    @ObservedObject var model: PlayerViewModel
    @Environment(\.playerStrings) private var l10n

    var body: some View {
        Picker(l10n("HDR output"), selection: $model.hdrPreference) {
            Text(l10n("Auto")).tag(HDRPreference.auto)
            Text(l10n("SDR Tone Mapping")).tag(HDRPreference.sdr)
        }
        .pickerStyle(.segmented)
    }
}

struct PlayerAbout: View {
    @ObservedObject var interface: InterfacePreferences

    var body: some View {
        let l10n = interface.strings
        let info = Bundle.main.infoDictionary
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 76, height: 76)
                .accessibilityHidden(true)
            Text(CinePierBrand.name).font(.title.bold())
            if let version = info?["CFBundleShortVersionString"] as? String {
                let build = (info?["CFBundleVersion"] as? String).map { " (\($0))" } ?? ""
                Text(l10n.format("Version %@", version + build)).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Text(CinePierBrand.text("description", in: l10n))
            if let license = info?["NSHumanReadableCopyright"] as? String {
                Text(l10n(license)).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(width: 342)
        .environment(\.locale, l10n.locale)
    }
}
