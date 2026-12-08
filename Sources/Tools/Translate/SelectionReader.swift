import AppKit
import ApplicationServices
import Carbon

/// Set while a module temporarily uses the general pasteboard on the user's behalf,
/// so the clipboard history does not record those changes.
@MainActor
enum PasteboardBorrow {
    static private(set) var isActive = false
    /// The change count after the original contents were put back.
    static private(set) var restoredChangeCount: Int?

    static func begin() { isActive = true }

    static func end(changeCount: Int?) {
        if let changeCount { restoredChangeCount = changeCount }
        isActive = false
    }
}

/// What Accessibility says about the selection in the frontmost app.
enum SelectionProbe: Equatable {
    case text(String)
    /// The app answered: there is no selected text.
    case none
    /// The app does not expose its focus or selection (some Electron apps, games, terminals).
    case unknown
}

/// Reads the selected text in other apps. Needs the Accessibility permission.
@MainActor
enum SelectionReader {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that leads to Privacy & Security → Accessibility.
    static func requestTrust() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The focused element of the frontmost app; nil when the app does not expose it.
    private static func focusedElement() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.3)
        // Electron apps build their accessibility tree only when asked to; other apps ignore this.
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.3)
        return element
    }

    /// Asks the frontmost app for its selected text without touching the pasteboard.
    static func probe() -> SelectionProbe {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return .none }
        guard let element = focusedElement() else { return .unknown }
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &value) {
        case .success:
            guard let text = value as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .none }
            return .text(text)
        case .attributeUnsupported, .noValue:
            return .none
        default:
            return .unknown
        }
    }

    /// ⌘C first: the app's own copy keeps paragraphs, list markers and emoji codes, while the
    /// Accessibility text of web apps such as Slack has them flattened. Accessibility is the fallback.
    static func selectedText(fallback: String? = nil) async -> String? {
        if let copied = await copySelection() { return copied }
        if let fallback { return normalized(fallback) }
        if case .text(let text) = probe() { return normalized(text) }
        return nil
    }

    /// Accessibility text uses Unicode line and paragraph separators and U+FFFC for inline images.
    static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n\n")
            .replacingOccurrences(of: "\u{FFFC}", with: "")
    }

    /// Sends ⌘C to the frontmost app, reads the copied text and restores what was on the pasteboard.
    static func copySelection() async -> String? {
        guard isTrusted else { return nil }
        // Keys still held from a shortcut (⌃⌥T) would turn ⌘C into another command.
        for _ in 0..<30 where !NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
        }

        let board = NSPasteboard.general
        let saved = snapshot(board)
        let before = board.changeCount
        PasteboardBorrow.begin()
        postCommandC()

        var copied: String?
        for _ in 0..<25 {
            try? await Task.sleep(for: .milliseconds(20))
            if board.changeCount != before {
                // Give the app a moment to finish writing all of its types.
                try? await Task.sleep(for: .milliseconds(30))
                copied = board.string(forType: .string)
                break
            }
        }

        guard board.changeCount != before else {
            PasteboardBorrow.end(changeCount: nil)
            return nil
        }
        board.clearContents()
        if !saved.isEmpty { board.writeObjects(saved) }
        PasteboardBorrow.end(changeCount: board.changeCount)

        guard let copied, !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return copied
    }

    private static func snapshot(_ board: NSPasteboard) -> [NSPasteboardItem] {
        (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
    }

    private static func postCommandC() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let key = CGKeyCode(kVK_ANSI_C)
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: keyDown)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
        }
    }
}
