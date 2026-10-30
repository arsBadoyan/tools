import CoreGraphics

public enum WindowGeometry {
    /// `SCWindow.frame` lives in the global display space, which has a top-left origin
    /// on the main display. The overlay measures points from its own screen's bottom-left.
    /// - Parameter globalTop: `maxY` of the main screen's AppKit frame.
    public static func viewRect(windowFrame: CGRect, screenFrame: CGRect, globalTop: CGFloat) -> CGRect? {
        guard windowFrame.width > 0, windowFrame.height > 0 else { return nil }
        let flipped = CGRect(x: windowFrame.minX, y: globalTop - windowFrame.maxY,
                             width: windowFrame.width, height: windowFrame.height)
        let local = flipped.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
        let clipped = local.intersection(CGRect(origin: .zero, size: screenFrame.size))
        // Slivers of a window that mostly lives on another display are not worth offering.
        guard !clipped.isNull, clipped.width >= 40, clipped.height >= 40 else { return nil }
        return clipped
    }

    /// Frontmost candidate under the pointer. `rects` must be ordered front to back.
    public static func hitTest(_ point: CGPoint, in rects: [CGRect]) -> CGRect? {
        rects.first { $0.contains(point) }
    }
}
