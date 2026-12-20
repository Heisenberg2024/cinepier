import SwiftUI
import AppKit

enum CinePierBrand {
    static let name = "CinePier"
    static func text(_ key: String) -> String {
        Bundle.module.localizedString(forKey: key, value: nil, table: "Welcome")
    }

    @MainActor static let mark = Bundle.module.url(forResource: name, withExtension: "svg")
        .flatMap(NSImage.init(contentsOf:))

    @MainActor static func showAboutPanel() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let credits = NSAttributedString(string: text("description"), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor, .paragraphStyle: style
        ])
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: name, .credits: credits])
    }
}

/// macOS routes the first URL to the player's SwiftUI scene. AppKit
/// delivers remaining Finder selections to the delegate in the same event.
/// Defer delivery one main-queue turn so a batch is handled exactly once.
@MainActor
final class MediaOpenDelegate: NSObject, NSApplicationDelegate {
    private let player: PlayerViewModel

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
        Window(CinePierBrand.name, id: "player") {
            ContentView(playerViewModel: playerViewModel)
                .onOpenURL { openDelegate.receive([$0]) }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .defaultSize(width: 1100, height: 640)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(CinePierBrand.text("about")) { CinePierBrand.showAboutPanel() }
            }
            PlaybackCommands(viewModel: playerViewModel)
            VideoSettingsCommands(viewModel: playerViewModel)
        }
    }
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
    @ObservedObject private var menuState: PlayerViewModel.MenuState

    init(viewModel: PlayerViewModel) {
        self.viewModel = viewModel
        self.menuState = viewModel.menuState
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open File…") {
                viewModel.presentOpenPanel()
            }
            .keyboardShortcut("o", modifiers: .command)
            .disabled(viewModel.isExportingVideo || viewModel.showingOpenURL)
            Button("Open URL…") { viewModel.presentAddress() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(viewModel.isExportingVideo || viewModel.showingOpenURL)
            Menu("Open Recent") {
                if viewModel.recent.isEmpty { Text("No Recent Media") }
                ForEach(viewModel.recent) { entry in
                    Button(entry.label) { viewModel.load(entry.source) }
                }
                Divider()
                Button("Clear All History") { viewModel.clearHistory() }
                    .disabled(viewModel.recent.isEmpty)
            }
            .disabled(viewModel.isExportingVideo || viewModel.showingOpenURL)
            Toggle("Private Playback", isOn: Binding(
                get: { viewModel.privatePlayback }, set: { viewModel.privatePlayback = $0 }
            ))
            Button("Close Media") { viewModel.closeMedia() }
                .disabled(viewModel.mediaSource == nil || viewModel.isExportingVideo)
        }

        CommandMenu("Playback") {
            Button("Open Location…") { viewModel.presentAddress() }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(viewModel.isExportingVideo || viewModel.showingOpenURL)
            Divider()
            Button(viewModel.wantsPlayback ? "Pause" : "Play") {
                viewModel.togglePlayPause()
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(!viewModel.canPlayPause)

            Divider()

            Button("Previous Item") { viewModel.previousItem() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(viewModel.playlist.previous == nil || viewModel.isExportingVideo || viewModel.showingOpenURL)
            Button("Next Item") { viewModel.nextItem() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(viewModel.playlist.next == nil || viewModel.isExportingVideo || viewModel.showingOpenURL)
            Button("Back 10 Seconds") { viewModel.step(by: -10) }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(!viewModel.canSeek)
            Button("Forward 10 Seconds") { viewModel.step(by: 10) }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(!viewModel.canSeek)

            Divider()

            Button("Volume Up") { viewModel.adjustVolume(by: 5) }
                .keyboardShortcut(.upArrow, modifiers: [])
            Button("Volume Down") { viewModel.adjustVolume(by: -5) }
                .keyboardShortcut(.downArrow, modifiers: [])
            Button(viewModel.isMuted ? "Unmute" : "Mute") { viewModel.toggleMute() }
                .keyboardShortcut("m", modifiers: [])

            Divider()

            Toggle("Playlist & History", isOn: Binding(
                get: { viewModel.showingQueue }, set: { viewModel.showingQueue = $0 }
            ))
            .keyboardShortcut("p", modifiers: [.command, .shift])
            Button("Add Files to Playlist…") { viewModel.presentOpenPanel(appending: true) }
                .disabled(viewModel.isExportingVideo || viewModel.showingOpenURL)
            RepeatPicker(model: viewModel)
            Toggle("Performance HUD", isOn: Binding(
                get: { viewModel.showsHUD }, set: { viewModel.showsHUD = $0 }
            ))
            .keyboardShortcut("i", modifiers: .command)
            Divider()
            Button("Toggle Full Screen") { WindowControl.toggleFullScreen() }
                .keyboardShortcut("f", modifiers: [])
        }
    }
}

/// The "Video" settings menu — same items as the video's right-click menu
/// (in full screen: move the pointer to the top of the screen to reveal the
/// menu bar). Kept OUT of `PlaybackCommands` on purpose: that struct
/// observes the whole view model (it needs the Play/Pause label), so it
/// re-evaluates on every time-position tick — nesting this menu there made
/// it flash and un-clickable during playback. Here the view model is a plain
/// reference and `SettingsMenuContent` subscribes only to `menuState`.
struct VideoSettingsCommands: Commands {
    let viewModel: PlayerViewModel

    var body: some Commands {
        CommandMenu("Video") {
            SettingsMenuContent(viewModel: viewModel)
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
