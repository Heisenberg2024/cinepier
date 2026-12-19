import SwiftUI

struct TrackControls: View {
    @ObservedObject var model: PlayerViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Audio & Subtitles", systemImage: "captions.bubble").font(.headline)
            if !model.audioTracks.isEmpty {
                Picker("Audio", selection: Binding(get: { model.currentAudioTrackID }, set: model.selectAudioTrack)) {
                    ForEach(model.audioTracks) { track in
                        Text(videoTrackLabel(for: track)).tag(track.id)
                    }
                }
            } else {
                Text("No audio tracks").foregroundStyle(.secondary)
            }
            Picker("Subtitles", selection: Binding(get: { model.currentSubtitleTrackID }, set: model.selectSubtitleTrack)) {
                Text("Off").tag(Int64(0))
                ForEach(model.subtitleTracks) { track in
                    Text(videoTrackLabel(for: track)).tag(track.id)
                }
            }
            .disabled(model.subtitleTracks.isEmpty)
            Divider()
            Toggle("AI Subtitles", isOn: $model.subtitlesEnabled)
                .toggleStyle(.switch).disabled(model.subtitleCues.isEmpty)
            if !model.localOnlyReason.isEmpty {
                Text(model.localOnlyReason).foregroundStyle(.secondary).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Picker("Language", selection: $model.subtitleLanguage) {
                ForEach(model.availableSubtitleLocales, id: \.identifier) { locale in
                    Text(languageLabel(for: locale)).tag(locale)
                }
            }
            .disabled(model.isGeneratingSubtitles || !model.canProcessLocalFile)
            HStack {
                if model.isGeneratingSubtitles {
                    ProgressView(value: model.subtitleGenerationProgress)
                    Button("Cancel") { model.cancelSubtitleGeneration() }
                } else {
                    Button("Generate Subtitles") { model.generateSubtitles() }
                        .disabled(!model.canProcessLocalFile)
                    Button("Export .srt…") { model.exportSRT() }
                        .disabled(model.subtitleCues.isEmpty)
                }
            }
            HStack {
                if model.isTranslatingSubtitles { ProgressView().controlSize(.small) }
                Picker("Translate to", selection: $model.translationTargetIdentifier) {
                    Text("Off").tag("")
                    Text("Traditional Chinese").tag("zh-Hant")
                    Text("Simplified Chinese").tag("zh-Hans")
                    Text("English").tag("en")
                    Text("Japanese").tag("ja")
                    Text("Korean").tag("ko")
                    Text("Spanish").tag("es")
                    Text("French").tag("fr")
                    Text("German").tag("de")
                }
                .disabled(model.subtitleCues.isEmpty || model.isGeneratingSubtitles)
            }
            if let error = model.subtitleErrorMessage {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 318, alignment: .leading)
        .padding(18)
    }

    private func languageLabel(for locale: Locale) -> String {
        let name = locale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
        let installed = model.installedSpeechLocaleIdentifiers.contains(locale.identifier(.bcp47))
        return installed ? "\(name) (downloaded)" : name
    }
}
