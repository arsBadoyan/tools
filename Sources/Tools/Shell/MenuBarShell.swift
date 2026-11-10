import AppKit
import SwiftUI

/// Which module page the panel shows.
@MainActor
final class ShellState: ObservableObject {
    @Published var page: String?
}

/// A borderless panel that takes keyboard input without activating Tools,
/// so other apps' windows stay active while it is open.
private final class ToolsPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// The single menu bar icon, its panel and the shared settings window.
@MainActor
final class MenuBarShell: NSObject {
    /// Posted right before the panel hides; child popovers close with it.
    nonisolated static let willHideNotification = Notification.Name("ToolsPanelWillHide")
    private static let defaultSymbol = "square.grid.2x2"
    private static let cornerRadius: CGFloat = 12
    let state = ShellState()
    private var statusItem: NSStatusItem!
    private var panel: ToolsPanel!
    private var hosting: NSHostingController<RootView>!
    private var modules: [ToolModule] = []
    private var statusSymbols: [String: String] = [:]
    private var previousApp: NSRunningApplication?
    private var keyMonitor: Any?
    private var outsideClickMonitor: Any?
    private var sizeObservation: NSKeyValueObservation?
    private var settingsWindow: NSWindow?
    /// When the panel last closed by itself (outside click or focus loss).
    private var lastAutoHide = Date.distantPast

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
        hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = [.preferredContentSize]
        makePanel()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isVisible, event.window === self.panel, event.keyCode == 53 else { return event }
            self.hide(restoreFocus: true)
            return nil
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(panelResignedKey), name: NSWindow.didResignKeyNotification, object: panel)
    }

    private func makePanel() {
        panel = ToolsPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 560),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow

        hosting.view.autoresizingMask = [.width, .height]
        if #available(macOS 26.0, *) {
            // The same Liquid Glass that system menus and menu bar extras use.
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = Self.cornerRadius
            glass.contentView = hosting.view
            panel.contentView = glass
        } else {
            let background = NSVisualEffectView()
            background.material = .menu
            background.blendingMode = .behindWindow
            background.state = .active
            background.maskImage = Self.roundedMask(radius: Self.cornerRadius)
            hosting.view.frame = background.bounds
            background.addSubview(hosting.view)
            panel.contentView = background
        }

        sizeObservation = hosting.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.layoutPanel() }
        }
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    var window: NSWindow? { panel }

    func isShowing(page: String) -> Bool { panel.isVisible && state.page == page }

    /// nil opens the home page, which is the first module.
    func show(page: String?) {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if frontmost?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = frontmost }
        navigate(to: page)
        layoutPanel()
        if !panel.isVisible {
            panel.orderFrontRegardless()
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] _ in
                Task { @MainActor in self?.autoHide() }
            }
        }
        panel.makeKey()
    }

    func hide(restoreFocus: Bool) {
        guard panel.isVisible else { return }
        NotificationCenter.default.post(name: Self.willHideNotification, object: self)
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        panel.orderOut(nil)
        // Tools is normally never active; it only is after a screenshot or an alert.
        if restoreFocus, NSApp.isActive { previousApp?.activate(options: []) }
    }

    /// Size the panel to its page and hang it under the menu bar icon.
    private func layoutPanel() {
        guard let button = statusItem.button, let buttonWindow = button.window else { return }
        var size = hosting.preferredContentSize
        if size.width < 1 || size.height < 1 { size = hosting.view.fittingSize }
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame ?? anchor
        var x = anchor.midX - size.width / 2
        x = min(max(x, visible.minX + 8), visible.maxX - 8 - size.width)
        let frame = NSRect(x: x, y: anchor.minY - 6 - size.height, width: size.width, height: size.height)
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }

    /// Close when focus moves to another app, but not to our own sheets, popovers or capture windows.
    @objc private func panelResignedKey() {
        DispatchQueue.main.async { [weak self] in
            guard let self, NSApp.keyWindow == nil else { return }
            self.autoHide()
        }
    }

    /// Closing on an outside click or focus loss. A press on our own menu bar icon
    /// is neither: the icon's click handler toggles the panel on release.
    private func autoHide() {
        guard panel.isVisible, !pointerIsOnIcon else { return }
        lastAutoHide = Date()
        hide(restoreFocus: false)
    }

    private var pointerIsOnIcon: Bool {
        guard let button = statusItem.button, let buttonWindow = button.window else { return false }
        return buttonWindow.convertToScreen(button.convert(button.bounds, to: nil)).contains(NSEvent.mouseLocation)
    }

    /// A module can swap the menu bar icon to signal its state; nil gives the slot back.
    func setStatusSymbol(_ symbol: String?, for moduleID: String) {
        statusSymbols[moduleID] = symbol
        updateIcon()
    }

    private func navigate(to page: String?) {
        guard let module = modules.first(where: { $0.id == page }) ?? modules.first else { return }
        module.willShow()
        state.page = module.id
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
        } else if panel.isVisible {
            hide(restoreFocus: true)
        } else if Date().timeIntervalSince(lastAutoHide) < 0.4 {
            // Safety net: the press already closed the panel, the release must not reopen it.
            lastAutoHide = .distantPast
        } else {
            show(page: nil)
        }
    }

    @objc func openSettings() {
        hide(restoreFocus: false)
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(modules: modules)))
            window.title = "Настройки Tools"
            // One continuous surface like System Settings: no separate title bar strip.
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
