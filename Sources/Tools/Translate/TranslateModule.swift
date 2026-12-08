import AppKit
import Carbon
import SwiftUI

@MainActor
final class TranslateSettings: ObservableObject {
    @Published var provider: TranslationProvider {
        didSet { UserDefaults.standard.set(provider.rawValue, forKey: "translateProvider") }
    }
    @Published var showBubble: Bool {
        didSet { UserDefaults.standard.set(showBubble, forKey: "translateBubble") }
    }
    /// Off by default: a click opens Google Translate in the browser instead of the card.
    @Published var inlineTranslation: Bool {
        didSet { UserDefaults.standard.set(inlineTranslation, forKey: "translateInline") }
    }
    @Published var deepLKey: String
    @Published var trusted = SelectionReader.isTrusted

    init() {
        let stored = UserDefaults.standard.string(forKey: "translateProvider").flatMap(TranslationProvider.init)
        provider = stored.flatMap { $0.isAvailable ? $0 : nil } ?? .defaultProvider
        showBubble = UserDefaults.standard.object(forKey: "translateBubble") as? Bool ?? true
        inlineTranslation = UserDefaults.standard.bool(forKey: "translateInline")
        deepLKey = DeepLKeyStore.load() ?? ""
    }

    /// The provider that will actually run: Apple falls back to Google on older macOS.
    var effectiveProvider: TranslationProvider { provider.isAvailable ? provider : .google }
}

/// Translate the selected text in any app: a button appears next to a fresh mouse selection,
/// ⌃⌥T acts on the selection at once. Both open Google Translate in the browser, or show the
/// translation in a card when that is turned on. The page translates typed or pasted text.
@MainActor
final class TranslateModule: ToolModule {
    let id = "translate"
    let title = "Перевод"
    let symbol = "translate"
    static let shortcutLabel = "⌃⌥T"

    private let settings = TranslateSettings()
    private let pageModel = PopupModel()
    private let bubble = TranslateBubble()
    private let popup = TranslationPopup()
    private var hotKeyID: UInt32?
    private var monitors: [Any] = []
    private var trustTimer: Timer?
    private var mouseDownPoint = NSPoint.zero
    private var lastMouseDown = Date.distantPast
    /// Global mouse-up events carry an unreliable clickCount (0 after a drag, 1 after a double click),
    /// so clicks are counted here from the presses.
    private var clickCount = 0
    private var bubbleText: String?
    private var bubblePoint = NSPoint.zero
    private var pendingCheck: Task<Void, Never>?
    private var translation: Task<Void, Never>?

    func start(shell: MenuBarShell) {
        hotKeyID = HotKeyCenter.shared.register(key: kVK_ANSI_T, modifiers: controlKey | optionKey) { [weak self] in
            self?.translateSelection()
        }
        bubble.onPress = { [weak self] in self?.bubblePressed() }
        if !settings.trusted, !UserDefaults.standard.bool(forKey: "translateAskedAccessibility") {
            UserDefaults.standard.set(true, forKey: "translateAskedAccessibility")
            SelectionReader.requestTrust()
        }
        refreshTrust()
    }

    func stop() {
        if let hotKeyID { HotKeyCenter.shared.unregister(hotKeyID) }
        stopWatching()
        trustTimer?.invalidate()
    }

    func willShow() { settings.trusted = SelectionReader.isTrusted }

    func makePage() -> AnyView {
        AnyView(TranslatePage(settings: settings, model: pageModel, translate: { [weak self] text in
            self?.translateOnPage(text)
        }))
    }

    func makeSettings() -> AnyView? { AnyView(TranslateSettingsView(settings: settings)) }

    func quickMenuItems() -> [NSMenuItem] {
        let item = NSMenuItem(title: settings.showBubble ? "Скрывать кнопку перевода" : "Показывать кнопку перевода",
                              action: #selector(toggleBubble), keyEquivalent: "")
        item.target = self
        return [item]
    }

    @objc private func toggleBubble() { settings.showBubble.toggle() }

    // MARK: Accessibility

    /// The watcher needs the Accessibility permission; until it is granted, check every couple of seconds.
    private func refreshTrust() {
        settings.trusted = SelectionReader.isTrusted
        if settings.trusted {
            trustTimer?.invalidate()
            trustTimer = nil
            startWatching()
        } else if trustTimer == nil {
            trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshTrust() }
            }
        }
    }

    // MARK: Watching mouse selections

    private func startWatching() {
        guard monitors.isEmpty else { return }
        let add: (NSEvent.EventTypeMask, @escaping (NSEvent) -> Void) -> Void = { [weak self] mask, handler in
            if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler) {
                self?.monitors.append(monitor)
            }
        }
        add(.leftMouseDown) { [weak self] _ in
            Task { @MainActor in self?.mouseDown() }
        }
        add(.leftMouseUp) { [weak self] _ in
            Task { @MainActor in self?.mouseUp() }
        }
        add(.keyDown) { [weak self] event in
            let selects = Self.selectsText(event)
            Task { @MainActor in self?.keyDown(selectsText: selects) }
        }
        add([.rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.dismissBubble() }
        }
        // A trackpad sends zero-length scroll events (phase "may begin", "cancelled") on every touch,
        // including tap-to-click; only real scrolling hides the button.
        add(.scrollWheel) { [weak self] event in
            guard event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 else { return }
            Task { @MainActor in self?.dismissBubble() }
        }
    }

    private func stopWatching() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        dismissBubble()
    }

    private func mouseDown() {
        let point = NSEvent.mouseLocation
        let now = Date()
        let samePlace = hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y) < 5
        clickCount = samePlace && now.timeIntervalSince(lastMouseDown) < NSEvent.doubleClickInterval ? clickCount + 1 : 1
        lastMouseDown = now
        mouseDownPoint = point
        dismissBubble()
    }

    /// A drag or a double/triple click may have selected text. Ask the app a moment later,
    /// once it has updated its selection.
    private func mouseUp() {
        guard settings.showBubble else { return }
        let clickCount = self.clickCount
        let point = NSEvent.mouseLocation
        let dragged = hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y) > 6
        guard dragged || clickCount >= 2 else { return }
        pendingCheck?.cancel()
        pendingCheck = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled else { return }
            switch SelectionReader.probe() {
            case .text(let text):
                self.offerBubble(text: text, at: point)
            case .unknown:
                // The app hides its selection from Accessibility; the button will fall back to ⌘C.
                self.offerBubble(text: nil, at: point)
            case .none:
                break
            }
        }
    }

    /// ⌘A and Shift with a movement key (arrows, Home, End, Page Up/Down, with or without ⌥ or ⌘).
    nonisolated static func selectsText(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == .command, event.keyCode == UInt16(kVK_ANSI_A) { return true }
        let movement: Set<Int> = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
                                  kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown]
        return flags.contains(.shift) && !flags.contains(.control) && movement.contains(Int(event.keyCode))
    }

    /// Any key hides the button. A selecting key asks the app once the keys have been still for a moment,
    /// so holding ⇧→ does not flash the button on every character. Typing never shows it, even when
    /// an app selects text by itself (autocompletion in an address bar).
    private func keyDown(selectsText: Bool) {
        dismissBubble()
        guard selectsText, settings.showBubble else { return }
        pendingCheck = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            let probe = SelectionReader.probe()
            if case .none = probe { return }
            let point = NSEvent.mouseLocation
            if case .text(let text) = probe { self.offerBubble(text: text, at: point) }
            else { self.offerBubble(text: nil, at: point) }
        }
    }

    private func offerBubble(text: String?, at point: NSPoint) {
        bubbleText = text
        bubblePoint = point
        bubble.show(near: point)
    }

    private func dismissBubble() {
        pendingCheck?.cancel()
        bubble.hide()
    }

    private func bubblePressed() {
        bubble.hide()
        let point = bubblePoint
        let fallback = bubbleText
        Task { [weak self] in
            let text = await SelectionReader.selectedText(fallback: fallback)
            self?.run(text, at: point)
        }
    }

    // MARK: Translating

    private func translateSelection() {
        dismissBubble()
        let point = NSEvent.mouseLocation
        guard SelectionReader.isTrusted else {
            show(failure: .accessibilityDenied, at: point)
            return
        }
        Task { [weak self] in
            let text = await SelectionReader.selectedText()
            self?.run(text, at: point)
        }
    }

    private func run(_ text: String?, at point: NSPoint) {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            show(failure: .nothingSelected, at: point)
            return
        }
        guard settings.inlineTranslation else {
            if let url = TranslationService.webURL(for: text) { NSWorkspace.shared.open(url) }
            return
        }
        let model = popup.model
        model.sourceText = text
        model.providerTitle = settings.effectiveProvider.title
        model.state = .loading
        popup.show(near: point)
        translate(text, into: model)
    }

    private func show(failure: TranslationFailure, at point: NSPoint) {
        popup.model.sourceText = ""
        popup.model.providerTitle = ""
        popup.model.state = .failed(failure)
        popup.show(near: point)
    }

    private func translateOnPage(_ text: String) {
        pageModel.sourceText = text
        pageModel.providerTitle = settings.effectiveProvider.title
        pageModel.copied = false
        pageModel.state = .loading
        translate(text, into: pageModel)
    }

    private func translate(_ text: String, into model: PopupModel) {
        translation?.cancel()
        let provider = settings.effectiveProvider
        let key = settings.deepLKey
        translation = Task {
            let state: PopupModel.State
            do {
                state = .done(try await TranslationService.translate(text, provider: provider, deepLKey: key))
            } catch let failure as TranslationFailure {
                state = .failed(failure)
            } catch {
                state = .failed(.service(error.localizedDescription))
            }
            guard !Task.isCancelled else { return }
            if case .failed(let failure) = state { translateLog.error("failed: \(failure.localizedDescription, privacy: .public)") }
            model.state = state
        }
    }
}

// MARK: - Page

private struct TranslatePage: View {
    @ObservedObject var settings: TranslateSettings
    @ObservedObject var model: PopupModel
    let translate: (String) -> Void
    @State private var input = ""
    @State private var translated = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !settings.trusted { AccessibilityBanner() }
            TextEditor(text: $input)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
                .frame(height: 110)
                .overlay(alignment: .topLeading) {
                    if input.isEmpty {
                        Text("Текст для перевода").foregroundStyle(.tertiary).padding(.horizontal, 11).padding(.vertical, 6)
                            .allowsHitTesting(false)
                    }
                }
            HStack {
                Button("Вставить") {
                    if let text = NSPasteboard.general.string(forType: .string) { input = text; run() }
                }
                Spacer()
                Text(settings.effectiveProvider.title).font(.caption).foregroundStyle(.secondary)
                Button("Перевести", action: run)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if translated { result }
            Divider()
            Text("В любом приложении выделите текст и нажмите на кнопку рядом с ним или \(TranslateModule.shortcutLabel). Русский текст переводится на английский, остальные языки на русский.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 420)
    }

    private func run() {
        translated = true
        translate(input)
    }

    @ViewBuilder private var result: some View {
        switch model.state {
        case .loading:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Перевожу…").foregroundStyle(.secondary) }
        case .done(let result):
            VStack(alignment: .leading, spacing: 8) {
                Text(LanguageNames.pair(result)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ScrollView {
                    Text(result.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
                .fixedSize(horizontal: false, vertical: true)
                Button(model.copied ? "Скопировано" : "Скопировать") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result.text, forType: .string)
                    model.copied = true
                }
                .controlSize(.small)
            }
        case .failed(let failure):
            Text(failure.localizedDescription).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct AccessibilityBanner: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Нет доступа к выделенному тексту", systemImage: "exclamationmark.triangle").font(.callout.weight(.semibold))
            Text("Чтобы переводить выделение в других приложениях, включите Tools в разделе «Конфиденциальность и безопасность → Универсальный доступ».")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Открыть настройки") {
                SelectionReader.requestTrust()
                SelectionReader.openAccessibilitySettings()
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(.yellow.opacity(0.15)))
    }
}

// MARK: - Settings

private struct TranslateSettingsView: View {
    @ObservedObject var settings: TranslateSettings

    var body: some View {
        Picker("По клику и \(TranslateModule.shortcutLabel)", selection: $settings.inlineTranslation) {
            Text("Открыть Google Переводчик").tag(false)
            Text("Показать перевод рядом с текстом").tag(true)
        }
        if !settings.inlineTranslation {
            Text("Русский текст открывается как русский → английский, остальное как определение языка → русский. Сайт берет до 5000 символов.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Picker("Переводчик для карточки и страницы", selection: $settings.provider) {
            ForEach(TranslationProvider.allCases) { provider in
                Text(provider.title).tag(provider).disabled(!provider.isAvailable)
            }
        }
        if settings.provider == .google {
            Text("Неофициальный бесплатный доступ без ключа. Текст уходит в Google, при частых запросах возможны ограничения.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if settings.provider == .apple {
            Text("Перевод на этом Mac, текст никуда не отправляется. Языки скачиваются в Системных настройках → Язык и регион → Языки перевода.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if settings.provider == .deepl {
            SecureField("Ключ API DeepL", text: $settings.deepLKey)
                .onSubmit { DeepLKeyStore.save(settings.deepLKey) }
                .onChange(of: settings.deepLKey) { _, key in DeepLKeyStore.save(key) }
            Text("Бесплатный план: 500 000 символов в месяц, ключ на deepl.com/pro-api. Хранится в связке ключей.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Toggle("Кнопка перевода после выделения мышью", isOn: $settings.showBubble)
        LabeledContent("Перевести выделение", value: TranslateModule.shortcutLabel)
        LabeledContent("Универсальный доступ") {
            if settings.trusted {
                Text("Разрешён").foregroundStyle(.secondary)
            } else {
                Button("Разрешить…") {
                    SelectionReader.requestTrust()
                    SelectionReader.openAccessibilitySettings()
                }
            }
        }
    }
}
