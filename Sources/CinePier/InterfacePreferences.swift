import Combine
import SwiftUI

enum PlayerAppearance: String {
    case system, light, dark

    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

enum InterfaceLanguage: String {
    case system, english = "en", simplifiedChinese = "zh-Hans"

    func resolve(preferred: [String] = Locale.preferredLanguages) -> PlayerStrings {
        switch self {
        case .system:
            let supported = PlayerStrings.allCases.map(\.rawValue)
            let match = Bundle.preferredLocalizations(from: supported, forPreferences: preferred).first
            return match.flatMap(PlayerStrings.init) ?? .english
        case .english: return .english
        case .simplifiedChinese: return .simplifiedChinese
        }
    }
}

/// Localize only interface strings, never filenames, subtitle text, saved
/// option values or data passed to mpv. Resolve the SwiftPM bundle explicitly
/// so switching language doesn't need a process-wide AppleLanguages override.
enum PlayerStrings: String, CaseIterable {
    case english = "en", simplifiedChinese = "zh-Hans"

    var locale: Locale { Locale(identifier: rawValue) }

    func callAsFunction(_ key: String, table: String? = nil) -> String {
        Bundle.module.localizedString(forKey: key, value: key, table: table,
                                      localizations: [locale.language])
    }

    func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: self(key), locale: locale, arguments: arguments)
    }
}

/// Observe these infrequently changing preferences independently of playback
/// so updating the clock or moving the volume slider can't rebuild menus.
final class InterfacePreferences: ObservableObject {
    private let store: UserDefaults
    @Published var appearance: PlayerAppearance {
        didSet { store.set(appearance.rawValue, forKey: "appAppearance") }
    }
    @Published var language: InterfaceLanguage {
        didSet {
            store.set(language.rawValue, forKey: "interfaceLanguage")
            strings = language.resolve()
        }
    }
    @Published private(set) var strings: PlayerStrings

    init(store: UserDefaults) {
        self.store = store
        appearance = store.string(forKey: "appAppearance").flatMap(PlayerAppearance.init) ?? .system
        let language = store.string(forKey: "interfaceLanguage").flatMap(InterfaceLanguage.init) ?? .system
        self.language = language
        strings = language.resolve()
    }

    func refreshLanguage() {
        let resolved = language.resolve()
        if strings != resolved { strings = resolved }
    }
}

extension EnvironmentValues {
    @Entry var playerStrings = InterfaceLanguage.system.resolve()
}

extension View {
    func playerLanguage(_ strings: PlayerStrings) -> some View {
        environment(\.playerStrings, strings).environment(\.locale, strings.locale)
    }
}

extension NSSavePanel {
    /// Open and save panels can remain open next to Settings. Only refresh
    /// the labels we own, leaving the user's selection and filename alone.
    func begin(interface: InterfacePreferences, prompt: String,
               title: @escaping (PlayerStrings) -> String,
               completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let labels = interface.$strings.removeDuplicates().sink { [weak self] strings in
            guard let self else { return }
            self.title = title(strings)
            self.prompt = strings(prompt)
            if !(self is NSOpenPanel) { self.nameFieldLabel = strings("Save As") }
        }
        begin { response in
            labels.cancel()
            completion(response)
        }
    }
}

extension Color {
    /// Small text must remain readable on light sheets as well as dark video controls.
    private static func playerColor(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }

    static let playerAccent = playerColor(light: NSColor(srgbRed: 0, green: 0.40, blue: 0.42, alpha: 1),
                                          dark: .systemMint)
    static let playerWarning = playerColor(light: NSColor(srgbRed: 0.57, green: 0.25, blue: 0, alpha: 1),
                                           dark: NSColor(srgbRed: 1, green: 0.74, blue: 0.39, alpha: 1))
    static let playerError = playerColor(light: NSColor(srgbRed: 0.67, green: 0.10, blue: 0.16, alpha: 1),
                                         dark: NSColor(srgbRed: 1, green: 0.55, blue: 0.53, alpha: 1))
    static let playerSurface = playerColor(light: NSColor(white: 0.97, alpha: 1),
                                           dark: NSColor(white: 0.095, alpha: 1))
}
