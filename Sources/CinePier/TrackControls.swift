import SwiftUI

struct TrackControls: View {
    @Environment(\.playerStrings) private var l10n
    @ObservedObject var model: PlayerViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(l10n("Audio & Subtitles"), systemImage: "captions.bubble").font(.headline)
            if !model.audioTracks.isEmpty {
                Picker(l10n("Audio"), selection: Binding(get: { model.currentAudioTrackID }, set: model.selectAudioTrack)) {
                    ForEach(model.audioTracks) { track in
                        Text(videoTrackLabel(for: track, in: l10n)).tag(track.id)
                    }
                }
            } else {
                Text(l10n("No audio tracks")).foregroundStyle(.secondary)
            }
            Picker(l10n("Subtitles"), selection: Binding(get: { model.currentSubtitleTrackID }, set: model.selectSubtitleTrack)) {
                Text(l10n("Off")).tag(Int64(0))
                ForEach(model.subtitleTracks) { track in
                    Text(videoTrackLabel(for: track, in: l10n)).tag(track.id)
                }
            }
            .disabled(model.subtitleTracks.isEmpty)
            Divider()
            Toggle(l10n("AI Subtitles"), isOn: $model.subtitlesEnabled)
                .toggleStyle(.switch).disabled(model.subtitleCues.isEmpty)
            if !model.localOnlyReason.isEmpty {
                Text(l10n(model.localOnlyReason)).foregroundStyle(.secondary).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Picker(l10n("Language"), selection: $model.subtitleLanguage) {
                ForEach(model.availableSubtitleLocales, id: \.identifier) { locale in
                    Text(languageLabel(for: locale)).tag(locale)
                }
            }
            .disabled(model.isGeneratingSubtitles || !model.canProcessLocalFile)
            HStack {
                if model.isGeneratingSubtitles {
                    ProgressView(value: model.subtitleGenerationProgress)
                    Button(l10n("Cancel")) { model.cancelSubtitleGeneration() }
                } else {
                    Button(l10n("Generate Subtitles")) { model.generateSubtitles() }
                        .disabled(!model.canProcessLocalFile)
                    Button(l10n("Export .srt…")) { model.exportSRT() }
                        .disabled(model.subtitleCues.isEmpty)
                }
            }
            HStack {
                if model.isTranslatingSubtitles { ProgressView().controlSize(.small) }
                Picker(l10n("Translate to"), selection: $model.translationTargetIdentifier) {
                    Text(l10n("Off")).tag("")
                    Text(l10n("Traditional Chinese")).tag("zh-Hant")
                    Text(l10n("Simplified Chinese")).tag("zh-Hans")
                    Text(l10n("English")).tag("en")
                    Text(l10n("Japanese")).tag("ja")
                    Text(l10n("Korean")).tag("ko")
                    Text(l10n("Spanish")).tag("es")
                    Text(l10n("French")).tag("fr")
                    Text(l10n("German")).tag("de")
                }
                .disabled(model.subtitleCues.isEmpty || model.isGeneratingSubtitles)
            }
            if let error = model.subtitleIssue {
                Text(error.label(in: l10n)).font(.caption).foregroundStyle(Color.playerError).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 318, alignment: .leading)
        .padding(18)
    }

    private func languageLabel(for locale: Locale) -> String {
        let name = l10n.languageName(locale)
        let installed = model.installedSpeechLocaleIdentifiers.contains(locale.identifier(.bcp47))
        return installed ? l10n.format("%@ (downloaded)", name) : name
    }
}
