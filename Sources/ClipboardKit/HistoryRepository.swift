import Foundation
import CryptoKit

public struct HistoryEntry: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case text, image }
    public let id: UUID
    public let kind: Kind
    public var createdAt: Date
    public var source: String
    /// Bundle identifier of the app the clip came from, used to show its icon.
    public var sourceBundleID: String?
    /// Pinned entries stay at the top of the list and are never evicted by the limits.
    public var pinned: Bool
    public let text: String?
    public let imageFile: String?
    /// Styled version of `text`, stored as RTF next to the manifest.
    public var richTextFile: String?
    public let width: Int?
    public let height: Int?
    public var byteCount: Int
    public let fingerprint: String

    public init(id: UUID, kind: Kind, createdAt: Date, source: String, sourceBundleID: String? = nil,
                pinned: Bool = false, text: String?, imageFile: String?, richTextFile: String? = nil,
                width: Int?, height: Int?, byteCount: Int, fingerprint: String) {
        self.id = id
        self.kind = kind
        self.createdAt = createdAt
        self.source = source
        self.sourceBundleID = sourceBundleID
        self.pinned = pinned
        self.text = text
        self.imageFile = imageFile
        self.richTextFile = richTextFile
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.fingerprint = fingerprint
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, createdAt, source, sourceBundleID, pinned, text, imageFile, richTextFile
        case width, height, byteCount, fingerprint
    }

    /// Fields added after 0.1.0 decode with defaults so an older manifest stays readable.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(Kind.self, forKey: .kind)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        source = try container.decode(String.self, forKey: .source)
        sourceBundleID = try container.decodeIfPresent(String.self, forKey: .sourceBundleID)
        pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        text = try container.decodeIfPresent(String.self, forKey: .text)
        imageFile = try container.decodeIfPresent(String.self, forKey: .imageFile)
        richTextFile = try container.decodeIfPresent(String.self, forKey: .richTextFile)
        width = try container.decodeIfPresent(Int.self, forKey: .width)
        height = try container.decodeIfPresent(Int.self, forKey: .height)
        byteCount = try container.decode(Int.self, forKey: .byteCount)
        fingerprint = try container.decode(String.self, forKey: .fingerprint)
    }

    public var title: String {
        if let text { return String(text.prefix(180)).replacingOccurrences(of: "\n", with: " ") }
        return "Изображение · \(width ?? 0) × \(height ?? 0)"
    }

    /// Lowercased haystack for search. Long clips are truncated: matching further
    /// than this costs more than it helps when the list is filtered on every keystroke.
    public var searchKey: String {
        ((text.map { String($0.prefix(4_096)) } ?? title) + " " + source).lowercased()
    }
}

public enum HistoryError: LocalizedError {
    case tooLarge, invalidImage, unavailable
    public var errorDescription: String? {
        switch self {
        case .tooLarge: return "Запись слишком большая. Лимит: 1 МиБ для текста и 40 МиБ для картинки."
        case .invalidImage: return "Не удалось прочитать изображение, либо оно больше 60 мегапикселей."
        case .unavailable: return "Сохранённое изображение больше недоступно."
        }
    }
}

/// All disk work and image encoding are serialized off the UI thread.
public actor HistoryRepository {
    public static let schemaVersion = 2
    public static let maxRichTextBytes = 4 * 1_024 * 1_024

    public nonisolated let directory: URL
    private let maxEntries: Int
    private let maxBytes: Int
    private var entries: [HistoryEntry] = []
    private var loaded = false
    private let fileManager = FileManager.default

    public init(directory: URL, maxEntries: Int = 500, maxBytes: Int = 512 * 1_024 * 1_024) {
        self.directory = directory
        self.maxEntries = max(1, maxEntries)
        self.maxBytes = max(1, maxBytes)
    }

    public nonisolated func imageURL(for entry: HistoryEntry) -> URL? {
        payloadURL(name: entry.imageFile, id: entry.id, folder: "Images", extension: "png")
    }

    public nonisolated func richTextURL(for entry: HistoryEntry) -> URL? {
        payloadURL(name: entry.richTextFile, id: entry.id, folder: "Rich", extension: "rtf")
    }

    private nonisolated func payloadURL(name: String?, id: UUID, folder: String, extension ext: String) -> URL? {
        guard let name, name == "\(id.uuidString).\(ext)" else { return nil }
        return directory.appendingPathComponent(folder, isDirectory: true).appendingPathComponent(name)
    }

    public func load() throws -> [HistoryEntry] {
        guard !loaded else { return entries }
        for folder in ["Images", "Rich"] {
            try fileManager.createDirectory(at: directory.appendingPathComponent(folder), withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        }
        let manifest = directory.appendingPathComponent("history.json")
        if fileManager.fileExists(atPath: manifest.path) {
            // Never overwrite an unreadable manifest with an empty history.
            entries = try Self.decode(Data(contentsOf: manifest))
        }
        entries = entries.compactMap { entry in
            var entry = entry
            // A lost RTF sidecar degrades the entry to plain text instead of dropping it.
            if let url = richTextURL(for: entry), !fileManager.fileExists(atPath: url.path) { entry.richTextFile = nil }
            guard entry.kind == .text || imageURL(for: entry).map({ fileManager.fileExists(atPath: $0.path) }) == true else { return nil }
            return entry
        }
        loaded = true
        return entries
    }

    @discardableResult
    public func add(_ content: ClipboardContent, source: String, bundleID: String? = nil,
                    now: Date = Date()) throws -> [HistoryEntry] {
        _ = try load()
        let id = UUID()
        let entry: HistoryEntry
        var imageData: Data?
        var richData: Data?
        switch content {
        case .text(let text), .richText(let text, _):
            let data = Data(text.utf8)
            guard data.count <= min(1_024 * 1_024, maxBytes) else { throw HistoryError.tooLarge }
            guard !text.isEmpty else { return entries }
            // Oversized styling is dropped; the plain text is worth keeping on its own.
            if case .richText(_, let rtf) = content, !rtf.isEmpty, rtf.count <= Self.maxRichTextBytes { richData = rtf }
            entry = HistoryEntry(id: id, kind: .text, createdAt: now, source: source, sourceBundleID: bundleID,
                                 text: text, imageFile: nil,
                                 richTextFile: richData == nil ? nil : "\(id.uuidString).rtf",
                                 width: nil, height: nil, byteCount: data.count + (richData?.count ?? 0),
                                 fingerprint: Self.hash(data, kind: "text"))
        case .image(let data):
            let image = try ImageCodec.png(from: data)
            guard image.data.count <= maxBytes else { throw HistoryError.tooLarge }
            imageData = image.data
            entry = HistoryEntry(id: id, kind: .image, createdAt: now, source: source, sourceBundleID: bundleID,
                                 text: nil, imageFile: "\(id.uuidString).png", width: image.width, height: image.height,
                                 byteCount: image.data.count, fingerprint: Self.hash(image.data, kind: "image"))
        }
        var next = entries
        var written: [URL] = []
        if let existingIndex = next.firstIndex(where: { $0.fingerprint == entry.fingerprint }) {
            var existing = next.remove(at: existingIndex)
            existing.createdAt = now
            existing.source = source
            existing.sourceBundleID = bundleID
            // The same text copied again from an app that offers styling upgrades the stored entry.
            if let richData, existing.richTextFile == nil {
                existing.richTextFile = "\(existing.id.uuidString).rtf"
                if let url = richTextURL(for: existing) {
                    try write(richData, to: url)
                    written.append(url)
                    existing.byteCount += richData.count
                }
            }
            next.insert(existing, at: 0)
        } else {
            for (data, url) in [(imageData, imageURL(for: entry)), (richData, richTextURL(for: entry))] {
                guard let data, let url else { continue }
                do { try write(data, to: url) }
                catch {
                    written.forEach { try? fileManager.removeItem(at: $0) }
                    throw error
                }
                written.append(url)
            }
            next.insert(entry, at: 0)
        }
        var total = next.reduce(0) { $0 + $1.byteCount }
        // Pinned clips are a shelf, not history: they are never evicted and they do not
        // spend the entry budget, so a full shelf can't stop new clips from being recorded.
        while next.filter({ !$0.pinned }).count > maxEntries || total > maxBytes {
            guard let index = next.lastIndex(where: { !$0.pinned }) else { break }
            total -= next.remove(at: index).byteCount
        }
        do { try commit(next) }
        catch {
            written.forEach { try? fileManager.removeItem(at: $0) }
            throw error
        }
        return entries
    }

    /// Restoring an existing clip updates recency without rewriting payloads or changing its identity.
    public func moveToFront(_ id: UUID, now: Date = Date()) throws -> [HistoryEntry] {
        _ = try load()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return entries }
        var next = entries
        var entry = next.remove(at: index)
        entry.createdAt = now
        next.insert(entry, at: 0)
        try commit(next)
        return entries
    }

    public func setPinned(_ id: UUID, _ pinned: Bool) throws -> [HistoryEntry] {
        _ = try load()
        guard let index = entries.firstIndex(where: { $0.id == id }), entries[index].pinned != pinned else { return entries }
        var next = entries
        next[index].pinned = pinned
        try commit(next)
        return entries
    }

    public func remove(_ id: UUID) throws -> [HistoryEntry] {
        _ = try load()
        try commit(entries.filter { $0.id != id })
        return entries
    }

    /// Also the recovery path for a manifest that no longer decodes, so a broken
    /// file can be reset from inside the app instead of only from the Finder.
    public func clear() throws -> [HistoryEntry] {
        if !loaded { entries = (try? load()) ?? [] }
        try commit([])
        loaded = true
        return entries
    }

    public func imageData(for entry: HistoryEntry) throws -> Data {
        guard let url = imageURL(for: entry), fileManager.fileExists(atPath: url.path) else { throw HistoryError.unavailable }
        return try Data(contentsOf: url)
    }

    public func richTextData(for entry: HistoryEntry) -> Data? {
        guard let url = richTextURL(for: entry) else { return nil }
        return try? Data(contentsOf: url)
    }

    private func write(_ data: Data, to url: URL) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func commit(_ next: [HistoryEntry]) throws {
        let data = try JSONEncoder().encode(Manifest(entries: next))
        let manifest = directory.appendingPathComponent("history.json")
        try data.write(to: manifest, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifest.path)
        let retained = Set(next.map(\.id))
        let removed = entries.filter { !retained.contains($0.id) }
        entries = next
        for entry in removed {
            for url in [imageURL(for: entry), richTextURL(for: entry)] {
                if let url { try? fileManager.removeItem(at: url) }
            }
        }
    }

    private static func decode(_ data: Data) throws -> [HistoryEntry] {
        let decoder = JSONDecoder()
        if let manifest = try? decoder.decode(Manifest.self, from: data) { return manifest.entries }
        // 0.1.0 wrote a bare array without a version wrapper.
        return try decoder.decode([Lenient<HistoryEntry>].self, from: data).compactMap(\.value)
    }

    private static func hash(_ data: Data, kind: String) -> String {
        kind + ":" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// One unreadable record must not cost the user the rest of the history.
private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

private struct Manifest: Codable {
    var version: Int
    var entries: [HistoryEntry]

    init(entries: [HistoryEntry]) {
        version = HistoryRepository.schemaVersion
        self.entries = entries
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        entries = try container.decode([Lenient<HistoryEntry>].self, forKey: .entries).compactMap(\.value)
    }
}
