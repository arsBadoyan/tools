import AppKit
import ScreenCaptureKit
import ClipboardKit
import OSLog

/// Virtual key codes used by the overlay, named so the handlers stay readable.
enum KeyCode {
    static let a: UInt16 = 0, b: UInt16 = 11, c: UInt16 = 8, n: UInt16 = 45
    static let p: UInt16 = 35, r: UInt16 = 15, t: UInt16 = 17, v: UInt16 = 9, z: UInt16 = 6
    static let escape: UInt16 = 53, returnKey: UInt16 = 36, enter: UInt16 = 76
    static let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126
}

@MainActor
final class ScreenCaptureController {
    private var windows: [CaptureWindow] = []
    private var capturing = false
    private var requestedPermission = false
    private let logger = Logger(subsystem: "app.local.Tools", category: "ScreenCapture")
    var onCapture: ((CGImage) -> Void)?
    var onText: ((String) -> Void)?
    var onError: ((String) -> Void)?

    func begin() {
        guard !capturing, windows.isEmpty else { return }
        // ScreenCaptureKit is the authority. A legacy preflight result can be stale
        // after changing permissions; do not block a valid capture on that result.
        capturing = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                var captures: [(NSScreen, CGImage, [CGRect])] = []
                let globalTop = (NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.screens.first)?.frame.maxY ?? 0
                // Capture every display before adding any selection windows.
                for screen in NSScreen.screens {
                    guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                          let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else { continue }
                    let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                    if #available(macOS 14.2, *) { filter.includeMenuBar = true }
                    let config = SCStreamConfiguration()
                    config.width = Int((filter.contentRect.width * CGFloat(filter.pointPixelScale)).rounded())
                    config.height = Int((filter.contentRect.height * CGFloat(filter.pointPixelScale)).rounded())
                    config.captureResolution = .best
                    config.showsCursor = false
                    config.capturesAudio = false
                    config.scalesToFit = false
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    captures.append((screen, image, Self.windowRects(content, screen: screen, globalTop: globalTop)))
                }
                guard !captures.isEmpty else { throw HistoryError.unavailable }
                logger.info("Captured \(captures.count) display(s); presenting selection")
                present(captures)
            } catch {
                let nsError = error as NSError
                logger.error("Capture failed: \(nsError.domain, privacy: .public) \(nsError.code) \(nsError.localizedDescription, privacy: .public)")
                if nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.Code.userDeclined.rawValue {
                    showPermissionHelp()
                } else {
                    onError?("Не удалось сделать скриншот: \(error.localizedDescription) (\(nsError.domain), \(nsError.code))")
                }
            }
            capturing = false
        }
    }

    /// Ordinary app windows on this display, front to back, in the overlay's coordinates.
    private static func windowRects(_ content: SCShareableContent, screen: NSScreen, globalTop: CGFloat) -> [CGRect] {
        content.windows.filter { window in
            window.isOnScreen && window.windowLayer == 0
                && window.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier
                && window.frame.width >= 40 && window.frame.height >= 40
        }.compactMap {
            WindowGeometry.viewRect(windowFrame: $0.frame, screenFrame: screen.frame, globalTop: globalTop)
        }
    }

    private func showPermissionHelp() {
        guard !requestedPermission else {
            onError?("macOS не предоставила доступ к экрану. Если Tools уже есть в настройках, удалите старую запись кнопкой − и добавьте текущее приложение кнопкой +. Затем перезапустите Tools.")
            return
        }
        requestedPermission = true
        let alert = NSAlert()
        alert.messageText = "macOS не предоставила доступ к экрану"
        alert.informativeText = "Включите Tools в разделе «Запись экрана и системного аудио». Если приложение уже включено, разрешение могло остаться от прежнего расположения или подписи: удалите старую запись кнопкой − и добавьте текущую версию кнопкой +. Затем перезапустите Tools."
        alert.addButton(withTitle: "Открыть настройки")
        alert.addButton(withTitle: "Позже")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func present(_ captures: [(NSScreen, CGImage, [CGRect])]) {
        let pointer = NSEvent.mouseLocation
        for (screen, image, windowRects) in captures {
            let window = CaptureWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.setFrame(screen.frame, display: false)
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.sharingType = .none
            // Appear instantly: the panel's default fade reads as a delay before the
            // screen is frozen, and the frame under it is already captured anyway.
            window.animationBehavior = .none
            let view = SelectionView(image: image, frame: CGRect(origin: .zero, size: screen.frame.size))
            view.windowRects = windowRects
            view.onCopy = { [weak self] image in
                self?.finish()
                self?.onCapture?(image)
            }
            view.onRecognize = { [weak self] image in self?.recognize(image) }
            view.onCancel = { [weak self] in self?.finish() }
            view.onBeginSelection = { [weak self, weak view] in
                for other in self?.windows ?? [] {
                    if let otherView = other.contentView as? SelectionView, otherView !== view { otherView.clearSelection() }
                }
            }
            window.contentView = view
            windows.append(window)
            window.orderFrontRegardless()
            if screen.frame.contains(pointer) {
                window.makeKey()
                window.makeFirstResponder(view)
            }
        }
    }

    /// OCR runs on the plain crop, off the main thread, entirely on device.
    private func recognize(_ image: CGImage) {
        finish()
        Task {
            do {
                let text = try await Task.detached(priority: .userInitiated) {
                    try TextRecognizer.recognize(image)
                }.value
                onText?(text)
            } catch {
                onError?(error.localizedDescription)
            }
        }
    }

    func finish() {
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows.removeAll()
        NSCursor.arrow.set()
    }
}

final class CaptureWindow: NSPanel {
    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask,
                  backing backingStoreType: NSWindow.BackingStoreType, defer flag: Bool) {
        // Receive drawing/keyboard input without deactivating the source app.
        // AppKit releases the panel's temporary key focus when it closes.
        super.init(contentRect: contentRect, styleMask: style.union(.nonactivatingPanel),
                   backing: backingStoreType, defer: flag)
        hidesOnDeactivate = false
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// The backdrop is a captured CGImage. Selection never reads the live screen again.
final class SelectionView: NSView, NSTextFieldDelegate {
    private let image: CGImage
    private let backdrop: NSImage
    private var selection: CGRect? {
        didSet {
            // The toolbar opens with the rectangle already armed: it is the annotation
            // reached for first. Its button toggles back to plain selection.
            if selection != nil, oldValue == nil, tool == .selection { tool = .rectangle }
            updateToolbar()
        }
    }
    private var anchor = CGPoint.zero
    private var initialSelection = CGRect.zero
    private var dragMode = DragMode.create
    private var tracking: NSTrackingArea?
    private enum DragMode { case create, move, resize(CGPoint), annotate, none }
    private let toolbar = AnnotationToolbar(frame: .zero)
    private var tool = AnnotationTool.selection
    private var annotations: [ScreenAnnotation] = []
    private var redoAnnotations: [ScreenAnnotation] = []
    private var draft: ScreenAnnotation?
    private var stepCounter = 1
    private var editor: NSTextField?
    private var editorOrigin = CGPoint.zero
    /// Ordinary windows on this display, front to back; used for click-to-capture-a-window.
    var windowRects: [CGRect] = []
    private var canPickWindow = true
    var annotationColor = AnnotationColor.red { didSet { updateToolbar() } }
    var annotationWidth: CGFloat = 3 { didSet { updateToolbar() } }
    var onCopy: ((CGImage) -> Void)?
    var onRecognize: ((CGImage) -> Void)?
    var onCancel: (() -> Void)?
    var onBeginSelection: (() -> Void)?

    init(image: CGImage, frame: CGRect) {
        self.image = image
        backdrop = NSImage(cgImage: image, size: frame.size)
        super.init(frame: frame)
        addSubview(toolbar)
        toolbar.isHidden = true
        toolbar.onTool = { [weak self] tool in
            guard let self else { return }
            self.setAnnotationTool(self.tool == tool ? .selection : tool)
        }
        toolbar.onColor = { [weak self] color in self?.annotationColor = color }
        toolbar.onWidth = { [weak self] width in self?.annotationWidth = width }
        toolbar.onUndo = { [weak self] in self?.undoAnnotation() }
        toolbar.onRecognize = { [weak self] in self?.recognizeSelection() }
        toolbar.onSizeChange = { [weak self] in self?.updateToolbar() }
        setAccessibilityLabel("Выделение области скриншота")
        setAccessibilityHelp("Выделите область мышью или кликните по окну. P — карандаш, R — прямоугольник, A — стрелка, B — размытие, T — текст, N — нумерация, V — выделение. Command Z — отменить рисунок, Command C — скопировать, Command Shift C — распознать текст, Escape — отменить снимок.")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited], owner: self)
        addTrackingArea(tracking!)
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) {
        window?.makeKey()
        if editor == nil { window?.makeFirstResponder(self) }
    }

    override func draw(_ dirtyRect: NSRect) {
        backdrop.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: false, hints: nil)
        if let selection, let context = NSGraphicsContext.current?.cgContext {
            let all = annotations + (draft.map { [$0] } ?? [])
            context.saveGState()
            context.clip(to: selection)
            AnnotationRenderer.drawPixelation(all, source: image, viewSize: bounds.size, in: context)
            AnnotationRenderer.draw(all, in: context)
            context.restoreGState()
        }
        // The shade stays even until something is actually selected: nothing lights up
        // under the pointer, so the frozen screen reads as one still frame.
        let shade = NSBezierPath(rect: bounds)
        if let selection, selection.width > 0, selection.height > 0 { shade.appendRect(selection) }
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.42).setFill()
        shade.fill()
        if let selection, selection.width >= 1, selection.height >= 1 {
            NSColor.white.setStroke()
            let border = NSBezierPath(rect: selection.insetBy(dx: -0.5, dy: -0.5))
            border.lineWidth = 1
            border.stroke()
            for corner in corners(of: selection) {
                NSColor.white.setFill()
                NSBezierPath(roundedRect: CGRect(x: corner.x - 4, y: corner.y - 4, width: 8, height: 8), xRadius: 2, yRadius: 2).fill()
            }
            if let pixels = CropGeometry.pixelRect(selection: selection, viewSize: bounds.size,
                                                   imageSize: CGSize(width: image.width, height: image.height)) {
                drawPill("\(Int(pixels.width)) × \(Int(pixels.height)) px",
                         centerX: selection.midX, y: min(bounds.maxY - 42, max(14, selection.maxY + 10)), fontSize: 12)
            }
        }
        let instruction = selection == nil
            ? "Выделите область   ·   клик — окно целиком   ·   ⌘A весь экран   ·   Esc отмена"
            : "⌘C скопировать   ·   ⌘⇧C текст   ·   P R A B T N инструменты   ·   V выделение   ·   ⌘Z отменить"
        drawPill(instruction, centerX: bounds.midX, y: 38, fontSize: 14)
    }

    private func drawPill(_ text: String, centerX: CGFloat, y: CGFloat, fontSize: CGFloat) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
                                                        .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attributes)
        let x = min(max(12, centerX - (size.width + 30) / 2), max(12, bounds.width - size.width - 42))
        let rect = CGRect(x: x, y: y, width: size.width + 30, height: size.height + 20)
        NSColor(white: 0.1, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12).fill()
        (text as NSString).draw(at: CGPoint(x: rect.minX + 15, y: rect.minY + 10), withAttributes: attributes)
    }

    func clearSelection() {
        discardTextEditing()
        annotations.removeAll(); redoAnnotations.removeAll(); draft = nil
        stepCounter = 1
        tool = .selection
        selection = nil
        canPickWindow = true
        needsDisplay = true
    }

    func setAnnotationTool(_ tool: AnnotationTool) {
        commitTextEditing()
        self.tool = tool
        draft = nil
        updateToolbar()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    private func updateToolbar() {
        guard let selection, selection.width >= 1, selection.height >= 1 else {
            toolbar.isHidden = true
            return
        }
        toolbar.isHidden = false
        let size = toolbar.preferredSize
        let x = max(8, min(bounds.width - size.width - 8, selection.maxX - size.width))
        let y: CGFloat
        if selection.minY >= size.height + 12 {
            y = selection.minY - size.height - 12
        } else if selection.maxY + size.height + 12 <= bounds.height {
            y = selection.maxY + 12
        } else {
            y = max(8, min(bounds.height - size.height - 8, selection.maxY - size.height - 12))
        }
        toolbar.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
        toolbar.update(tool: tool, color: annotationColor, width: annotationWidth, canUndo: !annotations.isEmpty)
    }

    func undoAnnotation() {
        if editor != nil { discardTextEditing() }
        else if draft != nil { draft = nil }
        else if let last = annotations.popLast() { redoAnnotations.append(last) }
        refreshStepCounter()
        updateToolbar()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    private func redoAnnotation() {
        if let last = redoAnnotations.popLast() { annotations.append(last) }
        refreshStepCounter()
        updateToolbar()
        needsDisplay = true
    }

    /// Numbering always continues from the highest badge still on screen.
    private func refreshStepCounter() {
        stepCounter = (annotations.compactMap {
            if case .step(let number, _) = $0.shape { return number } else { return nil }
        }.max() ?? 0) + 1
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        commitTextEditing()
        onBeginSelection?()
        anchor = point(for: event)
        if tool != .selection, let selection {
            guard selection.contains(anchor) else { dragMode = .none; return }
            switch tool {
            case .text:
                dragMode = .none
                beginTextEditing(at: anchor)
                return
            case .step:
                dragMode = .none
                annotations.append(ScreenAnnotation(shape: .step(stepCounter, at: anchor),
                                                    color: annotationColor, width: annotationWidth))
                redoAnnotations.removeAll()
                refreshStepCounter()
                updateToolbar()
                needsDisplay = true
                return
            default:
                dragMode = .annotate
                draft = ScreenAnnotation(shape: initialShape(at: anchor), color: annotationColor, width: annotationWidth)
                needsDisplay = true
                return
            }
        }
        window?.makeFirstResponder(self)
        if let selection {
            initialSelection = selection
            let vertices = corners(of: selection)
            if let index = vertices.firstIndex(where: { hypot($0.x - anchor.x, $0.y - anchor.y) <= 12 }) {
                dragMode = .resize(vertices[(index + 2) % 4])
            } else if selection.contains(anchor) {
                dragMode = .move
            } else {
                // Clicking outside an existing selection starts a new one; it must not
                // silently grab a window, because no hover preview offered it.
                dragMode = .create
                canPickWindow = false
                self.selection = nil
            }
        } else {
            dragMode = .create
            canPickWindow = true
        }
        needsDisplay = true
    }

    private func initialShape(at point: CGPoint) -> ScreenAnnotation.Shape {
        switch tool {
        case .pen: return .pen([point])
        case .rectangle: return .rectangle(.zero)
        case .arrow: return .arrow(from: point, to: point)
        case .blur: return .blur(.zero)
        default: return .rectangle(.zero)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let current = point(for: event)
        switch dragMode {
        case .none: return
        case .annotate:
            guard let selection, var drawing = draft else { return }
            let clipped = CGPoint(x: min(selection.maxX, max(selection.minX, current.x)),
                                  y: min(selection.maxY, max(selection.minY, current.y)))
            switch drawing.shape {
            case .pen(var points):
                if let last = points.last, hypot(last.x - clipped.x, last.y - clipped.y) >= 0.25 { points.append(clipped) }
                drawing.shape = .pen(points)
            case .rectangle: drawing.shape = .rectangle(rect(from: anchor, to: clipped))
            case .blur: drawing.shape = .blur(rect(from: anchor, to: clipped))
            case .arrow: drawing.shape = .arrow(from: anchor, to: clipped)
            case .text, .step: break
            }
            draft = drawing
        case .create: selection = rect(from: anchor, to: current)
        case .resize(let opposite): selection = rect(from: opposite, to: current)
        case .move:
            var moved = initialSelection.offsetBy(dx: current.x - anchor.x, dy: current.y - anchor.y)
            moved.origin.x = max(0, min(bounds.width - moved.width, moved.origin.x))
            moved.origin.y = max(0, min(bounds.height - moved.height, moved.origin.y))
            selection = moved
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if case .annotate = dragMode {
            mouseDragged(with: event)
            if let draft {
                switch draft.shape {
                case .pen: commit(draft)
                case .rectangle(let rect), .blur(let rect):
                    if rect.width >= 1, rect.height >= 1 { commit(draft) }
                case .arrow(let from, let to):
                    if hypot(to.x - from.x, to.y - from.y) >= 4 { commit(draft) }
                case .text, .step: break
                }
            }
            draft = nil
            updateToolbar()
        }
        // A click that never became a drag picks the window under the pointer instead.
        if case .create = dragMode, canPickWindow, selection.map({ $0.width < 3 && $0.height < 3 }) ?? true,
           let picked = WindowGeometry.hitTest(point(for: event), in: windowRects) {
            selection = picked
        }
        dragMode = .none
        if let selection, selection.width < 1 || selection.height < 1 { self.selection = nil }
        needsDisplay = true
    }

    private func commit(_ annotation: ScreenAnnotation) {
        annotations.append(annotation)
        redoAnnotations.removeAll()
    }

    // MARK: - Text tool

    private func beginTextEditing(at origin: CGPoint) {
        let size = AnnotationMetrics.fontSize(for: annotationWidth)
        let field = NSTextField(frame: CGRect(x: origin.x - 4, y: origin.y - size * 0.32,
                                              width: min(360, max(120, bounds.width - origin.x - 20)), height: size * 1.5))
        field.font = NSFont.boldSystemFont(ofSize: size)
        field.textColor = NSColor(cgColor: annotationColor.cgColor)
        field.backgroundColor = NSColor.black.withAlphaComponent(0.4)
        field.drawsBackground = true
        field.isBordered = false
        field.focusRingType = .none
        field.placeholderString = "Текст"
        field.delegate = self
        field.setAccessibilityLabel("Текст на скриншоте")
        addSubview(field)
        editor = field
        editorOrigin = origin
        window?.makeFirstResponder(field)
    }

    private func commitTextEditing() {
        guard let field = editor else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        editor = nil
        field.removeFromSuperview()
        window?.makeFirstResponder(self)
        if !value.isEmpty, let selection, selection.contains(editorOrigin) {
            commit(ScreenAnnotation(shape: .text(value, at: editorOrigin), color: annotationColor, width: annotationWidth))
        }
        updateToolbar()
        needsDisplay = true
    }

    private func discardTextEditing() {
        guard let field = editor else { return }
        editor = nil
        field.removeFromSuperview()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // Escape inside the field cancels the text, not the whole screenshot.
        if commandSelector == #selector(NSResponder.insertNewline(_:)) { commitTextEditing(); return true }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) { discardTextEditing(); return true }
        return false
    }

    // MARK: - Keyboard

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command), editor == nil else { return super.performKeyEquivalent(with: event) }
        if event.keyCode == KeyCode.c {
            if event.modifierFlags.contains(.shift) { recognizeSelection() } else { copySelection() }
            return true
        }
        if event.keyCode == KeyCode.a { selectAll(nil); return true }
        if event.keyCode == KeyCode.z {
            if event.modifierFlags.contains(.shift) { redoAnnotation() } else { undoAnnotation() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case KeyCode.p: setAnnotationTool(.pen)
        case KeyCode.r: setAnnotationTool(.rectangle)
        case KeyCode.a: setAnnotationTool(.arrow)
        case KeyCode.b: setAnnotationTool(.blur)
        case KeyCode.t: setAnnotationTool(.text)
        case KeyCode.n: setAnnotationTool(.step)
        case KeyCode.v: setAnnotationTool(.selection)
        case KeyCode.escape: onCancel?()
        case KeyCode.returnKey, KeyCode.enter: copySelection()
        case KeyCode.left, KeyCode.right, KeyCode.down, KeyCode.up:
            guard var rect = selection else { return }
            let delta: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            if event.keyCode == KeyCode.left { rect.origin.x -= delta }
            if event.keyCode == KeyCode.right { rect.origin.x += delta }
            if event.keyCode == KeyCode.down { rect.origin.y -= delta }
            if event.keyCode == KeyCode.up { rect.origin.y += delta }
            rect.origin.x = max(0, min(bounds.width - rect.width, rect.origin.x))
            rect.origin.y = max(0, min(bounds.height - rect.height, rect.origin.y))
            selection = rect
            needsDisplay = true
        default: super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) { copySelection() }
    override func selectAll(_ sender: Any?) {
        onBeginSelection?()
        selection = bounds
        needsDisplay = true
    }
    override func cancelOperation(_ sender: Any?) { onCancel?() }

    private func copySelection() {
        commitTextEditing()
        guard let selection,
              let cropped = AnnotationRenderer.composite(image: image, viewSize: bounds.size, selection: selection,
                                                         annotations: annotations + (draft.map { [$0] } ?? [])) else { NSSound.beep(); return }
        onCopy?(cropped)
    }

    /// Recognition reads the untouched screenshot: marks would only confuse the OCR.
    private func recognizeSelection() {
        commitTextEditing()
        guard let selection,
              let cropped = AnnotationRenderer.composite(image: image, viewSize: bounds.size,
                                                         selection: selection, annotations: []) else { NSSound.beep(); return }
        onRecognize?(cropped)
    }

    private func point(for event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: min(bounds.width, max(0, point.x)), y: min(bounds.height, max(0, point.y)))
    }
    private func rect(from: CGPoint, to: CGPoint) -> CGRect {
        CGRect(x: min(from.x, to.x), y: min(from.y, to.y), width: abs(from.x - to.x), height: abs(from.y - to.y))
    }
    private func corners(of rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
    }
}
