import AppKit
import Combine
import ClipboardKit

@MainActor
final class HistoryModel: ObservableObject {
    @Published var entries: [HistoryEntry] = [] { didSet { refreshVisible() } }
    @Published var selection: UUID?
    @Published var search = "" { didSet { refreshVisible() } }
    @Published var filter: ContentFilter = .all { didSet { refreshVisible() } }
    @Published var error: String?
    @Published var isLoading = true
    @Published var copying = false
    @Published var pasteboardDenied = false
    @Published var pasteboardNeedsPermission = false
    /// Search and type filter applied once, split into the two sections the list shows.
    @Published private(set) var visiblePinned: [HistoryEntry] = []
    @Published private(set) var visibleRecent: [HistoryEntry] = []
    @Published var monitoring = !UserDefaults.standard.bool(forKey: "monitoringPaused") {
        didSet { UserDefaults.standard.set(!monitoring, forKey: "monitoringPaused") }
    }

    enum ContentFilter: String, CaseIterable {
        case all = "Все", text = "Текст", image = "Фото"
        func accepts(_ entry: HistoryEntry) -> Bool {
            switch self {
            case .all: return true
            case .text: return entry.kind == .text
            case .image: return entry.kind == .image
            }
        }
    }

    let repository: HistoryRepository
    var onCopy: (() -> Void)?
    private var timer: Timer?
    private let pasteboard: NSPasteboard
    private var lastChange: Int
    private var pending: [(ClipboardContent, String, String?)] = []
    private var processing = false

    init(directory: URL? = nil, pasteboard: NSPasteboard = .general) {
        let directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tools", isDirectory: true)
        repository = HistoryRepository(directory: directory)
        self.pasteboard = pasteboard
        lastChange = pasteboard.changeCount
    }

    /// Pinned clips first, then recency — the order the list, ⌘0…⌘9 and the arrows all use.
    var filteredEntries: [HistoryEntry] { visiblePinned + visibleRecent }
    var selectedEntry: HistoryEntry? { filteredEntries.first { $0.id == selection } }

    private func refreshVisible() {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var pinned: [HistoryEntry] = []
        var recent: [HistoryEntry] = []
        for entry in entries {
            guard filter.accepts(entry), query.isEmpty || entry.searchKey.contains(query) else { continue }
            if entry.pinned { pinned.append(entry) } else { recent.append(entry) }
        }
        visiblePinned = pinned
        visibleRecent = recent
    }

    func start() {
        Task { [self] in
            do { entries = try await repository.load() }
            catch { self.error = "Не удалось открыть историю: \(error.localizedDescription). Очистите историю в меню «…» внизу списка, чтобы начать заново." }
            isLoading = false
            captureCurrentPasteboard()
            timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.poll() }
            }
            timer?.tolerance = 0.15
            // The default mode stalls while a menu is open; clipboard polling should not.
            if let timer { RunLoop.main.add(timer, forMode: .common) }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// Whatever is on the pasteboard at launch is real history too — most often it is
    /// the clip the user copied moments before starting or restarting the app.
    func captureCurrentPasteboard() {
        lastChange = pasteboard.changeCount
        guard monitoring else { return }
        for content in ClipboardReader.read(pasteboard) {
            enqueue(content, source: "При запуске", bundleID: nil)
        }
    }

    private func poll() {
        let board = pasteboard
        if #available(macOS 15.4, *) {
            let denied = board.accessBehavior == .alwaysDeny
            let needsPermission = board.accessBehavior == .ask
            if pasteboardDenied != denied { pasteboardDenied = denied }
            if pasteboardNeedsPermission != needsPermission { pasteboardNeedsPermission = needsPermission }
        }
        guard board.changeCount != lastChange else { return }
        // Another module is briefly using the pasteboard (translation reads the selection with ⌘C
        // and then puts the old contents back): neither of those changes is the user's copy.
        guard !PasteboardBorrow.isActive else { return }
        if board.changeCount == PasteboardBorrow.restoredChangeCount {
            lastChange = board.changeCount
            return
        }
        lastChange = board.changeCount
        guard monitoring, !pasteboardDenied else { return }
        let app = NSWorkspace.shared.frontmostApplication
        let source = app?.localizedName ?? "Приложение"
        for content in ClipboardReader.read(board) {
            enqueue(content, source: source, bundleID: app?.bundleIdentifier)
        }
    }

    func enqueue(_ content: ClipboardContent, source: String, bundleID: String?) {
        pending.append((content, source, bundleID))
        guard !processing else { return }
        processing = true
        Task {
            while !pending.isEmpty {
                let (content, source, bundleID) = pending.removeFirst()
                do { entries = try await repository.add(content, source: source, bundleID: bundleID) }
                catch { self.error = error.localizedDescription }
            }
            processing = false
        }
    }

    func copy(_ entry: HistoryEntry) {
        Task { await restore(entry) }
    }

    func restore(_ entry: HistoryEntry) async {
        guard !copying else { return }
        copying = true
        defer { copying = false }
        do {
            let item = NSPasteboardItem()
            if let text = entry.text {
                // RTF is declared first so apps that accept styling prefer it over plain text.
                if let rtf = await repository.richTextData(for: entry) { item.setData(rtf, forType: .rtf) }
                item.setString(text, forType: .string)
            } else {
                item.setData(try await repository.imageData(for: entry), forType: .png)
            }
            item.setString("1", forType: ClipboardReader.ownMarker)
            pasteboard.clearContents()
            guard pasteboard.writeObjects([item]) else { throw HistoryError.unavailable }
            lastChange = pasteboard.changeCount
            entries = try await repository.moveToFront(entry.id)
            selection = entry.id
            onCopy?()
        } catch { self.error = "Не удалось скопировать: \(error.localizedDescription)" }
    }

    func saveScreenshot(_ image: CGImage) {
        Task {
            do {
                let data = try await Task.detached(priority: .userInitiated) { try ImageCodec.png(from: image) }.value
                let item = NSPasteboardItem()
                item.setData(data, forType: .png)
                item.setString("1", forType: ClipboardReader.ownMarker)
                pasteboard.clearContents()
                guard pasteboard.writeObjects([item]) else { throw HistoryError.unavailable }
                lastChange = pasteboard.changeCount
                enqueue(.image(data), source: "Скриншот", bundleID: nil)
            } catch { self.error = "Не удалось сохранить скриншот: \(error.localizedDescription)" }
        }
    }

    /// Text lifted off the screen by OCR enters the history like any other copied text.
    func saveRecognizedText(_ text: String) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("1", forType: ClipboardReader.ownMarker)
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            error = "Не удалось скопировать распознанный текст."
            return
        }
        lastChange = pasteboard.changeCount
        enqueue(.text(text), source: "Текст с экрана", bundleID: nil)
    }

    func togglePin(_ entry: HistoryEntry) {
        Task {
            do { entries = try await repository.setPinned(entry.id, !entry.pinned) }
            catch { self.error = error.localizedDescription }
        }
    }

    func remove(_ entry: HistoryEntry) {
        Task {
            do {
                entries = try await repository.remove(entry.id)
                if selection == entry.id { selection = nil }
            } catch { self.error = error.localizedDescription }
        }
    }

    func clear() {
        pending.removeAll()
        Task {
            do {
                entries = try await repository.clear()
                selection = nil
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}
