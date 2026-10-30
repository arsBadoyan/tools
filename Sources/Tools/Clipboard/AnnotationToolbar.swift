import AppKit
import ClipboardKit

enum AnnotationTool: CaseIterable {
    case selection, pen, rectangle, arrow, blur, text, step

    var symbol: String {
        switch self {
        case .selection: return "cursorarrow"
        case .pen: return "pencil.tip"
        case .rectangle: return "rectangle"
        case .arrow: return "arrow.up.right"
        case .blur: return "square.grid.3x3.fill"
        case .text: return "textformat"
        case .step: return "1.circle.fill"
        }
    }

    var label: String {
        switch self {
        case .selection: return "Выделение (V)"
        case .pen: return "Карандаш (P). Повторный клик — выделение"
        case .rectangle: return "Прямоугольный контур (R). Повторный клик — выделение"
        case .arrow: return "Стрелка (A). Повторный клик — выделение"
        case .blur: return "Размытие (B). Скрывает содержимое, а не закрашивает его"
        case .text: return "Текст (T). Кликните и печатайте, Enter — готово"
        case .step: return "Нумерация (N). Клик ставит следующий номер"
        }
    }
}

/// Embedded in the capture window so menus never disappear behind a fullscreen overlay.
final class AnnotationToolbar: NSView {
    var onTool: ((AnnotationTool) -> Void)?
    var onColor: ((AnnotationColor) -> Void)?
    var onWidth: ((CGFloat) -> Void)?
    var onUndo: (() -> Void)?
    var onRecognize: (() -> Void)?
    var onSizeChange: (() -> Void)?

    private var paletteVisible = false
    private var widthsVisible = false
    private let column = NSStackView()
    private let mainRow = NSStackView()
    private let optionsRow = NSStackView()
    private let colorButton = NSButton()
    private let widthButton = NSButton()
    private let undoButton = NSButton()
    private var toolButtons: [(AnnotationTool, NSButton)] = []
    private let tools: [AnnotationTool] = [.pen, .rectangle, .arrow, .blur, .text, .step]
    private let colors: [(String, AnnotationColor)] = [
        ("Красный", .red), ("Оранжевый", .init(red: 1, green: 0.55, blue: 0)),
        ("Жёлтый", .init(red: 1, green: 0.87, blue: 0)), ("Зелёный", .init(red: 0.2, green: 0.8, blue: 0.35)),
        ("Синий", .init(red: 0.12, green: 0.5, blue: 1)), ("Фиолетовый", .init(red: 0.75, green: 0.35, blue: 1)),
        ("Белый", .init(red: 1, green: 1, blue: 1)), ("Чёрный", .init(red: 0, green: 0, blue: 0))
    ]

    /// Auto Layout sizes the contents; the overlay positions the toolbar with this.
    var preferredSize: CGSize {
        let fitting = column.fittingSize
        return CGSize(width: ceil(max(fitting.width, 260)), height: ceil(max(fitting.height, 44)))
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.98).cgColor
        layer?.cornerRadius = 10
        layer?.borderColor = NSColor.white.withAlphaComponent(0.2).cgColor
        layer?.borderWidth = 1

        for stack in [column, mainRow, optionsRow] { stack.translatesAutoresizingMaskIntoConstraints = false }
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 6
        column.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        mainRow.orientation = .horizontal
        mainRow.spacing = 4
        optionsRow.orientation = .horizontal
        optionsRow.spacing = 4
        optionsRow.isHidden = true
        column.addArrangedSubview(mainRow)
        column.addArrangedSubview(optionsRow)
        addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.topAnchor.constraint(equalTo: topAnchor),
            column.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        add(colorButton, symbol: "circle.fill", label: "Цвет линии", width: 32, action: #selector(toggleColors))
        for tool in tools {
            let button = NSButton()
            add(button, symbol: tool.symbol, label: tool.label, width: 32, action: #selector(chooseTool(_:)))
            button.tag = tools.firstIndex(of: tool) ?? 0
            toolButtons.append((tool, button))
        }
        add(widthButton, symbol: nil, label: "Толщина линии", width: 50, action: #selector(toggleWidths))
        add(undoButton, symbol: "arrow.uturn.backward", label: "Отменить рисунок (⌘Z)", width: 32, action: #selector(undoDrawing))
        let recognize = NSButton()
        add(recognize, symbol: "text.viewfinder", label: "Скопировать текст из выделения (⌘⇧C)", width: 32,
            action: #selector(recognizeText))

        update(tool: .selection, color: .red, width: 3, canUndo: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func mouseDown(with event: NSEvent) { } // Empty toolbar space must not start a drawing.

    private func add(_ button: NSButton, symbol: String?, label: String, width: CGFloat, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.title = ""
        button.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: label) }
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.target = self
        button.action = action
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        mainRow.addArrangedSubview(button)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: width),
            button.heightAnchor.constraint(equalToConstant: 30)
        ])
    }

    func update(tool: AnnotationTool, color: AnnotationColor, width: CGFloat, canUndo: Bool) {
        colorButton.contentTintColor = NSColor(cgColor: color.cgColor)
        for (candidate, button) in toolButtons {
            button.layer?.backgroundColor = (tool == candidate ? NSColor.controlAccentColor : NSColor.clear).cgColor
            button.setAccessibilityValue(tool == candidate ? "Выбран" : "Не выбран")
        }
        widthButton.title = "\(Int(width)) pt"
        undoButton.isEnabled = canUndo
    }

    @objc private func chooseTool(_ button: NSButton) {
        closeOptions()
        guard button.tag < tools.count else { return }
        onTool?(tools[button.tag])
    }
    @objc private func undoDrawing() { onUndo?() }
    @objc private func recognizeText() { closeOptions(); onRecognize?() }

    @objc private func toggleColors() {
        paletteVisible.toggle(); widthsVisible = false
        rebuildOptions {
            colors.enumerated().map { index, entry in
                let button = NSButton()
                button.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: entry.0)
                button.contentTintColor = NSColor(cgColor: entry.1.cgColor)
                button.title = ""
                button.isBordered = false
                button.tag = index
                button.toolTip = entry.0
                button.setAccessibilityLabel(entry.0)
                button.target = self
                button.action = #selector(chooseColor(_:))
                return button
            }
        }
    }

    @objc private func toggleWidths() {
        widthsVisible.toggle(); paletteVisible = false
        rebuildOptions {
            [1, 3, 6, 10].map { width in
                let button = NSButton(title: "\(width) pt", target: self, action: #selector(chooseWidth(_:)))
                button.bezelStyle = .rounded
                button.tag = width
                return button
            }
        }
    }

    @objc private func chooseColor(_ button: NSButton) { onColor?(colors[button.tag].1); closeOptions() }
    @objc private func chooseWidth(_ button: NSButton) { onWidth?(CGFloat(button.tag)); closeOptions() }

    private func rebuildOptions(_ make: () -> [NSButton]) {
        optionsRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if paletteVisible || widthsVisible {
            for button in make() {
                button.translatesAutoresizingMaskIntoConstraints = false
                optionsRow.addArrangedSubview(button)
                button.heightAnchor.constraint(equalToConstant: 26).isActive = true
                button.widthAnchor.constraint(equalToConstant: paletteVisible ? 26 : 50).isActive = true
            }
        }
        optionsRow.isHidden = !paletteVisible && !widthsVisible
        onSizeChange?()
    }

    private func closeOptions() {
        guard paletteVisible || widthsVisible else { return }
        paletteVisible = false
        widthsVisible = false
        rebuildOptions { [] }
    }
}
