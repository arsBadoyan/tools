import AppKit
import SwiftUI

/// A borderless panel over other apps that never activates Tools.
private final class OverlayPanel: NSPanel {
    var acceptsKey = false
    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }

    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
    }
}

/// The same material as the Tools panel: Liquid Glass on macOS 26, a menu-like blur before it.
private func glass(around content: NSView, radius: CGFloat) -> NSView {
    content.autoresizingMask = [.width, .height]
    if #available(macOS 26.0, *) {
        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = radius
        glass.contentView = content
        return glass
    }
    let background = NSVisualEffectView()
    background.material = .menu
    background.blendingMode = .behindWindow
    background.state = .active
    background.wantsLayer = true
    background.layer?.cornerRadius = radius
    background.layer?.masksToBounds = true
    content.frame = background.bounds
    background.addSubview(content)
    return background
}

/// Places a window of `size` next to `point` (screen coordinates), inside the visible part of its screen.
private func frame(of size: NSSize, near point: NSPoint, gap: CGFloat, preferAbove: Bool) -> NSRect {
    let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
    let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: size)
    let x = min(max(point.x - 12, visible.minX + 8), visible.maxX - 8 - size.width)
    let above = point.y + gap
    let below = point.y - gap - size.height
    var y = preferAbove ? above : below
    if y + size.height > visible.maxY - 4 { y = below }
    if y < visible.minY + 4 { y = min(above, visible.maxY - 4 - size.height) }
    return NSRect(x: x, y: y, width: size.width, height: size.height)
}

// MARK: - The small button next to a fresh selection

/// The view takes the first click although Tools is inactive, so one click is enough.
private final class BubbleButton: NSView {
    var onPress: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onPress?() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

@MainActor
final class TranslateBubble {
    private static let size = NSSize(width: 34, height: 28)
    private let panel = OverlayPanel(size: TranslateBubble.size)
    private var hideTimer: Timer?
    var onPress: (() -> Void)?

    init() {
        let button = BubbleButton(frame: NSRect(origin: .zero, size: Self.size))
        let icon = NSImageView(image: NSImage(systemSymbolName: "translate", accessibilityDescription: "Перевести")!)
        icon.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        icon.contentTintColor = .labelColor
        icon.frame = button.bounds.insetBy(dx: 7, dy: 4)
        icon.autoresizingMask = [.width, .height]
        button.addSubview(icon)
        button.toolTip = "Перевести выделенный текст"
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel("Перевести")
        button.onPress = { [weak self] in self?.onPress?() }
        panel.contentView = glass(around: button, radius: 8)
    }

    var isVisible: Bool { panel.isVisible }

    func show(near point: NSPoint) {
        panel.setFrame(frame(of: Self.size, near: point, gap: 10, preferAbove: true), display: true)
        panel.orderFrontRegardless()
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.hide() }
        }
    }

    func hide() {
        hideTimer?.invalidate()
        hideTimer = nil
        panel.orderOut(nil)
    }

    /// Whether a click at this screen point lands on the button.
    func contains(_ point: NSPoint) -> Bool { panel.isVisible && panel.frame.contains(point) }
}

// MARK: - The card with the translation

@MainActor
final class PopupModel: ObservableObject {
    enum State { case loading, done(TranslationResult), failed(TranslationFailure) }
    @Published var state: State = .loading
    @Published var copied = false
    var sourceText = ""
    var providerTitle = ""
}

@MainActor
final class TranslationPopup {
    let model = PopupModel()
    private let panel: OverlayPanel
    private let hosting: NSHostingController<TranslationCard>
    private var anchor = NSPoint.zero
    private var outsideClicks: Any?
    private var keys: Any?
    private var sizeObservation: NSKeyValueObservation?

    init() {
        panel = OverlayPanel(size: NSSize(width: 380, height: 120))
        panel.acceptsKey = true
        hosting = NSHostingController(rootView: TranslationCard(model: model, close: {}))
        hosting.rootView = TranslationCard(model: model, close: { [weak self] in self?.hide() })
        hosting.sizingOptions = [.preferredContentSize]
        panel.contentView = glass(around: hosting.view, radius: 12)
        sizeObservation = hosting.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.layout() }
        }
    }

    var isVisible: Bool { panel.isVisible }

    func show(near point: NSPoint) {
        anchor = point
        model.copied = false
        layout()
        if !panel.isVisible {
            panel.orderFrontRegardless()
            outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                Task { @MainActor in self?.hide() }
            }
            keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.panel else { return event }
                if event.keyCode == 53 { self.hide(); return nil }
                return event
            }
        }
        panel.makeKey()
    }

    func hide() {
        guard panel.isVisible else { return }
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        if let keys { NSEvent.removeMonitor(keys) }
        outsideClicks = nil
        keys = nil
        panel.orderOut(nil)
    }

    private func layout() {
        var size = hosting.preferredContentSize
        if size.width < 1 || size.height < 1 { size = hosting.view.fittingSize }
        panel.setFrame(frame(of: size, near: anchor, gap: 14, preferAbove: true), display: true)
        panel.invalidateShadow()
    }
}

struct TranslationCard: View {
    @ObservedObject var model: PopupModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "translate").foregroundStyle(.secondary)
                if case .done(let result) = model.state {
                    Text(LanguageNames.pair(result)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                Text(model.providerTitle).font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Закрыть (Esc)")
            }
            content
            if case .done(let result) = model.state {
                HStack {
                    Button(model.copied ? "Скопировано" : "Скопировать") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.text, forType: .string)
                        model.copied = true
                    }
                    Spacer()
                    googleLink()
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 380)
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Перевожу…").foregroundStyle(.secondary)
            }
        case .done(let result):
            if result.text.count > 600 {
                ScrollView { translated(result.text) }.frame(height: 300)
            } else {
                translated(result.text)
            }
        case .failed(let failure):
            Text(failure.localizedDescription).fixedSize(horizontal: false, vertical: true)
            HStack {
                if failure == .accessibilityDenied {
                    Button("Открыть настройки") {
                        SelectionReader.requestTrust()
                        SelectionReader.openAccessibilitySettings()
                        close()
                    }
                }
                if failure.needsLanguageSettings {
                    Button("Открыть настройки языков") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
                Spacer()
                if !model.sourceText.isEmpty { googleLink() }
            }
            .controlSize(.small)
        }
    }

    private func translated(_ text: String) -> some View {
        Text(text)
            .font(.body)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func googleLink() -> some View {
        Button("Открыть в Google") {
            if let url = TranslationService.webURL(for: model.sourceText) {
                NSWorkspace.shared.open(url)
            }
            close()
        }
        .buttonStyle(.link)
    }
}
