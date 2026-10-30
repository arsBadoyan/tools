import AppKit
import Carbon

/// RegisterEventHotKey does not need Accessibility or Input Monitoring permission.
@MainActor
final class GlobalHotKeys {
    private var references: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    var onHistory: (() -> Void)?
    var onScreenshot: (() -> Void)?

    func register() -> [String] {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr else { return result }
            let manager = Unmanaged<GlobalHotKeys>.fromOpaque(context).takeUnretainedValue()
            let keyID = id.id
            Task { @MainActor in
                if keyID == 1 { manager.onHistory?() }
                else if keyID == 2 { manager.onScreenshot?() }
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)

        var failures: [String] = []
        for (id, key, label) in [(UInt32(1), UInt32(kVK_ANSI_V), "⌘⇧V"), (2, UInt32(kVK_ANSI_2), "⌘⇧2")] {
            var reference: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: 0x434C4950, id: id)
            let status = RegisterEventHotKey(key, UInt32(cmdKey | shiftKey), hotKeyID,
                                            GetApplicationEventTarget(), 0, &reference)
            if status == noErr, let reference { references.append(reference) }
            else { failures.append(label) }
        }
        return failures
    }

    func unregister() {
        references.forEach { UnregisterEventHotKey($0) }
        references.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}
