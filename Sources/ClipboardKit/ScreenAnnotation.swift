import CoreGraphics
import CoreText

public struct AnnotationColor: Equatable, Sendable {
    public let red: CGFloat
    public let green: CGFloat
    public let blue: CGFloat
    public init(red: CGFloat, green: CGFloat, blue: CGFloat) {
        self.red = red; self.green = green; self.blue = blue
    }
    public static let red = AnnotationColor(red: 1, green: 0.18, blue: 0.2)
    public var cgColor: CGColor {
        CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [red, green, blue, 1])!
    }
}

/// Geometry and widths are in the frozen display's AppKit point coordinates.
public struct ScreenAnnotation: Sendable {
    public enum Shape: Sendable {
        case pen([CGPoint])
        case rectangle(CGRect)
        case arrow(from: CGPoint, to: CGPoint)
        /// Pixelates the underlying screenshot instead of painting over it.
        case blur(CGRect)
        /// Single line drawn from its lower-left corner.
        case text(String, at: CGPoint)
        /// Numbered badge centred on the point.
        case step(Int, at: CGPoint)
    }
    public var shape: Shape
    public let color: AnnotationColor
    public let width: CGFloat
    public init(shape: Shape, color: AnnotationColor, width: CGFloat) {
        self.shape = shape; self.color = color; self.width = width
    }
}

/// Derived sizes shared by the live overlay and the exported image so both agree.
public enum AnnotationMetrics {
    public static func fontSize(for width: CGFloat) -> CGFloat { max(13, 12 + width * 3.6) }
    public static func stepRadius(for width: CGFloat) -> CGFloat { max(11, 9 + width * 1.6) }
    public static func arrowHead(for width: CGFloat) -> (length: CGFloat, halfWidth: CGFloat) {
        (max(12, width * 4.5), max(6, width * 2.2))
    }
    /// Edge length of one pixelation block, in points.
    public static func blockSize(for width: CGFloat) -> CGFloat { max(8, width * 2.5) }

    public static func font(size: CGFloat) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        return CTFontCreateCopyWithSymbolicTraits(base, size, nil, .traitBold, .traitBold) ?? base
    }

    public static func line(_ string: String, size: CGFloat, color: CGColor) -> CTLine {
        let attributed = CFAttributedStringCreate(nil, string as CFString, [
            kCTFontAttributeName: font(size: size),
            kCTForegroundColorAttributeName: color
        ] as CFDictionary)!
        return CTLineCreateWithAttributedString(attributed)
    }

    public static func textSize(_ string: String, size: CGFloat) -> CGSize {
        let line = line(string, size: size, color: AnnotationColor.red.cgColor)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return CGSize(width: width, height: ascent + descent + leading)
    }
}

public enum AnnotationRenderer {
    /// Vector marks only. `.blur` is applied separately because it needs the screenshot itself.
    public static func draw(_ annotations: [ScreenAnnotation], in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for annotation in annotations {
            let color = annotation.color.cgColor
            context.setStrokeColor(color)
            context.setFillColor(color)
            context.setLineWidth(annotation.width)
            context.beginPath()
            switch annotation.shape {
            case .blur:
                continue
            case .pen(let points):
                guard let first = points.first else { continue }
                if points.count == 1 {
                    let radius = annotation.width / 2
                    context.fillEllipse(in: CGRect(x: first.x - radius, y: first.y - radius,
                                                  width: annotation.width, height: annotation.width))
                    continue
                }
                context.move(to: first)
                for point in points.dropFirst() { context.addLine(to: point) }
            case .rectangle(let rect):
                context.addRect(rect.standardized)
            case .arrow(let from, let to):
                drawArrow(from: from, to: to, annotation: annotation, in: context)
                continue
            case .text(let string, let origin):
                drawText(string, at: origin, annotation: annotation, in: context)
                continue
            case .step(let number, let center):
                drawStep(number, at: center, annotation: annotation, in: context)
                continue
            }
            context.strokePath()
        }
    }

    private static func drawArrow(from: CGPoint, to: CGPoint, annotation: ScreenAnnotation, in context: CGContext) {
        let head = AnnotationMetrics.arrowHead(for: annotation.width)
        let dx = to.x - from.x, dy = to.y - from.y
        let length = hypot(dx, dy)
        guard length > 0.5 else { return }
        let unit = CGPoint(x: dx / length, y: dy / length)
        // Stop the shaft inside the head so the tip stays sharp at any line width.
        let shaftEnd = CGPoint(x: to.x - unit.x * min(head.length * 0.85, length),
                               y: to.y - unit.y * min(head.length * 0.85, length))
        context.setLineCap(.round)
        context.beginPath()
        context.move(to: from)
        context.addLine(to: shaftEnd)
        context.strokePath()
        let base = CGPoint(x: to.x - unit.x * min(head.length, length), y: to.y - unit.y * min(head.length, length))
        let normal = CGPoint(x: -unit.y, y: unit.x)
        context.beginPath()
        context.move(to: to)
        context.addLine(to: CGPoint(x: base.x + normal.x * head.halfWidth, y: base.y + normal.y * head.halfWidth))
        context.addLine(to: CGPoint(x: base.x - normal.x * head.halfWidth, y: base.y - normal.y * head.halfWidth))
        context.closePath()
        context.fillPath()
    }

    private static func drawText(_ string: String, at origin: CGPoint, annotation: ScreenAnnotation, in context: CGContext) {
        guard !string.isEmpty else { return }
        let size = AnnotationMetrics.fontSize(for: annotation.width)
        let line = AnnotationMetrics.line(string, size: size, color: annotation.color.cgColor)
        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = .identity
        // A dark outline keeps light text readable over a light screenshot.
        context.setLineWidth(max(1.5, size * 0.11))
        context.setLineJoin(.round)
        context.setStrokeColor(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       components: [0, 0, 0, 0.65])!)
        context.setTextDrawingMode(.stroke)
        context.textPosition = origin
        CTLineDraw(line, context)
        context.setTextDrawingMode(.fill)
        context.textPosition = origin
        CTLineDraw(line, context)
    }

    private static func drawStep(_ number: Int, at center: CGPoint, annotation: ScreenAnnotation, in context: CGContext) {
        let radius = AnnotationMetrics.stepRadius(for: annotation.width)
        context.setFillColor(annotation.color.cgColor)
        context.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        let white = CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [1, 1, 1, 1])!
        let size = radius * 1.15
        let line = AnnotationMetrics.line("\(number)", size: size, color: white)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = .identity
        context.setTextDrawingMode(.fill)
        context.textPosition = CGPoint(x: center.x - width / 2, y: center.y - (ascent - descent) / 2)
        CTLineDraw(line, context)
    }

    /// Replaces each `.blur` region with a downscaled copy of the screenshot itself,
    /// so the hidden content is destroyed rather than merely covered.
    public static func drawPixelation(_ annotations: [ScreenAnnotation], source: CGImage,
                                      viewSize: CGSize, in context: CGContext) {
        let imageSize = CGSize(width: source.width, height: source.height)
        for annotation in annotations {
            guard case .blur(let rect) = annotation.shape else { continue }
            let area = rect.standardized
            guard area.width >= 1, area.height >= 1,
                  let pixels = CropGeometry.pixelRect(selection: area, viewSize: viewSize, imageSize: imageSize),
                  let crop = source.cropping(to: pixels) else { continue }
            let block = AnnotationMetrics.blockSize(for: annotation.width)
            let columns = max(1, Int((area.width / block).rounded()))
            let rows = max(1, Int((area.height / block).rounded()))
            guard let small = CGContext(data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            small.interpolationQuality = .high
            small.draw(crop, in: CGRect(x: 0, y: 0, width: columns, height: rows))
            guard let blocks = small.makeImage() else { continue }
            context.saveGState()
            context.interpolationQuality = .none
            context.draw(blocks, in: area)
            context.restoreGState()
        }
    }

    /// Renders onto the crop at original pixel resolution. UI chrome is never included.
    public static func composite(image: CGImage, viewSize: CGSize, selection: CGRect,
                                 annotations: [ScreenAnnotation]) -> CGImage? {
        guard let pixels = CropGeometry.pixelRect(selection: selection, viewSize: viewSize,
                                                  imageSize: CGSize(width: image.width, height: image.height)),
              let crop = image.cropping(to: pixels) else { return nil }
        guard !annotations.isEmpty else { return crop }
        let colorSpace = image.colorSpace?.model == .rgb ? image.colorSpace! : CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: crop.width, height: crop.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        context.translateBy(x: -pixels.minX, y: -(CGFloat(image.height) - pixels.maxY))
        context.scaleBy(x: CGFloat(image.width) / viewSize.width, y: CGFloat(image.height) / viewSize.height)
        drawPixelation(annotations, source: image, viewSize: viewSize, in: context)
        draw(annotations, in: context)
        return context.makeImage()
    }
}
