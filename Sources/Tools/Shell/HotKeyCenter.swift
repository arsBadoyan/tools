import AppKit
import Carbon

/// Global shortcuts shared by all modules: one Carbon handler, one registry.
/// RegisterEventHotKey does not need Accessibility or Input Monitoring permission.
@MainActor
final class HotKeyCenter {
    static let shared = HotKeyCenter()
    private static let signature: OSType = 0x544F4F4C // "TOOL"
    private var handler: EventHandlerRef?
    private var actions: [UInt32: () -> Void] = [:]
    private var references: [UInt32: EventHotKeyRef] = [:]
    private var nextID: UInt32 = 1

    /// `modifiers` are Carbon flags (cmdKey, shiftKey, optionKey, controlKey).
    /// Returns nil when another app already owns the combination.
    func register(key: Int, modifiers: Int, action: @escaping () -> Void) -> UInt32? {
        installHandler()
        let id = nextID
        nextID += 1
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(key), UInt32(modifiers),
                                         EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), 0, &reference)
        guard status == noErr, let reference else { return nil }
        references[id] = reference
        actions[id] = action
        return id
    }

    func unregister(_ id: UInt32) {
        if let reference = references.removeValue(forKey: id) { UnregisterEventHotKey(reference) }
        actions[id] = nil
    }

    private func fire(_ id: UInt32) { actions[id]?() }

    private func installHandler() {
        guard handler == nil else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.signature == HotKeyCenter.signature else { return OSStatus(eventNotHandledErr) }
            let keyID = id.id
            Task { @MainActor in HotKeyCenter.shared.fire(keyID) }
            return noErr
        }, 1, &type, nil, &handler)
    }
}
