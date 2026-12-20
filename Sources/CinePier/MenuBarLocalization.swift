import AppKit

/// SwiftUI builds the standard menus in the launch language. Keep those
/// NSMenuItems (including their responders, validation and shortcuts) intact.
@MainActor
struct MenuBarTitles {
    private let headings: [String: String]
    private let commands: [String: [String: String]]

    // AppKit identifies View by its original title. In other languages it
    // may put its full-screen command under Window, leaving View empty.
    static let systemViewTitle = Bundle(for: NSMenu.self)
        .localizedString(forKey: "View", value: "View", table: "MenuCommands")

    init(_ language: PlayerStrings, screens: [String] = NSScreen.screens.map(\.localizedName)) {
        // Recognize the host's initial labels and either of our own previous
        // translations. Framework tables are optional aliases for other macOS
        // languages. All displayed translations come from CinePier's bundle.
        let swiftUI = Bundle(identifier: "com.apple.SwiftUI")
        let appKit = Bundle(for: NSMenu.self)
        func labels(_ keys: [String], argument: String = CinePierBrand.name) -> [String: String] {
            var result: [String: String] = [:]
            for key in keys {
                let title = language(key).replacingOccurrences(of: "%@", with: argument)
                let aliases = [
                    PlayerStrings.english(key), PlayerStrings.simplifiedChinese(key),
                    swiftUI?.localizedString(forKey: key, value: key, table: "MainMenu") ?? key,
                    appKit.localizedString(forKey: key, value: key, table: "MenuCommands")
                ]
                for alias in aliases {
                    result[alias.replacingOccurrences(of: "%@", with: argument)] = title
                }
            }
            return result
        }

        headings = labels(["File", "Edit", "View", "Window", "Help"])
        var windowCommands = labels([
            "Enter Full Screen", "Exit Full Screen", "Minimize", "Minimize All", "Zoom", "Zoom All",
            "Fill", "Center", "Move & Resize", "Full Screen Tile", "Bring All to Front", "Arrange in Front", "Remove Window from Set"
        ])
        for name in screens {
            windowCommands.merge(labels(["Move to %@", "Move All to %@"], argument: name)) { old, _ in old }
        }
        commands = [
            CinePierBrand.name: labels(["Services", "Hide %@", "Hide Others", "Show All", "Quit %@",
                                        "Quit and Keep Windows", "Quit and Close All Windows"]),
            language("File"): labels(["Close", "Close All"]),
            language("Edit"): labels(["Undo", "Redo", "Cut", "Copy", "Paste", "Delete", "Select All",
                                      "AutoFill", "Start Dictation…", "Stop Dictation", "Emoji & Symbols"]),
            language("AutoFill"): labels(["Contact…", "Passwords…", "Credit Card…"]),
            language("View"): labels(["Enter Full Screen", "Exit Full Screen"]),
            language("Window"): windowCommands,
            language("Full Screen Tile"): labels(["Left of Screen", "Right of Screen"]),
            language("Move & Resize"): labels([
                "Halves", "Left", "Right", "Top", "Bottom", "Quarters", "Top Left", "Top Right",
                "Bottom Left", "Bottom Right", "Arrange", "Left & Right", "Left & Quarters",
                "Right & Left", "Right & Quarters", "Top & Bottom", "Top & Quarters",
                "Bottom & Top", "Bottom & Quarters", "Return to Previous Size"
            ]),
            language("Help"): labels(["%@ Help"])
        ]
    }

    func includes(_ menu: NSMenu, in main: NSMenu) -> Bool {
        if menu === main { return true }
        if menu.supermenu === main {
            return headings[menu.title] != nil || menu.title == CinePierBrand.name
        }
        return menu.supermenu?.supermenu === main && (commands[menu.title] != nil || menu.title.isEmpty)
    }

    func apply(to main: NSMenu) {
        for item in main.items {
            guard let menu = item.submenu else { continue }
            if let title = headings[item.title] ?? headings[menu.title] {
                rename(item, to: title)
                applyCommands(in: menu, section: title)
            } else if item.title == CinePierBrand.name {
                applyCommands(in: menu, section: CinePierBrand.name)
            }
        }
    }

    private func applyCommands(in menu: NSMenu, section: String) {
        guard let labels = commands[section] else { return }
        // Only visit known command groups. Never descend into Open Recent,
        // services, media track menus, or rename a window list entry.
        for item in menu.items {
            guard !(item.target is NSWindow), let title = labels[item.title] else { continue }
            rename(item, to: title)
            if let submenu = item.submenu { applyCommands(in: submenu, section: title) }
        }
    }

    private func rename(_ item: NSMenuItem, to title: String) {
        if item.title != title {
            item.title = title
            // SwiftUI can retain the previous accessibility title even after
            // the visible NSMenuItem title changes. Clear our label on reset.
            if item.submenu == nil {
                item.setAccessibilityLabel(item.accessibilityTitle() == title ? nil : title)
            }
        }
        if let menu = item.submenu, !menu.title.isEmpty, menu.title != title { menu.title = title }
    }
}

/// AppKit inserts some commands only on first use, and SwiftUI can replace
/// part of the menu bar as scene focus changes. Coalesce edits on the main
/// queue so we never modify a menu in the middle of its construction.
@MainActor
final class MenuBarLocalization: NSObject {
    private let mainMenu: @MainActor () -> NSMenu?
    private var language: PlayerStrings?
    private var titles: MenuBarTitles?
    private var pending = false

    init(mainMenu: @escaping @MainActor () -> NSMenu? = { NSApp.mainMenu }) {
        self.mainMenu = mainMenu
        super.init()
    }

    func use(_ language: PlayerStrings) {
        if titles == nil {
            NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(scheduleUpdate),
                name: NSWindow.didBecomeKeyNotification, object: nil)
            for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification, NSMenu.didRemoveItemNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(menuChanged(_:)), name: name, object: nil)
            }
        }
        self.language = language
        titles = MenuBarTitles(language)
        scheduleUpdate()
    }

    @objc private func screensChanged() {
        if let language { use(language) }
    }

    @objc private func menuChanged(_ notification: Notification) {
        guard !pending, let menu = notification.object as? NSMenu, let main = mainMenu(),
              titles?.includes(menu, in: main) == true else { return }
        scheduleUpdate()
    }

    @objc private func scheduleUpdate() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let main = self.mainMenu() { self.titles?.apply(to: main) }
            self.pending = false
        }
    }
}
