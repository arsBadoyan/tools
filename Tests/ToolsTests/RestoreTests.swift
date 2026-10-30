import XCTest
import AppKit
import ClipboardKit
@testable import Tools

final class RestoreTests: XCTestCase {
    private var directory: URL!
    private var board: NSPasteboard!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ToolsRestore-\(UUID())")
        board = NSPasteboard.withUniqueName()
    }
    override func tearDownWithError() throws {
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: directory)
    }

    @MainActor func testClickRestoreCopiesTextAndImageAndPersistsRecency() async throws {
        let model = HistoryModel(directory: directory, pasteboard: board)
        model.entries = try await model.repository.add(.text("Старый текст 👋"), source: "Editor")
        let text = try XCTUnwrap(model.entries.first)
        let png = try imagePNG()
        model.entries = try await model.repository.add(.image(png), source: "Screenshot")
        let image = try XCTUnwrap(model.entries.first)
        model.entries = try await model.repository.add(.text("Самая новая запись"), source: "Browser")
        var copied = 0
        model.onCopy = { copied += 1 }

        await model.restore(text)
        XCTAssertNil(model.error)
        XCTAssertEqual(board.string(forType: .string), text.text)
        XCTAssertEqual(model.entries.first?.id, text.id)
        XCTAssertEqual(model.entries.count, 3)
        XCTAssertEqual(copied, 1, "The popover should close after successful copying")

        await model.restore(image)
        let storedPNG = try await model.repository.imageData(for: image)
        XCTAssertEqual(board.data(forType: .png), storedPNG)
        XCTAssertEqual(model.entries.first?.id, image.id)
        XCTAssertEqual(model.entries.count, 3)
        XCTAssertEqual(copied, 2)
        XCTAssertFalse(model.copying)
        // Our monitor must not create another entry from the restored pasteboard.
        XCTAssertTrue(ClipboardReader.read(board).isEmpty)
        let reloaded = try await HistoryRepository(directory: directory).load()
        XCTAssertEqual(reloaded.map(\.id), model.entries.map(\.id))

        // Copying the image again from an external app also promotes the same entry.
        _ = try await model.repository.add(.text("Ещё текст"), source: "Editor")
        let duplicated = try await model.repository.add(.image(png), source: "Preview")
        XCTAssertEqual(duplicated.first?.id, image.id)
        XCTAssertEqual(duplicated.count, 4)
        XCTAssertEqual(duplicated.filter { $0.id == image.id }.count, 1)
    }

    @MainActor func testRestoringStyledTextOffersRtfBeforePlainText() async throws {
        let model = HistoryModel(directory: directory, pasteboard: board)
        let rtf = try styled("Отчёт за неделю")
        model.entries = try await model.repository.add(.richText("Отчёт за неделю", rtf), source: "Pages")
        let entry = try XCTUnwrap(model.entries.first)

        await model.restore(entry)
        XCTAssertNil(model.error)
        XCTAssertEqual(board.data(forType: .rtf), rtf, "форматирование не восстановлено")
        XCTAssertEqual(board.string(forType: .string), "Отчёт за неделю")
        let types = try XCTUnwrap(board.types)
        XCTAssertLessThan(try XCTUnwrap(types.firstIndex(of: .rtf)),
                          try XCTUnwrap(types.firstIndex(of: .string)),
                          "приложения, умеющие RTF, должны получать его первым")
        XCTAssertTrue(ClipboardReader.read(board).isEmpty, "своя же вставка не должна попасть в историю")
    }

    @MainActor func testStyledTextCopiedFromAnAppIsCapturedWithItsFormatting() throws {
        let rtf = try styled("Стилизованное")
        let item = NSPasteboardItem()
        item.setData(rtf, forType: .rtf)
        item.setString("Стилизованное", forType: .string)
        board.writeObjects([item])
        guard case .richText(let plain, let captured)? = ClipboardReader.read(board).first else {
            return XCTFail("RTF не распознан")
        }
        XCTAssertEqual(plain, "Стилизованное")
        XCTAssertEqual(captured, rtf)
    }

    @MainActor func testPinnedClipsLeadTheVisibleOrderAndKeepTheirDigitShortcuts() async throws {
        let model = HistoryModel(directory: directory, pasteboard: board)
        model.entries = try await model.repository.add(.text("первая"), source: "Editor")
        let oldest = try XCTUnwrap(model.entries.first)
        model.entries = try await model.repository.add(.text("вторая"), source: "Editor")
        model.entries = try await model.repository.add(.text("третья"), source: "Editor")
        XCTAssertEqual(model.filteredEntries.compactMap(\.text), ["третья", "вторая", "первая"])

        model.entries = try await model.repository.setPinned(oldest.id, true)
        XCTAssertEqual(model.visiblePinned.compactMap(\.text), ["первая"])
        XCTAssertEqual(model.visibleRecent.compactMap(\.text), ["третья", "вторая"])
        // ⌘0 and the arrow keys read this order, so the pin gets the first digit.
        XCTAssertEqual(model.filteredEntries.compactMap(\.text), ["первая", "третья", "вторая"])

        model.search = "втор"
        XCTAssertTrue(model.visiblePinned.isEmpty)
        XCTAssertEqual(model.visibleRecent.compactMap(\.text), ["вторая"])
        model.search = ""
        model.filter = .image
        XCTAssertTrue(model.filteredEntries.isEmpty, "закреплённый текст не должен переживать фильтр по типу")
    }

    @MainActor func testSearchAlsoMatchesTheSourceApplication() async throws {
        let model = HistoryModel(directory: directory, pasteboard: board)
        model.entries = try await model.repository.add(.text("ничего общего"), source: "Xcode")
        model.entries = try await model.repository.add(.text("другое"), source: "Safari")
        model.search = "xcod"
        XCTAssertEqual(model.filteredEntries.compactMap(\.text), ["ничего общего"])
    }

    @MainActor func testWhatIsOnThePasteboardAtLaunchEntersTheHistory() async throws {
        board.clearContents()
        board.setString("скопировано до запуска", forType: .string)
        let model = HistoryModel(directory: directory, pasteboard: board)
        model.entries = try await model.repository.load()
        XCTAssertTrue(model.entries.isEmpty)

        model.captureCurrentPasteboard()
        try await until { model.entries.count == 1 }
        XCTAssertEqual(model.entries.first?.text, "скопировано до запуска")
        XCTAssertEqual(model.entries.first?.source, "При запуске")

        // Restarting over the same pasteboard must not duplicate the entry.
        let second = HistoryModel(directory: directory, pasteboard: board)
        second.entries = try await second.repository.load()
        second.captureCurrentPasteboard()
        try await until { second.entries.count == 1 }
        XCTAssertEqual(second.entries.map(\.id), model.entries.map(\.id))
    }

    @MainActor func testTextLiftedOffTheScreenIsCopiedAndRecorded() async throws {
        let model = HistoryModel(directory: directory, pasteboard: board)
        model.saveRecognizedText("распознанная строка")
        XCTAssertEqual(board.string(forType: .string), "распознанная строка")
        try await until { model.entries.count == 1 }
        XCTAssertEqual(model.entries.first?.source, "Текст с экрана")
        XCTAssertTrue(ClipboardReader.read(board).isEmpty)
    }

    // MARK: - Helpers

    @MainActor private func until(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("запись так и не появилась в истории")
    }

    private func imagePNG() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0.4, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        return try ImageCodec.png(from: XCTUnwrap(context.makeImage()))
    }

    private func styled(_ text: String) throws -> Data {
        let attributed = NSAttributedString(string: text, attributes: [
            .font: NSFont.boldSystemFont(ofSize: 15),
            .foregroundColor: NSColor.systemBlue
        ])
        return try XCTUnwrap(attributed.rtf(from: NSRange(location: 0, length: attributed.length)))
    }
}
