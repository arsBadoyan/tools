import AppKit
import SwiftUI

/// Which page the popover shows: nil is the home panel with the tiles.
@MainActor
final class ShellState: ObservableObject {
    @Published var page: String?
}

/// The single menu bar icon, its popover and the shared settings window.
@MainActor
final class MenuBarShell: NSObject {
    private static let defaultSymbol = "square.grid.2x2"
    let state = ShellState()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var modules: [ToolModule] = []
    private var statusSymbols: [String: String] = [:]
    private var previousApp: NSRunningApplication?
    private var keyMonitor: Any?
    private var settingsWindow: NSWindow?

    func install(modules: [ToolModule]) {
        self.modules = modules
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem.button?.toolTip = "Tools"
        updateIcon()

        let root = RootView(state: state, modules: modules,
                            open: { [weak self] page in self?.navigate(to: page) },
                            openSettings: { [weak self] in self?.openSettings() })
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = false

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.popover.isShown, event.window === self.window, event.keyCode == 53 else { return event }
            self.hide(restoreFocus: true)
            return nil
        }
    }

    var window: NSWindow? { popover.contentViewController?.view.window }

    func isShowing(page: String?) -> Bool { popover.isShown && state.page == page }

    func show(page: String?) {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if frontmost?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = frontmost }
        navigate(to: page)
        guard let button = statusItem.button else { return }
        NSApp.activate(ignoringOtherApps: true)
        if !popover.isShown { popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
        window?.makeKey()
    }

    func hide(restoreFocus: Bool) {
        popover.performClose(nil)
        if restoreFocus { previousApp?.activate(options: []) }
    }

    /// A module can swap the menu bar icon to signal its state; nil gives the slot back.
    func setStatusSymbol(_ symbol: String?, for moduleID: String) {
        statusSymbols[moduleID] = symbol
        updateIcon()
    }

    private func navigate(to page: String?) {
        if let page { modules.first { $0.id == page }?.willShow() }
        state.page = page
    }

    private func updateIcon() {
        let custom = modules.lazy.compactMap { self.statusSymbols[$0.id] }.first
        statusItem?.button?.image = NSImage(systemSymbolName: custom ?? Self.defaultSymbol, accessibilityDescription: "Tools")
        statusItem?.button?.image?.isTemplate = true
    }

    @objc private func statusClicked(_ sender: Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            for module in modules {
                let items = module.quickMenuItems()
                guard !items.isEmpty else { continue }
                if menu.numberOfItems > 0 { menu.addItem(.separator()) }
                items.forEach { menu.addItem($0) }
            }
            menu.addItem(.separator())
            let settings = menu.addItem(withTitle: "Настройки…", action: #selector(openSettings), keyEquivalent: ",")
            settings.target = self
            menu.addItem(withTitle: "Завершить Tools", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else if popover.isShown {
            hide(restoreFocus: true)
        } else {
            show(page: nil)
        }
    }

    @objc func openSettings() {
        if popover.isShown { popover.performClose(nil) }
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(modules: modules)))
            window.title = "Настройки Tools"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
