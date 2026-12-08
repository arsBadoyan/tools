import AppKit
import Carbon
import SwiftUI

/// Clipboard history and screenshot-to-clipboard.
@MainActor
final class ClipboardModule: NSObject, ToolModule {
    let id = "clipboard"
    let title = "Буфер"
    let symbol = "paperclip"

    private let model = HistoryModel()
    private var hotKeyIDs: [UInt32] = []
    private let capture = ScreenCaptureController()
    private weak var shell: MenuBarShell?
    private var localKeys: Any?

    func start(shell: MenuBarShell) {
        self.shell = shell
        model.onCopy = { [weak self] in self?.shell?.hide(restoreFocus: true) }
        capture.onCapture = { [weak self] image in self?.model.saveScreenshot(image) }
        capture.onText = { [weak self] text in self?.model.saveRecognizedText(text) }
        capture.onError = { [weak self] message in self?.model.error = message; self?.showHistory() }
        var conflicts: [String] = []
        let shortcuts: [(Int, String, () -> Void)] = [
            (kVK_ANSI_V, "⌘⇧V", { [weak self] in self?.toggleHistory() }),
            (kVK_ANSI_2, "⌘⇧2", { [weak self] in self?.takeScreenshot() })
        ]
        for (key, label, action) in shortcuts {
            if let id = HotKeyCenter.shared.register(key: key, modifiers: cmdKey | shiftKey, action: action) {
                hotKeyIDs.append(id)
            } else {
                conflicts.append(label)
            }
        }
        if !conflicts.isEmpty {
            model.error = "Не удалось включить \(conflicts.joined(separator: ", ")). Возможно, сочетание занято другим приложением. Закройте его и перезапустите Tools. Команды доступны через иконку в меню."
        }
        // Esc is handled by the shell for every page.
        localKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let shell = self.shell, shell.isShowing(page: self.id),
                  event.window === shell.window else { return event }
            let entries = self.model.filteredEntries
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
                let numberCodes: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
                if let index = numberCodes.firstIndex(of: event.keyCode), index < entries.count {
                    self.model.copy(entries[index]); return nil
                }
            }
            if event.keyCode == 125 || event.keyCode == 126, !entries.isEmpty {
                let current = entries.firstIndex { $0.id == self.model.selection }
                let index = event.keyCode == 125 ? min(entries.count - 1, (current ?? -1) + 1) : max(0, (current ?? entries.count) - 1)
                self.model.selection = entries[index].id
                return nil
            }
            // Leave text editing and selected text copying to the native field editor.
            let editingText = event.window?.firstResponder is NSTextView
            if event.keyCode == 36 || (!editingText && event.keyCode == 8 && event.modifierFlags.contains(.command)),
               let entry = self.model.selectedEntry ?? entries.first {
                self.model.copy(entry)
                return nil
            }
            return event
        }
        model.start()
        if !UserDefaults.standard.bool(forKey: "hasLaunched") {
            showHistory()
            UserDefaults.standard.set(true, forKey: "hasLaunched")
        }
    }

    func stop() {
        model.stop()
        capture.finish()
        hotKeyIDs.forEach { HotKeyCenter.shared.unregister($0) }
        hotKeyIDs.removeAll()
        if let localKeys { NSEvent.removeMonitor(localKeys) }
    }

    func willShow() {
        model.search = ""
        model.filter = .all
        model.selection = nil
    }

    func makePage() -> AnyView {
        AnyView(HistoryView(model: model, takeScreenshot: { [weak self] in self?.takeScreenshot() }))
    }

    func makeSettings() -> AnyView? { AnyView(ClipboardSettings(model: model)) }

    func quickMenuItems() -> [NSMenuItem] {
        [("Открыть историю  ⌘⇧V", #selector(showHistory)),
         ("Сделать скриншот  ⌘⇧2", #selector(takeScreenshot)),
         (model.monitoring ? "Приостановить историю" : "Возобновить историю", #selector(toggleMonitoring))]
            .map { title, action in
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                return item
            }
    }

    @objc private func toggleMonitoring() { model.monitoring.toggle() }

    private func toggleHistory() {
        guard let shell else { return }
        if shell.isShowing(page: id) { shell.hide(restoreFocus: true) } else { showHistory() }
    }

    @objc func showHistory() { shell?.show(page: id) }

    @objc func takeScreenshot() {
        // Freeze what is on screen without closing the history or activating a
        // previously used app: either action can dismiss another app's popovers.
        capture.begin()
    }
}

private struct ClipboardSettings: View {
    @ObservedObject var model: HistoryModel
    @State private var confirmClear = false
    var body: some View {
        Toggle("Записывать историю", isOn: $model.monitoring)
        LabeledContent("История и поиск", value: "⌘⇧V")
        LabeledContent("Скриншот области", value: "⌘⇧2")
        LabeledContent("Распознать текст (в режиме скриншота)", value: "⌘⇧C")
        HStack {
            Button("Открыть папку истории") { NSWorkspace.shared.open(model.repository.directory) }
            Spacer()
            Button("Очистить историю…", role: .destructive) { confirmClear = true }
        }
        .alert("Очистить всю историю?", isPresented: $confirmClear) {
            Button("Отмена", role: .cancel) { }
            Button("Очистить", role: .destructive) { model.clear() }
        } message: { Text("Сохранённые тексты и картинки будут удалены с этого Mac, включая закреплённые.") }
    }
}
