import XCTest
import AppKit
import ClipboardKit

final class ClipboardKitTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ToolsTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func testHistorySurvivesRestartAndDeduplicatesWithoutChangingIdentity() async throws {
        let store = HistoryRepository(directory: directory)
        let initial = try await store.add(.text("Привет 👋\nsecond line"), source: "Editor")
        _ = try await store.add(.text("second"), source: "Browser")
        let duplicate = try await store.add(.text("Привет 👋\nsecond line"), source: "Terminal")
        XCTAssertEqual(duplicate.count, 2)
        XCTAssertEqual(duplicate.first?.id, initial.first?.id)
        XCTAssertEqual(duplicate.first?.source, "Terminal")
        let reloaded = try await HistoryRepository(directory: directory).load()
        XCTAssertEqual(reloaded, duplicate)
    }

    func testImageRoundTripAndEvictionRemoveOnlyExpiredImage() async throws {
        let store = HistoryRepository(directory: directory, maxEntries: 2)
        let png = try fixturePNG()
        let initial = try await store.add(.image(png), source: "Screenshot")
        let entry = try XCTUnwrap(initial.first)
        let imageURL = try XCTUnwrap(store.imageURL(for: entry))
        XCTAssertEqual(entry.width, 80)
        XCTAssertEqual(entry.height, 60)
        let stored = try await store.imageData(for: entry)
        XCTAssertNotNil(NSImage(data: stored))
        _ = try await store.add(.text("one"), source: "Editor")
        XCTAssertTrue(FileManager.default.fileExists(atPath: imageURL.path))
        let last = try await store.add(.text("two"), source: "Editor")
        XCTAssertEqual(last.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageURL.path))
    }

    func testByteLimitAndOversizedItemDoNotDestroyExistingHistory() async throws {
        let store = HistoryRepository(directory: directory, maxBytes: 8)
        _ = try await store.add(.text("aaaa"), source: "Test")
        _ = try await store.add(.text("bbbb"), source: "Test")
        let entries = try await store.add(.text("ccc"), source: "Test")
        XCTAssertEqual(entries.compactMap(\.text), ["ccc", "bbbb"])
        do {
            _ = try await store.add(.text("123456789"), source: "Test")
            XCTFail("Oversized entries must be rejected")
        } catch HistoryError.tooLarge { }
        let remaining = try await store.load()
        XCTAssertEqual(remaining, entries)
    }

    func testClearPersistsAndDeletesImage() async throws {
        let store = HistoryRepository(directory: directory)
        let entries = try await store.add(.image(fixturePNG()), source: "Test")
        let url = try XCTUnwrap(store.imageURL(for: XCTUnwrap(entries.first)))
        _ = try await store.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let reloaded = try await HistoryRepository(directory: directory).load()
        XCTAssertTrue(reloaded.isEmpty)
    }

    func testCorruptManifestIsNotSilentlyOverwritten() async throws {
        let manifest = directory.appendingPathComponent("history.json")
        let data = Data("corrupt".utf8)
        try data.write(to: manifest)
        let store = HistoryRepository(directory: directory)
        do { _ = try await store.add(.text("new"), source: "Test"); XCTFail("Must fail") }
        catch { XCTAssertEqual(try Data(contentsOf: manifest), data) }
    }

    func testCropCoordinatesConvertRetinaAndTopBottomCorrectly() throws {
        let view = CGSize(width: 100, height: 80)
        let image = CGSize(width: 200, height: 160)
        XCTAssertEqual(CropGeometry.pixelRect(selection: CGRect(x: 10, y: 50, width: 20, height: 15), viewSize: view, imageSize: image),
                       CGRect(x: 20, y: 30, width: 40, height: 30))
        XCTAssertEqual(CropGeometry.pixelRect(selection: CGRect(x: -5, y: -5, width: 15, height: 15), viewSize: view, imageSize: image),
                       CGRect(x: 0, y: 140, width: 20, height: 20))
        XCTAssertNil(CropGeometry.pixelRect(selection: CGRect(x: 110, y: 90, width: 5, height: 5), viewSize: view, imageSize: image))
        XCTAssertNil(CropGeometry.pixelRect(selection: .zero, viewSize: view, imageSize: image))
    }

    func testCropPixelsAreFromSelectedCornerNotFlipped() throws {
        let data = try fixturePNG()
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // The source's top half is blue; choose the top-left region in AppKit points.
        let rect = try XCTUnwrap(CropGeometry.pixelRect(selection: CGRect(x: 0, y: 20, width: 10, height: 10),
                                                       viewSize: CGSize(width: 40, height: 30),
                                                       imageSize: CGSize(width: 80, height: 60)))
        let crop = try XCTUnwrap(image.cropping(to: rect))
        XCTAssertEqual(crop.width, 20)
        XCTAssertEqual(crop.height, 20)
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertGreaterThan(bytes[2], 240)
        XCTAssertLessThan(bytes[0], 10)
    }

    @MainActor func testPasteboardTextImagesAndSensitiveMarkers() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Тест", forType: .string)
        guard case .text("Тест")? = ClipboardReader.read(board).first else { return XCTFail("Text missing") }
        for marker in ClipboardReader.ignoredTypes {
            board.clearContents()
            board.setString("secret", forType: .string)
            board.setString("1", forType: marker)
            XCTAssertTrue(ClipboardReader.read(board).isEmpty, marker.rawValue)
        }
        board.clearContents()
        let item = NSPasteboardItem()
        item.setData(try fixturePNG(), forType: .png)
        item.setString("fallback text", forType: .string)
        board.writeObjects([item])
        guard case .image(let data)? = ClipboardReader.read(board).first else { return XCTFail("Image should win over fallback text") }
        XCTAssertNotNil(NSImage(data: data))
    }

    @MainActor func testFileURLsAreNotRecordedAsText() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("file:///tmp/example.png", forType: .fileURL)
        item.setString("/tmp/example.png", forType: .string)
        board.writeObjects([item])
        XCTAssertTrue(ClipboardReader.read(board).isEmpty)
    }

    private func fixturePNG() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 30))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 30, width: 80, height: 30))
        return try ImageCodec.png(from: XCTUnwrap(context.makeImage()))
    }
}
