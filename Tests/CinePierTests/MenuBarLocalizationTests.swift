import AppKit
import XCTest
@testable import CinePier

@MainActor
final class MenuBarLocalizationTests: XCTestCase {
    private func submenu(_ title: String, in menu: NSMenu) -> NSMenu {
        let submenu = NSMenu(title: title)
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
        return submenu
    }

    private func command(_ title: String, in menu: NSMenu) -> NSMenuItem {
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
    }

    func testSwitchingBothWaysPreservesNativeCommandAndShortcut() {
        let bar = NSMenu()
        let app = submenu("CinePier", in: bar)
        let quit = command("Quit CinePier", in: app)
        let file = submenu("File", in: bar)
        let close = command("Close", in: file)
        let edit = submenu("Edit", in: bar)
        let target = NSResponder()
        let copy = edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        copy.target = target
        copy.keyEquivalentModifierMask = [.command, .shift]
        copy.isEnabled = false
        copy.identifier = .init("original")
        let view = submenu("View", in: bar)
        let fullScreen = command("Enter Full Screen", in: view)
        let window = submenu("Window", in: bar)
        let zoom = command("Zoom", in: window)
        let help = command("CinePier Help", in: submenu("Help", in: bar))
        let english = ["CinePier", "File", "Edit", "View", "Window", "Help"]
        let chinese = ["CinePier", "文件", "编辑", "显示", "窗口", "帮助"]

        for language in [PlayerStrings.simplifiedChinese, .english, .simplifiedChinese] {
            let titles = MenuBarTitles(language, screens: [])
            titles.apply(to: bar)
            titles.apply(to: bar)
            let isChinese = language == .simplifiedChinese
            XCTAssertEqual(bar.items.map(\.title), isChinese ? chinese : english)
            XCTAssertEqual(bar.items.compactMap { $0.submenu?.title }, isChinese ? chinese : english)
            XCTAssertEqual([quit, close, copy, fullScreen, zoom, help].map(\.title),
                           isChinese ? ["退出CinePier", "关闭", "拷贝", "进入全屏幕", "缩放", "CinePier帮助"]
                                     : ["Quit CinePier", "Close", "Copy", "Enter Full Screen", "Zoom", "CinePier Help"])
            XCTAssertTrue(edit.items.first === copy)
            XCTAssertTrue(copy.target === target)
            XCTAssertEqual(copy.action, #selector(NSText.copy(_:)))
            XCTAssertEqual(copy.keyEquivalent, "c")
            XCTAssertEqual(copy.keyEquivalentModifierMask, [.command, .shift])
            XCTAssertEqual(copy.identifier?.rawValue, "original")
            XCTAssertFalse(copy.isEnabled)
        }
    }

    func testOnlyTranslatesKnownCommandsInTheirOwnMenus() {
        let bar = NSMenu()
        let services = submenu("Services", in: submenu("CinePier", in: bar))
        let service = command("Copy", in: services)
        let recent = submenu("Open Recent", in: submenu("File", in: bar))
        let filename = command("Close", in: recent)
        let track = command("Left", in: submenu("Video", in: bar))
        let window = submenu("Window", in: bar)
        let display = command("Move to Studio", in: window)
        let other = command("Move to Playlist", in: window)
        let left = command("Left", in: submenu("Move & Resize", in: window))
        let tile = command("Right of Screen", in: submenu("Full Screen Tile", in: window))
        let contact = command("Contact…", in: submenu("AutoFill", in: submenu("Edit", in: bar)))
        MenuBarTitles(.simplifiedChinese, screens: ["Studio"]).apply(to: bar)
        XCTAssertEqual([service, filename, track, other].map(\.title), ["Copy", "Close", "Left", "Move to Playlist"])
        XCTAssertEqual([display, left, tile, contact].map(\.title), ["移到“Studio”", "左侧", "屏幕右侧", "联系人…"])
        XCTAssertEqual(services.title, "服务")
        MenuBarTitles(.english, screens: ["Studio"]).apply(to: bar)
        XCTAssertEqual([display, left, tile, contact].map(\.title), ["Move to Studio", "Left", "Right of Screen", "Contact…"])
    }

    func testLocalizesNativeFullScreenInEitherSystemLocation() {
        for section in ["View", "Window"] {
            let bar = NSMenu()
            let menu = submenu(section, in: bar)
            let toggle = menu.addItem(withTitle: "Exit Full Screen",
                                      action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            toggle.keyEquivalentModifierMask = .function
            let titles = MenuBarTitles(.simplifiedChinese, screens: [])
            titles.apply(to: bar)
            XCTAssertEqual(menu.numberOfItems, 1)
            XCTAssertTrue(menu.items.first === toggle)
            XCTAssertEqual(toggle.title, "退出全屏幕")
            XCTAssertEqual(toggle.keyEquivalentModifierMask, .function)
            toggle.title = "Enter Full Screen"
            titles.apply(to: bar)
            XCTAssertEqual(toggle.title, "进入全屏幕")
        }
    }

    func testRestoresTranslationsAfterSwiftUIRebuildsAndAppKitAddsCommands() async {
        let bar = NSMenu()
        let edit = submenu("Edit", in: bar)
        let observer = MenuBarLocalization { bar }
        observer.use(.simplifiedChinese)
        await nextMenuUpdate()
        XCTAssertEqual(edit.title, "编辑")
        let paste = command("Paste", in: edit)
        await nextMenuUpdate()
        XCTAssertEqual(paste.title, "粘贴")
        paste.title = "Paste"
        let rebuilt = submenu("File", in: bar)
        let close = command("Close", in: rebuilt)
        await nextMenuUpdate()
        XCTAssertEqual(paste.title, "粘贴")
        XCTAssertEqual(rebuilt.title, "文件")
        XCTAssertEqual(close.title, "关闭")
        observer.use(.english)
        observer.use(.simplifiedChinese)
        observer.use(.english)
        await nextMenuUpdate()
        XCTAssertEqual(bar.items.map(\.title), ["Edit", "File"])
        XCTAssertEqual(paste.title, "Paste")
        XCTAssertEqual(close.title, "Close")
    }

    private func nextMenuUpdate() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
