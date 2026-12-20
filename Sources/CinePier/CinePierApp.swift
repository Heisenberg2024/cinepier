import SwiftUI
import AppKit

enum CinePierBrand {
    static let name = "CinePier"
    static func text(_ key: String, in strings: PlayerStrings = InterfaceLanguage.system.resolve()) -> String {
        strings(key, table: "Welcome")
    }

    @MainActor static let mark = Bundle.module.url(forResource: name, withExtension: "svg")
        .flatMap(NSImage.init(contentsOf:))

    // The standard About panel formats its version in the launch language
    // and caches its credits. Keep the panel bound to the same preferences
    // as Settings, including while both windows are open.
    @MainActor fileprivate static private(set) var aboutPanel: NSPanel?

    @MainActor static func showAboutPanel(interface: InterfacePreferences) {
        if let aboutPanel {
            aboutPanel.makeKeyAndOrderFront(nil)
            return
        }
        let content = NSHostingView(rootView: PlayerAbout(interface: interface))
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: content.fittingSize),
                            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.title = text("about", in: interface.strings)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.contentView = content
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        aboutPanel = panel
    }
}

/// macOS routes the first URL to the player's SwiftUI scene. AppKit
/// delivers remaining Finder selections to the delegate in the same event.
/// Defer delivery one main-queue turn so a batch is handled exactly once.
@MainActor
final class MediaOpenDelegate: NSObject, NSApplicationDelegate {
    private let player: PlayerViewModel
    let menuBar = MenuBarLocalization()

    override convenience init() { self.init(player: CinePierApp.sharedViewModel) }

    init(player: PlayerViewModel) {
        self.player = player
        super.init()
    }

    func receive(_ urls: [URL]) {
        guard !player.showingOpenURL, !urls.isEmpty else { return }
        guard !player.isExportingVideo else { player.openExternal(urls); return }
        player.fileIntake.collect(urls, remember: !player.privatePlayback) { [weak player] selection, remember in
            player?.openExternal(selection, remember: remember)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        receive(urls)
    }
}

@main
struct CinePierApp: App {
    @NSApplicationDelegateAdaptor(MediaOpenDelegate.self) private var openDelegate

    /// Owned here (rather than in ContentView) so the menu-bar commands
    /// below can drive playback too — that's what gives us real keyboard
    /// shortcuts (Space, arrows) instead of mouse-only controls.
    ///
    /// Deliberately a plain `static let`, NOT `@StateObject`: observing the
    /// view model here would re-evaluate this App's `body` — and with it the
    /// whole `.commands` tree — for unrelated player-state changes. That can
    /// rebuild open menu-bar menus, making them flash and swallow clicks.
    /// Views that genuinely need to re-render on playback state observe it
    /// themselves; menus observe the narrow `menuState` instead.
    /// `static` guarantees a single instance even if SwiftUI re-creates the
    /// App struct.
    fileprivate static let sharedViewModel = PlayerViewModel()
    @StateObject private var interface = sharedViewModel.interface
    private var playerViewModel: PlayerViewModel { Self.sharedViewModel }

    init() {
        // A plain SPM executable has no .app bundle, so macOS launches it
        // as a background process: no Dock icon, no menu bar, and the
        // window can appear behind everything (or not at all). Promote it
        // to a regular foreground app and bring it to the front.
        DispatchQueue.main.async {
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    var body: some Scene {
        let l10n = interface.strings
        Window(CinePierBrand.name, id: "player") {
            ContentView(playerViewModel: playerViewModel)
                .playerLanguage(l10n)
                .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                    interface.refreshLanguage()
                }
                .onOpenURL { openDelegate.receive([$0]) }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .defaultSize(width: 1100, height: 640)
        .windowResizability(.contentSize)
        .onChange(of: l10n, initial: true) { _, strings in
            openDelegate.menuBar.use(strings)
            CinePierBrand.aboutPanel?.title = CinePierBrand.text("about", in: strings)
        }
        .onChange(of: interface.appearance, initial: true) { _, choice in
            NSApp.appearance = choice.appKitAppearance
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(CinePierBrand.text("about", in: l10n)) { CinePierBrand.showAboutPanel(interface: interface) }
            }
            PlaybackCommands(viewModel: playerViewModel, l10n: l10n)
            VideoSettingsCommands(viewModel: playerViewModel, l10n: l10n)
        }

        Settings {
            PlayerSettings(model: playerViewModel, interface: interface)
                .playerLanguage(l10n)
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                SettingsLink { Text(l10n("Settings…")) }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

extension FocusedValues {
    // Bare keys belong to the player only while its window owns focus.
    @Entry var playerShortcuts: Bool?
}

/// Menu-bar commands — these are what register the keyboard shortcuts.
///
/// Observes `menuState` rather than the view model itself, for the same
/// reason as `SettingsMenuContent`: broad observation at this level rebuilds
/// the menu-bar menus for unrelated player changes. `menuState` fires only
/// on the values these items display — play/pause, mute, whether a video is
/// loaded, whether an export is running.
struct PlaybackCommands: Commands {
    let viewModel: PlayerViewModel
    let l10n: PlayerStrings
    @FocusedValue(\.playerShortcuts) private var playerShortcuts
    @ObservedObject private var menuState: PlayerViewModel.MenuState

    init(viewModel: PlayerViewModel, l10n: PlayerStrings) {
        self.l10n = l10n
        self.viewModel = viewModel
        self.menuState = viewModel.menuState
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(l10n("Open File…")) {
                viewModel.presentOpenPanel()
            }
            .keyboardShortcut("o", modifiers: .command)
            .disabled(viewModel.isExportingVideo || viewModel.showingOpenURL)
            Button(l10n("Open URL…")) { viewModel.presentAddress() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(viewModel.isExportingVideo || viewModel.showingOpenURL)
            Menu(l10n("Open Recent")) {
                if viewModel.recent.isEmpty { Text(l10n("No Recent Media")) }
                ForEach(viewModel.recent) { entry in
                    Button(entry.label) { viewModel.load(entry.source) }
                }
                Divider()
                Button(l10n("Clear All History")) { viewModel.clearHistory() }
                    .disabled(viewModel.recent.isEmpty)
            }
            .disabled(viewModel.isExportingVideo || viewModel.showingOpenURL)
            Toggle(l10n("Private Playback"), isOn: Binding(
                get: { viewModel.privatePlayback }, set: { viewModel.privatePlayback = $0 }
            ))
            Button(l10n("Close Media")) { viewModel.closeMedia() }
                .disabled(viewModel.mediaSource == nil || viewModel.isExportingVideo)
        }

        // Keep View usable when AppKit assigns its system shortcut to Window.
        CommandGroup(after: .toolbar) {
            if l10n("View") != MenuBarTitles.systemViewTitle {
                Button(l10n("Toggle Full Screen")) { WindowControl.toggleFullScreen() }
                    .keyboardShortcut("f", modifiers: [.control, .command])
                    .disabled(playerShortcuts != true)
            }
        }

        CommandMenu(l10n("Playback")) {
            Button(l10n("Open Location…")) { viewModel.presentAddress() }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(viewModel.isExportingVideo || viewModel.showingOpenURL)
            Divider()
            Button(l10n(viewModel.wantsPlayback ? "Pause" : "Play")) {
                viewModel.togglePlayPause()
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(playerShortcuts != true || !viewModel.canPlayPause)

            Divider()

            Button(l10n("Previous Item")) { viewModel.previousItem() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(viewModel.playlist.previous == nil || viewModel.isExportingVideo || viewModel.showingOpenURL)
            Button(l10n("Next Item")) { viewModel.nextItem() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(viewModel.playlist.next == nil || viewModel.isExportingVideo || viewModel.showingOpenURL)
            Button(l10n("Back 10 Seconds")) { viewModel.step(by: -10) }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(playerShortcuts != true || !viewModel.canSeek)
            Button(l10n("Forward 10 Seconds")) { viewModel.step(by: 10) }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(playerShortcuts != true || !viewModel.canSeek)

            Divider()

            Button(l10n("Volume Up")) { viewModel.adjustVolume(by: 5) }
                .keyboardShortcut(.upArrow, modifiers: [])
                .disabled(playerShortcuts != true)
            Button(l10n("Volume Down")) { viewModel.adjustVolume(by: -5) }
                .keyboardShortcut(.downArrow, modifiers: [])
                .disabled(playerShortcuts != true)
            Button(l10n(viewModel.isMuted ? "Unmute" : "Mute")) { viewModel.toggleMute() }
                .keyboardShortcut("m", modifiers: [])
                .disabled(playerShortcuts != true)

            Divider()

            Toggle(l10n("Playlist & History"), isOn: Binding(
                get: { viewModel.showingQueue }, set: { viewModel.showingQueue = $0 }
            ))
            .keyboardShortcut("p", modifiers: [.command, .shift])
            Button(l10n("Add Files to Playlist…")) { viewModel.presentOpenPanel(appending: true) }
                .disabled(viewModel.isExportingVideo || viewModel.showingOpenURL)
            RepeatPicker(model: viewModel).playerLanguage(l10n)
            Toggle(l10n("Performance HUD"), isOn: Binding(
                get: { viewModel.showsHUD }, set: { viewModel.showsHUD = $0 }
            ))
            .keyboardShortcut("i", modifiers: .command)
            Divider()
            Button(l10n("Toggle Full Screen")) { WindowControl.toggleFullScreen() }
                .keyboardShortcut("f", modifiers: [])
                .disabled(playerShortcuts != true)
        }
    }
}

/// Keep rapidly changing playback metrics out of the menu hierarchy.
struct VideoSettingsCommands: Commands {
    let viewModel: PlayerViewModel
    let l10n: PlayerStrings

    var body: some Commands {
        CommandMenu(l10n("Video")) {
            SettingsMenuContent(viewModel: viewModel).playerLanguage(l10n)
        }
    }
}

/// Full-screen toggling. SwiftUI has no direct API for this on macOS, so we
/// reach for the key window — which is also what makes plain `F` (no
/// modifier) work as a player-style shortcut alongside macOS's own ⌃⌘F.
enum WindowControl {
    static func toggleFullScreen() {
        (NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first)?
            .toggleFullScreen(nil)
    }
}
