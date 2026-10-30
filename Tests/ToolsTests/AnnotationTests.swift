import XCTest
import AppKit
import ClipboardKit
@testable import Tools

final class AnnotationTests: XCTestCase {
    /// Every case renders through this crop: view 200×150, image 400×300, output 200×140.
    private let viewSize = CGSize(width: 200, height: 150)
    private let selection = CGRect(x: 20, y: 30, width: 100, height: 70)

    func testRectangleIsAnOutlineAndUsesRetinaCoordinatesInCrop() throws {
        let image = try blankImage()
        let mark = ScreenAnnotation(shape: .rectangle(CGRect(x: 30, y: 40, width: 50, height: 40)),
                                    color: .init(red: 1, green: 0, blue: 0), width: 4)
        let output = try XCTUnwrap(AnnotationRenderer.composite(
            image: image, viewSize: viewSize, selection: selection, annotations: [mark]))
        XCTAssertEqual(output.width, 200)
        XCTAssertEqual(output.height, 140)
        let edge = try pixel(output, x: 20, y: 80)
        XCTAssertGreaterThan(edge.redComponent, 0.95)
        XCTAssertLessThan(edge.greenComponent, 0.05)
        // The middle of the rectangle remains the original white screenshot.
        let interior = try pixel(output, x: 60, y: 80)
        XCTAssertGreaterThan(interior.greenComponent, 0.95)
        let thickEdge = try pixel(output, x: 23, y: 80)
        XCTAssertLessThan(thickEdge.greenComponent, 0.1)
        let outsideStroke = try pixel(output, x: 26, y: 80)
        XCTAssertGreaterThan(outsideStroke.greenComponent, 0.95)
        // Toolbar / selection handles aren't part of the exported image.
        XCTAssertGreaterThan(try pixel(output, x: 0, y: 0).redComponent, 0.95)
    }

    func testPencilIsClippedToCropWithoutChangingItsSize() throws {
        let mark = ScreenAnnotation(shape: .pen([CGPoint(x: -100, y: 65), CGPoint(x: 300, y: 65)]),
                                    color: .init(red: 0, green: 0, blue: 1), width: 3)
        let output = try XCTUnwrap(AnnotationRenderer.composite(
            image: blankImage(), viewSize: viewSize, selection: selection, annotations: [mark]))
        XCTAssertEqual(output.width, 200)
        XCTAssertEqual(output.height, 140)
        for x in [0, 100, 199] {
            let color = try pixel(output, x: x, y: 70)
            XCTAssertGreaterThan(color.blueComponent, 0.95)
            XCTAssertLessThan(color.redComponent, 0.05)
        }
    }

    func testArrowHasAFilledHeadWiderThanItsShaft() throws {
        let arrow = ScreenAnnotation(shape: .arrow(from: CGPoint(x: 30, y: 50), to: CGPoint(x: 100, y: 50)),
                                     color: .init(red: 1, green: 0, blue: 0), width: 6)
        let output = try XCTUnwrap(AnnotationRenderer.composite(
            image: blankImage(), viewSize: viewSize, selection: selection, annotations: [arrow]))
        XCTAssertGreaterThan(try color(output, at: CGPoint(x: 97, y: 50)).redComponent, 0.9, "нет наконечника у острия")
        XCTAssertGreaterThan(try color(output, at: CGPoint(x: 60, y: 50)).redComponent, 0.9, "нет древка")
        // 10 points off the axis: inside the head, outside the 6 pt shaft.
        XCTAssertGreaterThan(try color(output, at: CGPoint(x: 75, y: 60)).redComponent, 0.9, "наконечник не расширяется")
        XCTAssertGreaterThan(try color(output, at: CGPoint(x: 60, y: 60)).greenComponent, 0.9, "древко слишком широкое")
    }

    func testBlurDestroysThePixelsUnderneathInsteadOfCoveringThem() throws {
        let blur = ScreenAnnotation(shape: .blur(CGRect(x: 30, y: 40, width: 60, height: 50)),
                                    color: .red, width: 6)
        let output = try XCTUnwrap(AnnotationRenderer.composite(
            image: try stripedImage(), viewSize: viewSize, selection: selection, annotations: [blur]))
        // Inside: the crisp stripes have been averaged away and cannot be read back.
        let inside = try pixel(output, x: 80, y: 70).redComponent
        XCTAssertGreaterThan(inside, 0.15, "область осталась чёрной, а не усреднённой")
        XCTAssertLessThan(inside, 0.85, "область осталась белой, а не усреднённой")
        // Outside: untouched, still a pure stripe.
        let outside = try pixel(output, x: 8, y: 70).redComponent
        XCTAssertTrue(outside < 0.05 || outside > 0.95, "размытие вышло за свои границы: \(outside)")
    }

    func testNumberedBadgeIsFilledWithTheChosenColor() throws {
        let step = ScreenAnnotation(shape: .step(1, at: CGPoint(x: 60, y: 60)),
                                    color: .init(red: 0, green: 0, blue: 1), width: 6)
        let output = try XCTUnwrap(AnnotationRenderer.composite(
            image: blankImage(), viewSize: viewSize, selection: selection, annotations: [step]))
        // 12 points from the centre: inside the 18.6 pt badge, clear of the digit.
        XCTAssertGreaterThan(try color(output, at: CGPoint(x: 72, y: 60)).blueComponent, 0.9)
        XCTAssertLessThan(try color(output, at: CGPoint(x: 72, y: 60)).redComponent, 0.1)
        // Well outside the badge the screenshot is untouched.
        XCTAssertGreaterThan(try color(output, at: CGPoint(x: 95, y: 60)).redComponent, 0.9)
    }

    func testTextIsDrawnAtItsOriginAndAnEmptyStringDrawsNothing() throws {
        let text = ScreenAnnotation(shape: .text("Aa", at: CGPoint(x: 55, y: 50)),
                                    color: .init(red: 0, green: 0, blue: 1), width: 6)
        let drawn = try XCTUnwrap(AnnotationRenderer.composite(
            image: blankImage(), viewSize: viewSize, selection: selection, annotations: [text]))
        XCTAssertGreaterThan(try marked(drawn, from: CGPoint(x: 55, y: 50), to: CGPoint(x: 100, y: 78)), 40,
                             "текст не отрисован")
        XCTAssertEqual(try marked(drawn, from: CGPoint(x: 25, y: 85), to: CGPoint(x: 50, y: 95)), 0,
                       "текст вышел за пределы своей строки")
        let empty = ScreenAnnotation(shape: .text("", at: CGPoint(x: 55, y: 50)), color: .red, width: 6)
        let blank = try XCTUnwrap(AnnotationRenderer.composite(
            image: blankImage(), viewSize: viewSize, selection: selection, annotations: [empty]))
        XCTAssertEqual(try marked(blank, from: CGPoint(x: 25, y: 35), to: CGPoint(x: 115, y: 95)), 0)
    }

    @MainActor func testToolbarDrawingCopyUndoAndRedo() throws {
        _ = NSApplication.shared
        let window = CaptureWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 150),
                                   styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = SelectionView(image: try blankImage(), frame: CGRect(x: 0, y: 0, width: 200, height: 150))
        window.contentView = view
        var copied: CGImage?
        view.onCopy = { copied = $0 }
        try drag(view, from: CGPoint(x: 20, y: 30), to: CGPoint(x: 120, y: 100))
        let toolbar = try XCTUnwrap(view.subviews.compactMap { $0 as? AnnotationToolbar }.first)
        XCTAssertFalse(toolbar.isHidden)
        let pen = try XCTUnwrap(button(in: toolbar, tooltipPrefix: "Карандаш"))
        pen.performClick(nil)
        view.annotationColor = .init(red: 0, green: 0, blue: 1)
        view.annotationWidth = 6
        try drag(view, from: CGPoint(x: 30, y: 65), to: CGPoint(x: 100, y: 65))
        _ = view.performKeyEquivalent(with: try key(KeyCode.c, "c"))
        XCTAssertLessThan(try pixel(XCTUnwrap(copied), x: 80, y: 70).redComponent, 0.05)
        _ = view.performKeyEquivalent(with: try key(KeyCode.z, "z"))
        _ = view.performKeyEquivalent(with: try key(KeyCode.c, "c"))
        XCTAssertGreaterThan(try pixel(XCTUnwrap(copied), x: 80, y: 70).redComponent, 0.95)
        _ = view.performKeyEquivalent(with: try key(KeyCode.z, "z", flags: [.command, .shift]))
        _ = view.performKeyEquivalent(with: try key(KeyCode.c, "c"))
        XCTAssertLessThan(try pixel(XCTUnwrap(copied), x: 80, y: 70).redComponent, 0.05)
    }

    @MainActor func testFreshSelectionArmsTheRectangleTool() throws {
        _ = NSApplication.shared
        let window = CaptureWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 150),
                                   styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = SelectionView(image: try blankImage(), frame: CGRect(x: 0, y: 0, width: 200, height: 150))
        window.contentView = view
        var copied: CGImage?
        view.onCopy = { copied = $0 }
        try drag(view, from: CGPoint(x: 20, y: 30), to: CGPoint(x: 120, y: 100))
        let toolbar = try XCTUnwrap(view.subviews.compactMap { $0 as? AnnotationToolbar }.first)
        let rectangle = try XCTUnwrap(button(in: toolbar, tooltipPrefix: "Прямоугольный контур"))
        XCTAssertEqual(rectangle.accessibilityValue() as? String, "Выбран", "прямоугольник не подсвечен в панели")

        // Drawing works straight away, without pressing R.
        try drag(view, from: CGPoint(x: 30, y: 40), to: CGPoint(x: 110, y: 90))
        _ = view.performKeyEquivalent(with: try key(KeyCode.c, "c"))
        let edge = try color(XCTUnwrap(copied), at: CGPoint(x: 30, y: 65))
        XCTAssertGreaterThan(edge.redComponent, 0.9, "контур не нарисован")
        XCTAssertLessThan(edge.greenComponent, 0.3)
        XCTAssertGreaterThan(try color(XCTUnwrap(copied), at: CGPoint(x: 70, y: 65)).greenComponent, 0.9,
                             "прямоугольник должен остаться контуром")

        // The highlighted button toggles back to plain selection, so the area stays adjustable.
        rectangle.performClick(nil)
        XCTAssertEqual(rectangle.accessibilityValue() as? String, "Не выбран")
        try drag(view, from: CGPoint(x: 70, y: 60), to: CGPoint(x: 85, y: 70))
        _ = view.performKeyEquivalent(with: try key(KeyCode.c, "c"))
        XCTAssertEqual(copied?.width, 200, "выделение должно двигаться, а не рисовать")
        XCTAssertEqual(copied?.height, 140)
    }

    @MainActor func testToolbarOffersEveryAnnotationToolAndRecognition() throws {
        _ = NSApplication.shared
        let toolbar = AnnotationToolbar(frame: .zero)
        for prefix in ["Карандаш", "Прямоугольный", "Стрелка", "Размытие", "Текст", "Нумерация",
                       "Скопировать текст", "Отменить рисунок", "Цвет линии", "Толщина"] {
            XCTAssertNotNil(button(in: toolbar, tooltipPrefix: prefix), "нет кнопки «\(prefix)»")
        }
        XCTAssertGreaterThan(toolbar.preferredSize.width, 260)
    }

    @MainActor func testNumberedStepsIncrementAndUndoGivesTheNumberBack() throws {
        _ = NSApplication.shared
        let window = CaptureWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 150),
                                   styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = SelectionView(image: try blankImage(), frame: CGRect(x: 0, y: 0, width: 200, height: 150))
        window.contentView = view
        var copied: CGImage?
        view.onCopy = { copied = $0 }
        try drag(view, from: CGPoint(x: 20, y: 30), to: CGPoint(x: 120, y: 100))
        let step = try XCTUnwrap(button(in: view.subviews.compactMap { $0 as? AnnotationToolbar }[0],
                                        tooltipPrefix: "Нумерация"))
        step.performClick(nil)
        view.annotationWidth = 6
        for x in [40.0, 70.0, 100.0] { try click(view, at: CGPoint(x: x, y: 60)) }
        _ = view.performKeyEquivalent(with: try key(KeyCode.c, "c"))
        // Three badges on screen; each one covers its own spot.
        for x in [40.0, 70.0, 100.0] {
            XCTAssertGreaterThan(try color(XCTUnwrap(copied), at: CGPoint(x: x, y: 60)).redComponent, 0.9,
                                 "нет метки в точке \(x)")
        }
        _ = view.performKeyEquivalent(with: try key(KeyCode.z, "z"))
        _ = view.performKeyEquivalent(with: try key(KeyCode.c, "c"))
        XCTAssertGreaterThan(try color(XCTUnwrap(copied), at: CGPoint(x: 100, y: 60)).greenComponent, 0.9,
                             "⌘Z не убрал последнюю метку")
    }

    // MARK: - Helpers

    private func blankImage() throws -> CGImage {
        let context = try context()
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        return try XCTUnwrap(context.makeImage())
    }

    /// Fine vertical stripes: any averaging is immediately visible in a sampled pixel.
    private func stripedImage() throws -> CGImage {
        let context = try context()
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for x in stride(from: 0, to: 400, by: 4) { context.fill(CGRect(x: x, y: 0, width: 2, height: 300)) }
        return try XCTUnwrap(context.makeImage())
    }

    private func context() throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    /// View points in the overlay to pixels in the exported crop.
    private func exported(_ point: CGPoint) -> (x: Int, y: Int) {
        (Int((point.x - selection.minX) * 2), Int(140 - (point.y - selection.minY) * 2))
    }

    private func color(_ image: CGImage, at point: CGPoint) throws -> NSColor {
        let position = exported(point)
        return try pixel(image, x: position.x, y: position.y)
    }

    /// How many pixels in the given view-point rectangle differ from the white backdrop.
    private func marked(_ image: CGImage, from: CGPoint, to: CGPoint) throws -> Int {
        let start = exported(CGPoint(x: from.x, y: to.y))
        let end = exported(CGPoint(x: to.x, y: from.y))
        var count = 0
        for x in max(0, start.x)...min(image.width - 1, end.x) {
            for y in max(0, start.y)...min(image.height - 1, end.y) {
                let color = try pixel(image, x: x, y: y)
                if color.redComponent < 0.9 || color.greenComponent < 0.9 || color.blueComponent < 0.9 { count += 1 }
            }
        }
        return count
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> NSColor {
        // Read explicit sRGB bytes: NSBitmapImageRep.colorAt labels raw components
        // as calibrated RGB on this SDK, which adds a second color conversion.
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                                            bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let offset = y * context.bytesPerRow + x * 4
        return NSColor(srgbRed: CGFloat(bytes[offset]) / 255, green: CGFloat(bytes[offset + 1]) / 255,
                       blue: CGFloat(bytes[offset + 2]) / 255, alpha: CGFloat(bytes[offset + 3]) / 255)
    }

    @MainActor private func button(in view: NSView, tooltipPrefix: String) -> NSButton? {
        for subview in view.subviews {
            if let button = subview as? NSButton, button.toolTip?.hasPrefix(tooltipPrefix) == true { return button }
            if let found = button(in: subview, tooltipPrefix: tooltipPrefix) { return found }
        }
        return nil
    }

    @MainActor private func event(_ view: SelectionView, _ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                         windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                         eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @MainActor private func drag(_ view: SelectionView, from: CGPoint, to: CGPoint) throws {
        view.mouseDown(with: try event(view, .leftMouseDown, from))
        view.mouseDragged(with: try event(view, .leftMouseDragged, to))
        view.mouseUp(with: try event(view, .leftMouseUp, to))
    }

    @MainActor private func click(_ view: SelectionView, at point: CGPoint) throws {
        view.mouseDown(with: try event(view, .leftMouseDown, point))
        view.mouseUp(with: try event(view, .leftMouseUp, point))
    }

    private func key(_ code: UInt16, _ characters: String, flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: 0, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
}
