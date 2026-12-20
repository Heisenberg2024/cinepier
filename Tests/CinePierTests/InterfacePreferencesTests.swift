import AppKit
import SwiftUI
import XCTest
import CinePierCore
@testable import CinePier

@MainActor
final class InterfacePreferencesTests: XCTestCase {
    private func store() throws -> UserDefaults {
        let key = "cinepier-interface-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        addTeardownBlock { defaults.removePersistentDomain(forName: key) }
        return defaults
    }

    func testSystemDefaultsOverridesAndResetAcrossLaunches() throws {
        let defaults = try store()
        let original = InterfacePreferences(store: defaults)
        XCTAssertEqual(original.language, .system)
        XCTAssertEqual(original.strings, InterfaceLanguage.system.resolve())
        XCTAssertEqual(original.appearance, .system)
        XCTAssertNil(original.appearance.appKitAppearance)
        original.language = .simplifiedChinese
        original.appearance = .dark
        let restored = InterfacePreferences(store: defaults)
        XCTAssertEqual(restored.language, .simplifiedChinese)
        XCTAssertEqual(restored.strings, .simplifiedChinese)
        XCTAssertEqual(restored.appearance.appKitAppearance?.name, .darkAqua)
        restored.language = .english
        restored.appearance = .light
        let light = InterfacePreferences(store: defaults)
        XCTAssertEqual(light.strings, .english)
        XCTAssertEqual(light.appearance.appKitAppearance?.name, .aqua)
        light.appearance = .system
        light.language = .system
        let reset = InterfacePreferences(store: defaults)
        XCTAssertEqual(reset.language, .system)
        XCTAssertEqual(reset.appearance, .system)
        defaults.set("unknown", forKey: "interfaceLanguage")
        defaults.set("unknown", forKey: "appAppearance")
        let invalid = InterfacePreferences(store: defaults)
        XCTAssertEqual(invalid.language, .system)
        XCTAssertEqual(invalid.appearance, .system)
    }

    func testMatchesPreferredSupportedLanguageAndFallsBackToEnglish() {
        for code in ["zh-Hans-CN", "zh-CN", "zh-SG", "zh-Hans"] {
            XCTAssertEqual(InterfaceLanguage.system.resolve(preferred: [code, "en-US"]), .simplifiedChinese)
        }
        XCTAssertEqual(InterfaceLanguage.system.resolve(preferred: ["en-US", "zh-CN"]), .english)
        XCTAssertEqual(InterfaceLanguage.system.resolve(preferred: ["fr", "zh-CN"]), .simplifiedChinese)
        XCTAssertEqual(InterfaceLanguage.system.resolve(preferred: ["de-DE"]), .english)
        XCTAssertEqual(InterfaceLanguage.english.resolve(preferred: ["zh-CN"]), .english)
        XCTAssertEqual(InterfaceLanguage.simplifiedChinese.resolve(preferred: ["en"]), .simplifiedChinese)
    }

    func testBundledTranslationsCoverTheSameKeysAndFormats() throws {
        func strings(_ table: String, _ language: PlayerStrings) throws -> [String: String] {
            let url = try XCTUnwrap(Bundle.module.url(forResource: table, withExtension: "strings",
                                                     subdirectory: nil, localization: language.rawValue))
            XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent.lowercased(),
                           "\(language.rawValue.lowercased()).lproj")
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
            return try XCTUnwrap(plist as? [String: String])
        }
        func formats(_ string: String) -> [String] {
            string.matches(of: #/%(\.\d+)?(lld|d|f|@|%)/#).map { String($0.0) }
        }
        for table in ["Welcome", "Localizable"] {
            let english = try strings(table, .english)
            let chinese = try strings(table, .simplifiedChinese)
            XCTAssertEqual(Set(english.keys), Set(chinese.keys))
            for (key, value) in english {
                let translation = try XCTUnwrap(chinese[key], key)
                XCTAssertFalse(translation.isEmpty, key)
                XCTAssertEqual(formats(value), formats(translation), key)
                XCTAssertEqual(PlayerStrings.english(key, table: table), value)
                XCTAssertEqual(PlayerStrings.simplifiedChinese(key, table: table), translation)
            }
        }
    }

    func testSwitchingLanguageRefreshesControlsAndActivitiesWithoutChangingMediaPreferences() throws {
        let model = PlayerViewModel(store: try store())
        defer { model.mpv.shutdown() }
        model.selectPreset(.lowPower)
        model.hdrPreference = .sdr
        model.volume = 32
        let speech = model.subtitleLanguage
        let control = NSSegmentedControl(labels: PictureOptions.image(model).choices.map(\.title),
                                          trackingMode: .selectOne, target: nil, action: nil)
        let progress = PlayerActivity.exporting(12.5, minutesLeft: 2)
        model.playbackIssue = PlayerIssue(VideoExportError.processingFailed("Writer failed."))
        for language in [InterfaceLanguage.simplifiedChinese, .english, .simplifiedChinese] {
            model.interface.language = language
            let strings = model.interface.strings
            let chinese = language == .simplifiedChinese
            PictureSegments(options: .image(model)).apply(to: control)
            XCTAssertEqual(control.label(forSegment: 1), chinese ? "自动" : "Auto")
            XCTAssertEqual(control.selectedSegment, 2)
            XCTAssertEqual(strings("Settings…"), chinese ? "设置…" : "Settings…")
            XCTAssertEqual(CinePierBrand.text("openFile", in: strings), chinese ? "打开文件…" : "Open File…")
            XCTAssertEqual(MotionMode.fps60.title(in: strings), chinese ? "目标 60 帧/秒" : "Target 60 FPS")
            XCTAssertEqual(progress.label(in: strings), chinese ? "正在导出视频… 12.50%，预计还需 2 分钟"
                                                               : "Exporting video… 12.50% — about 2 min left")
            XCTAssertEqual(strings(MediaSource.InputError.credentials.localizedDescription),
                           chinese ? "请移除网址中的用户名和密码。" : "Remove the username and password from the URL.")
            XCTAssertEqual(strings.format("Track %lld", Int64(7)), chinese ? "轨道 7" : "Track 7")
            XCTAssertEqual(model.playbackErrorMessage, chinese ? "导出失败。写入失败。" : "Export failed: Writer failed.")
            XCTAssertEqual(model.subtitleLanguage, speech)
            XCTAssertEqual(model.translationTargetIdentifier, "")
            XCTAssertEqual(model.preset, .lowPower)
            XCTAssertEqual(model.hdrPreference, .sdr)
            XCTAssertEqual(model.volume, 32)
        }
    }

    func testHUDAndColorDescriptionsUseTheInterfaceLanguage() throws {
        let model = PlayerViewModel(store: try store())
        defer { model.mpv.shutdown() }
        let english = PlayerStrings.english
        let chinese = PlayerStrings.simplifiedChinese
        let pq = MPVPlayer.ColorInfo(gamma: "pq", primaries: "bt.2020", maxLuminance: 1000, bitDepth: 10)
        let sdr = MPVPlayer.ColorInfo(gamma: "bt.1886", primaries: "bt.709", maxLuminance: 0, bitDepth: 8)
        XCTAssertEqual(chinese.colorSummary(pq), "PQ 10 位")
        XCTAssertEqual(english.colorSummary(pq), pq.description)
        XCTAssertEqual(chinese.colorSummary(sdr), "SDR")
        XCTAssertEqual(chinese.displaySummary(.sdr), "sRGB · SDR 10 位")
        let linear = DisplayColor(target: .linearP3, headroom: 1.5)
        XCTAssertEqual(chinese.displaySummary(linear), "线性 P3 · FP16 · 1.50×")
        XCTAssertEqual(english.displaySummary(linear), linear.description)
        let hud = HUDSnapshot(model, strings: chinese)
        XCTAssertEqual(hud.status, "空闲")
        XCTAssertTrue(hud.rows.contains { $0.label == "输出" && $0.value == "—" })
        XCTAssertTrue(hud.rows.contains { $0.label == "目标 / 显示" && $0.value.hasSuffix("帧/秒") })
        XCTAssertFalse(hud.rows.contains { $0.value.contains("N/A") })
        XCTAssertEqual(HUDSnapshot(model, strings: english).status, "Idle")
    }

    func testTrackNamesAndExportSuggestionsKeepMediaTextVerbatim() {
        func track(_ language: String, _ name: String?) -> MPVPlayer.Track {
            .init(id: 2, kind: .audio, title: name, lang: language, isDefault: true, isSelected: true, codec: "aac")
        }
        let commentary = track("eng", "Director 100%")
        XCTAssertEqual(videoTrackLabel(for: commentary, in: .simplifiedChinese), "Director 100% (英语) — 默认")
        XCTAssertEqual(videoTrackLabel(for: commentary, in: .english), "Director 100% (English) — default")
        XCTAssertEqual(videoTrackLabel(for: track("und", nil), in: .simplifiedChinese), "轨道 2 — 默认")
        XCTAssertEqual(videoTrackLabel(for: track("eng", "English"), in: .english), "English — default")
        let title = "100% 中文 %@"
        XCTAssertEqual(PlayerStrings.english.exportName(title, testClip: true), "\(title) (test).mp4")
        XCTAssertEqual(PlayerStrings.simplifiedChinese.exportName(title, testClip: true), "\(title)（测试片段）.mp4")
        XCTAssertEqual(PlayerStrings.simplifiedChinese.exportName(title, testClip: false), "\(title)（增强版）.mp4")
    }

    func testRuntimeKeysHaveTranslationsAndUnknownDiagnosticsArePreserved() throws {
        let zh = PlayerStrings.simplifiedChinese
        let modes = NetworkConfiguration.Mode.allCases.map(\.rawValue) + Playlist.RepeatMode.allCases.map(\.rawValue)
        let presets = QualityPreset.allCases.flatMap { [$0.title, $0.summary] }
        let messages = ["audio output initialization failed", "video output initialization failed",
                        "unrecognized file format", "something happened", "limited", "full",
                        "User-Agent", "Referer", "Save As", "Choose", "Add", "Export", "Open"]
        for key in modes + presets + messages {
            XCTAssertNotEqual(zh(key), key, key)
        }
        let model = PlayerViewModel(store: try store())
        defer { model.mpv.shutdown() }
        model.interface.language = .english
        XCTAssertEqual(model.videoTitle, "No video loaded")
        model.interface.language = .simplifiedChinese
        XCTAssertEqual(model.videoTitle, "未载入视频")
        XCTAssertEqual(PlayerIssue.message("External error #12").label(in: zh), "External error #12")
        XCTAssertEqual(PlayerIssue.message("audio output initialization failed").label(in: zh), "无法初始化音频输出。")
        let failure = MPVPlayer.Failure(missingNetworkOption: "network-timeout")
        XCTAssertEqual(failure.message, "This mpv version lacks the required network option network-timeout.")
        XCTAssertEqual(failure.issue.label(in: zh), "当前版本的 mpv 缺少必要的网络选项 network-timeout。")
    }

    func testPlayerTextContrastOnBothAppearances() {
        func luminance(_ color: Color, in environment: EnvironmentValues) -> Double {
            let c = color.resolve(in: environment)
            return 0.2126 * Double(c.linearRed) + 0.7152 * Double(c.linearGreen) + 0.0722 * Double(c.linearBlue)
        }
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            let background = luminance(.playerSurface, in: environment)
            XCTAssertEqual(background > 0.5, scheme == .light)
            for foreground in [Color.playerAccent, .playerWarning, .playerError] {
                let text = luminance(foreground, in: environment)
                let contrast = (max(background, text) + 0.05) / (min(background, text) + 0.05)
                XCTAssertGreaterThanOrEqual(contrast, 4.5, "\(foreground) on \(scheme)")
            }
        }
    }
}
