import AppKit
import SwiftUI

@main
enum ToolsMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

/// One tool inside Tools. It gets a page in the popover (the first module is the home page,
/// the others are in the top-right menu), and optionally a section in the shared settings
/// window and items in the right-click menu.
/// A new tool is a type conforming to this protocol plus one line in `AppDelegate.modules`.
@MainActor
protocol ToolModule: AnyObject {
    var id: String { get }
    var title: String { get }
    var symbol: String { get }
    func start(shell: MenuBarShell)
    func stop()
    /// Called each time the module's page is about to appear.
    func willShow()
    func makePage() -> AnyView
    func makeSettings() -> AnyView?
    func quickMenuItems() -> [NSMenuItem]
}

extension ToolModule {
    func stop() {}
    func willShow() {}
    func makeSettings() -> AnyView? { nil }
    func quickMenuItems() -> [NSMenuItem] { [] }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let shell = MenuBarShell()
    private let modules: [ToolModule] = [ClipboardModule(), TranslateModule(), SleepModule()]

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureMainMenu()
        shell.install(modules: modules)
        modules.forEach { $0.start(shell: shell) }
        Updater.shared.start()
    }

    /// Text fields in popovers and windows need an Edit menu for ⌘C / ⌘V / ⌘A to work.
    private func configureMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Завершить Tools", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem(title: "Правка", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Правка")
        for (title, action, key) in [("Отменить", "undo:", "z"), ("Вырезать", "cut:", "x"),
                                     ("Копировать", "copy:", "c"), ("Вставить", "paste:", "v"),
                                     ("Выбрать всё", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        shell.show(page: nil)
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        modules.forEach { $0.stop() }
    }
}
