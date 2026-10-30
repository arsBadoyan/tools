import XCTest
import AppKit
@testable import Tools

final class SelectionTests: XCTestCase {
    @MainActor func testSelectionCanBeMovedResizedAndCopiedUsingCommandC() throws {
        _ = NSApplication.shared
        let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let image = try XCTUnwrap(context.makeImage())
        let window = CaptureWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 150),
                                   styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = SelectionView(image: image, frame: CGRect(x: 0, y: 0, width: 200, height: 150))
        window.contentView = view
        var copied: CGImage?
        view.onCopy = { copied = $0 }
        try drag(view, from: CGPoint(x: 20, y: 30), to: CGPoint(x: 120, y: 100))
        _ = view.performKeyEquivalent(with: try key(code: 8, characters: "c", flags: .command))
        XCTAssertEqual(copied?.width, 200)
        XCTAssertEqual(copied?.height, 140)

        // A fresh selection arms the rectangle tool, so go back to plain selection first.
        view.keyDown(with: try key(code: 9, characters: "v"))

        // Move the rectangle by grabbing its interior; dimensions must stay unchanged.
        try drag(view, from: CGPoint(x: 70, y: 60), to: CGPoint(x: 85, y: 70))
        _ = view.performKeyEquivalent(with: try key(code: 8, characters: "c", flags: .command))
        XCTAssertEqual(copied?.width, 200)
        XCTAssertEqual(copied?.height, 140)

        // Resize the top-right corner from (135, 110) to (155, 130).
        try drag(view, from: CGPoint(x: 135, y: 110), to: CGPoint(x: 155, y: 130))
        _ = view.performKeyEquivalent(with: try key(code: 8, characters: "c", flags: .command))
        XCTAssertEqual(copied?.width, 240)
        XCTAssertEqual(copied?.height, 180)
    }

    @MainActor func testSelectAllAndEscapeAreHandledByTheOverlay() throws {
        _ = NSApplication.shared
        let context = try XCTUnwrap(CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let view = SelectionView(image: try XCTUnwrap(context.makeImage()), frame: CGRect(x: 0, y: 0, width: 100, height: 50))
        var copied: CGImage?
        var cancelled = false
        view.onCopy = { copied = $0 }
        view.onCancel = { cancelled = true }
        XCTAssertTrue(view.performKeyEquivalent(with: try key(code: 0, characters: "a", flags: .command)))
        XCTAssertTrue(view.performKeyEquivalent(with: try key(code: 8, characters: "c", flags: .command)))
        XCTAssertEqual(copied?.width, 200)
        XCTAssertEqual(copied?.height, 100)
        view.keyDown(with: try key(code: 53, characters: "\u{1b}"))
        XCTAssertTrue(cancelled)
    }

    @MainActor func testClickingAWindowPicksItWhileADragStillSelectsAFreeArea() throws {
        _ = NSApplication.shared
        let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let view = SelectionView(image: try XCTUnwrap(context.makeImage()),
                                 frame: CGRect(x: 0, y: 0, width: 200, height: 150))
        var copied: CGImage?
        view.onCopy = { copied = $0 }
        view.windowRects = [CGRect(x: 60, y: 30, width: 40, height: 30), CGRect(x: 40, y: 20, width: 80, height: 60),
                            CGRect(x: 140, y: 100, width: 50, height: 40)]

        // A click without a drag takes the frontmost window under the pointer.
        try click(view, at: CGPoint(x: 70, y: 40))
        _ = view.performKeyEquivalent(with: try key(code: 8, characters: "c", flags: .command))
        XCTAssertEqual(copied?.width, 80, "клик должен взять переднее окно 40×30")
        XCTAssertEqual(copied?.height, 60)

        // A click outside every window leaves the overlay without a selection.
        view.clearSelection()
        copied = nil
        try click(view, at: CGPoint(x: 180, y: 140))
        _ = view.performKeyEquivalent(with: try key(code: 8, characters: "c", flags: .command))
        XCTAssertNil(copied, "без выделения копировать нечего")

        // A click far outside an existing selection restarts it instead of grabbing the
        // window underneath, because no hover preview offered that window.
        try drag(view, from: CGPoint(x: 40, y: 20), to: CGPoint(x: 120, y: 80))
        view.keyDown(with: try key(code: 9, characters: "v"))
        try click(view, at: CGPoint(x: 160, y: 120))
        copied = nil
        _ = view.performKeyEquivalent(with: try key(code: 8, characters: "c", flags: .command))
        XCTAssertNil(copied, "клик после выделения не должен молча брать окно")

        // Dragging still produces a free-form selection of exactly the dragged area.
        try drag(view, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 110, y: 80))
        _ = view.performKeyEquivalent(with: try key(code: 8, characters: "c", flags: .command))
        XCTAssertEqual(copied?.width, 200)
        XCTAssertEqual(copied?.height, 140)
    }

    @MainActor private func click(_ view: SelectionView, at point: CGPoint) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                            windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown))
        view.mouseUp(with: try event(.leftMouseUp))
    }

    @MainActor private func drag(_ view: SelectionView, from: CGPoint, to: CGPoint) throws {
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                            windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, from))
        view.mouseDragged(with: try event(.leftMouseDragged, to))
        view.mouseUp(with: try event(.leftMouseUp, to))
    }

    private func key(code: UInt16, characters: String, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: 0, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
}
