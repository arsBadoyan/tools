import XCTest
import AppKit
import CoreText
@testable import ClipboardKit

final class RecognitionAndGeometryTests: XCTestCase {

    // MARK: - Window picking

    func testWindowFrameIsFlippedIntoTheOverlayCoordinatesOfItsOwnScreen() throws {
        // Main display 1440×900; a window 100 points below the global top edge.
        let main = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let rect = try XCTUnwrap(WindowGeometry.viewRect(windowFrame: CGRect(x: 200, y: 100, width: 400, height: 300),
                                                         screenFrame: main, globalTop: 900))
        XCTAssertEqual(rect, CGRect(x: 200, y: 500, width: 400, height: 300))
    }

    func testWindowOnASecondDisplayIsMeasuredFromThatDisplaysCorner() throws {
        // Second display sits to the right of the main one and shares its top edge.
        let second = CGRect(x: 1_440, y: 0, width: 1_000, height: 900)
        let rect = try XCTUnwrap(WindowGeometry.viewRect(windowFrame: CGRect(x: 1_500, y: 50, width: 300, height: 200),
                                                         screenFrame: second, globalTop: 900))
        XCTAssertEqual(rect, CGRect(x: 60, y: 650, width: 300, height: 200))
    }

    func testWindowIsClippedToTheDisplayAndSliversAreIgnored() throws {
        let main = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let clipped = try XCTUnwrap(WindowGeometry.viewRect(windowFrame: CGRect(x: -100, y: 100, width: 400, height: 300),
                                                            screenFrame: main, globalTop: 900))
        XCTAssertEqual(clipped, CGRect(x: 0, y: 500, width: 300, height: 300))
        XCTAssertNil(WindowGeometry.viewRect(windowFrame: CGRect(x: 1_430, y: 100, width: 400, height: 300),
                                             screenFrame: main, globalTop: 900))
        XCTAssertNil(WindowGeometry.viewRect(windowFrame: .zero, screenFrame: main, globalTop: 900))
    }

    func testHitTestPrefersTheFrontmostWindow() {
        let back = CGRect(x: 0, y: 0, width: 500, height: 500)
        let front = CGRect(x: 100, y: 100, width: 200, height: 200)
        XCTAssertEqual(WindowGeometry.hitTest(CGPoint(x: 150, y: 150), in: [front, back]), front)
        XCTAssertEqual(WindowGeometry.hitTest(CGPoint(x: 50, y: 50), in: [front, back]), back)
        XCTAssertNil(WindowGeometry.hitTest(CGPoint(x: 600, y: 600), in: [front, back]))
    }

    // MARK: - OCR

    func testRecognizedFragmentsAreRebuiltIntoLinesInReadingOrder() {
        // Vision reports boxes in a normalised, bottom-left space and in no useful order.
        let observations: [(CGRect, String)] = [
            (CGRect(x: 0.5, y: 0.80, width: 0.2, height: 0.06), "мир"),
            (CGRect(x: 0.1, y: 0.50, width: 0.2, height: 0.06), "вторая"),
            (CGRect(x: 0.1, y: 0.81, width: 0.2, height: 0.06), "Привет"),
            (CGRect(x: 0.4, y: 0.50, width: 0.2, height: 0.06), "строка")
        ]
        XCTAssertEqual(TextRecognizer.assemble(observations), "Привет мир\nвторая строка")
    }

    func testTextIsLiftedOffAScreenshotAndEmptyAreasReportNoText() throws {
        let recognized = try TextRecognizer.recognize(render("HELLO WORLD"), languages: ["en-US"])
        XCTAssertTrue(recognized.uppercased().contains("HELLO"), "распознано: \(recognized)")
        XCTAssertThrowsError(try TextRecognizer.recognize(blank())) { error in
            XCTAssertTrue(error is RecognitionError)
        }
    }

    // MARK: - Helpers

    private func context(width: Int, height: Int) throws -> CGContext {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    private func blank() throws -> CGImage { try XCTUnwrap(context(width: 200, height: 120).makeImage()) }

    private func render(_ text: String) throws -> CGImage {
        let context = try context(width: 600, height: 200)
        let line = AnnotationMetrics.line(text, size: 64, color: CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: 30, y: 70)
        CTLineDraw(line, context)
        return try XCTUnwrap(context.makeImage())
    }
}
