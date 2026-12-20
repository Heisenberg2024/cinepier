import Foundation

/// Keep the phase and its data until presentation. A language change can
/// reformat a running operation without restarting it or parsing UI text.
enum PlayerActivity {
    case downloading(Locale)
    case extracting, transcribing
    case startingExport, exporting(Double, minutesLeft: Double?)
    case checkingRemux, remuxing(Int)
    case checkingConversion, converting(Int)
    case startingTranslation, translating(Int, total: Int)

    func label(in l10n: PlayerStrings) -> String {
        switch self {
        case .downloading(let locale):
            return l10n.format("Downloading speech model for %@… (one-time)", l10n.languageName(locale))
        case .extracting: return l10n("Extracting audio track…")
        case .transcribing: return l10n("Transcribing audio…")
        case .startingExport:
            return l10n("Exporting video… 0.00% (interpolation makes this slower than real time)")
        case .exporting(let percent, let minutes):
            if let minutes {
                return l10n.format("Exporting video… %.2f%% — about %.0f min left", percent, minutes)
            }
            return l10n.format("Exporting video… %.2f%%", percent)
        case .checkingRemux: return l10n("Checking source colors before repackaging…")
        case .remuxing(let percent): return l10n.format("Repackaging video for export… %lld%%", percent)
        case .checkingConversion: return l10n("Checking source colors before conversion…")
        case .converting(let percent): return l10n.format("Preparing source for export… %lld%%", percent)
        case .startingTranslation: return l10n("Translating subtitles with Apple Intelligence…")
        case .translating(let count, let total): return l10n.format("Translating subtitles… %lld/%lld", count, total)
        }
    }
}

extension PlayerStrings {
    func colorSummary(_ info: MPVPlayer.ColorInfo) -> String {
        guard info.bitDepth > 0, info.isHDR || info.bitDepth > 8 else { return info.signalName }
        return format("%@ %lld-bit", info.signalName, info.bitDepth)
    }

    func displaySummary(_ output: DisplayColor) -> String {
        switch output.target {
        case .sRGB: return self("sRGB · SDR 10-bit")
        case .displayP3: return self("Display P3 · SDR 10-bit")
        case .linearP3: return format("Linear P3 · FP16 · %.2f×", output.headroom)
        }
    }

    func exportName(_ baseName: String, testClip: Bool) -> String {
        let stem = baseName.isEmpty ? self("Enhanced") : baseName
        return format(testClip ? "%@ (test).mp4" : "%@ (enhanced).mp4", stem)
    }

    func languageName(_ language: Locale) -> String {
        locale.localizedString(forIdentifier: language.identifier) ?? language.identifier
    }
}

/// Save only the details displayed to the user. A change of language
/// can then re-render an existing alert, including one with diagnostics.
enum PlayerIssue {
    case message(String)
    case explanation(String, String)
    case speechModel(Locale, String)
    case untranslated(Int)
    case extraction(Int32, String)

    init(_ error: Error) {
        switch error {
        case VideoExportError.unsupportedSource(let reason):
            self = .explanation("This video can't be exported yet: %@", reason)
        case VideoExportError.unreadableSource(let reason):
            self = .explanation("Couldn't read the source video: %@", reason)
        case VideoExportError.writerSetupFailed(let reason):
            self = .explanation("Couldn't create the output file: %@", reason)
        case VideoExportError.processingFailed(let reason):
            self = .explanation("Export failed: %@", reason)
        case SubtitleGenerationError.recognitionFailed(let underlying):
            self = .explanation("Transcription failed: %@", underlying.localizedDescription)
        case MediaImportError.extractionFailed(let code, let log):
            self = .extraction(code, log.split(separator: "\n").suffix(2).joined(separator: " "))
        default:
            self = .message(error.localizedDescription)
        }
    }

    func label(in l10n: PlayerStrings) -> String {
        switch self {
        case .message(let key):
            return l10n(key)
        case .explanation(let key, let reason):
            return l10n.format(key, l10n(reason))
        case .speechModel(let locale, let reason):
            return l10n.format("Couldn't download the speech model for %@: %@", l10n.languageName(locale), l10n(reason))
        case .untranslated(let count):
            return l10n.format("%lld line(s) could not be reliably translated and kept their original text. Try translating again.", count)
        case .extraction(let code, let tail):
            return l10n.format("Audio extraction failed (ffmpeg exited %d). %@", code, tail)
        }
    }
}
