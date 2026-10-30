import XCTest
import AppKit
import ClipboardKit

/// Pinning, styled text and manifest compatibility.
final class StorageTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ToolsStorage-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    // MARK: - Pinning

    func testPinnedEntrySurvivesEvictionAndOutlivesNewerClips() async throws {
        let store = HistoryRepository(directory: directory, maxEntries: 2)
        let created = try await store.add(.text("шаблон"), source: "Editor")
        let pinned = try XCTUnwrap(created.first)
        _ = try await store.setPinned(pinned.id, true)
        for text in ["a", "b", "c"] { _ = try await store.add(.text(text), source: "Editor") }
        let entries = try await store.load()
        XCTAssertEqual(entries.compactMap(\.text), ["c", "b", "шаблон"])
        XCTAssertTrue(try XCTUnwrap(entries.last).pinned)
        let reloaded = try await HistoryRepository(directory: directory).load()
        XCTAssertEqual(reloaded.filter(\.pinned).compactMap(\.text), ["шаблон"])
    }

    func testEvictionStopsRatherThanDroppingPinnedEntries() async throws {
        let store = HistoryRepository(directory: directory, maxEntries: 1)
        let created = try await store.add(.text("один"), source: "Editor")
        let first = try XCTUnwrap(created.first)
        _ = try await store.setPinned(first.id, true)
        let added = try await store.add(.text("два"), source: "Editor")
        let second = try XCTUnwrap(added.first)
        _ = try await store.setPinned(second.id, true)
        let entries = try await store.add(.text("три"), source: "Editor")
        // Two pins plus one live clip, even though the limit is one entry: a full
        // shelf must not stop the history from recording anything new.
        XCTAssertEqual(entries.filter(\.pinned).count, 2)
        XCTAssertEqual(entries.compactMap(\.text), ["три", "два", "один"])
    }

    func testUnpinningLetsTheLimitEvictAgain() async throws {
        let store = HistoryRepository(directory: directory, maxEntries: 2)
        let created = try await store.add(.text("старое"), source: "Editor")
        let first = try XCTUnwrap(created.first)
        _ = try await store.setPinned(first.id, true)
        _ = try await store.add(.text("a"), source: "Editor")
        _ = try await store.setPinned(first.id, false)
        let entries = try await store.add(.text("b"), source: "Editor")
        XCTAssertEqual(entries.compactMap(\.text), ["b", "a"])
    }

    // MARK: - Styled text

    func testStyledTextIsStoredNextToPlainTextAndDeduplicatesWithIt() async throws {
        let store = HistoryRepository(directory: directory)
        let rtf = try styled("Привет 👋")
        let created = try await store.add(.richText("Привет 👋", rtf), source: "Pages")
        let entry = try XCTUnwrap(created.first)
        let url = try XCTUnwrap(store.richTextURL(for: entry))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let stored = await store.richTextData(for: entry)
        XCTAssertEqual(stored, rtf)
        XCTAssertEqual(entry.byteCount, Data("Привет 👋".utf8).count + rtf.count)
        // The same characters copied without styling stay one entry.
        let again = try await store.add(.text("Привет 👋"), source: "Terminal")
        XCTAssertEqual(again.count, 1)
        XCTAssertEqual(again.first?.id, entry.id)
        XCTAssertNotNil(again.first?.richTextFile)
    }

    func testPlainEntryGainsStylingWhenTheSameTextIsCopiedFromAStyledSource() async throws {
        let store = HistoryRepository(directory: directory)
        let created = try await store.add(.text("отчёт"), source: "Terminal")
        let plain = try XCTUnwrap(created.first)
        XCTAssertNil(plain.richTextFile)
        let rtf = try styled("отчёт")
        let restyled = try await store.add(.richText("отчёт", rtf), source: "Pages")
        let upgraded = try XCTUnwrap(restyled.first)
        XCTAssertEqual(upgraded.id, plain.id)
        let stored = await store.richTextData(for: upgraded)
        XCTAssertEqual(stored, rtf)
        XCTAssertEqual(upgraded.byteCount, plain.byteCount + rtf.count)
    }

    func testOversizedStylingIsDroppedButThePlainTextIsKept() async throws {
        let store = HistoryRepository(directory: directory)
        let huge = Data(repeating: 0x20, count: HistoryRepository.maxRichTextBytes + 1)
        let created = try await store.add(.richText("текст", huge), source: "Pages")
        let entry = try XCTUnwrap(created.first)
        XCTAssertEqual(entry.text, "текст")
        XCTAssertNil(entry.richTextFile)
    }

    func testLostStyledSidecarDegradesTheEntryInsteadOfDroppingIt() async throws {
        let store = HistoryRepository(directory: directory)
        let created = try await store.add(.richText("текст", try styled("текст")), source: "Pages")
        let entry = try XCTUnwrap(created.first)
        try FileManager.default.removeItem(at: try XCTUnwrap(store.richTextURL(for: entry)))
        let reloaded = try await HistoryRepository(directory: directory).load()
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded.first?.text, "текст")
        XCTAssertNil(reloaded.first?.richTextFile)
    }

    func testDeletingAnEntryAlsoDeletesItsStyledSidecar() async throws {
        let store = HistoryRepository(directory: directory)
        let created = try await store.add(.richText("текст", try styled("текст")), source: "Pages")
        let entry = try XCTUnwrap(created.first)
        let url = try XCTUnwrap(store.richTextURL(for: entry))
        _ = try await store.remove(entry.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - Manifest compatibility

    func testManifestWrittenBeforePinningStillLoads() async throws {
        let id = UUID()
        let legacy = """
        {"version":2,"entries":[{"id":"\(id.uuidString)","kind":"text","createdAt":760000000,"source":"Editor",\
        "text":"старое","byteCount":12,"fingerprint":"text:abc"}]}
        """
        try Data(legacy.utf8).write(to: manifest)
        let entries = try await HistoryRepository(directory: directory).load()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.id, id)
        XCTAssertFalse(try XCTUnwrap(entries.first).pinned)
        XCTAssertNil(entries.first?.sourceBundleID)
    }

    func testWritingUpgradesTheManifestToTheVersionedFormat() async throws {
        let store = HistoryRepository(directory: directory)
        _ = try await store.add(.text("новое"), source: "Editor")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
        XCTAssertEqual(json?["version"] as? Int, HistoryRepository.schemaVersion)
        XCTAssertEqual((json?["entries"] as? [Any])?.count, 1)
    }

    func testOneUnreadableRecordDoesNotCostTheUserTheRest() async throws {
        let store = HistoryRepository(directory: directory)
        _ = try await store.add(.text("первая"), source: "Editor")
        _ = try await store.add(.text("вторая"), source: "Editor")
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest))
        var json = try XCTUnwrap(raw as? [String: Any])
        var entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
        entries.insert(["id": "not-a-uuid", "kind": "text"], at: 1)
        json["entries"] = entries
        try JSONSerialization.data(withJSONObject: json).write(to: manifest)
        let loaded = try await HistoryRepository(directory: directory).load()
        XCTAssertEqual(loaded.compactMap(\.text), ["вторая", "первая"])
    }

    func testClearRecoversFromAManifestThatNoLongerDecodes() async throws {
        try Data("corrupt".utf8).write(to: manifest)
        let store = HistoryRepository(directory: directory)
        // add() still refuses, so a readable history is never silently replaced…
        do { _ = try await store.add(.text("новое"), source: "Editor"); XCTFail("add must refuse") }
        catch { }
        // …but the user can reset from inside the app instead of the Finder.
        let cleared = try await store.clear()
        XCTAssertTrue(cleared.isEmpty)
        let entries = try await store.add(.text("новое"), source: "Editor")
        XCTAssertEqual(entries.compactMap(\.text), ["новое"])
    }

    // MARK: - Helpers

    private var manifest: URL { directory.appendingPathComponent("history.json") }

    private func styled(_ text: String) throws -> Data {
        let attributed = NSAttributedString(string: text, attributes: [
            .font: NSFont.boldSystemFont(ofSize: 14),
            .foregroundColor: NSColor.systemRed
        ])
        return try XCTUnwrap(attributed.rtf(from: NSRange(location: 0, length: attributed.length)))
    }
}
