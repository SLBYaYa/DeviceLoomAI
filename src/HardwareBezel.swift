import AppKit

/// Only the case is painted here. System UI and any display cutouts belong to the live framebuffer.
final class BezelView: NSView {
    enum DeviceStyle { case iphone, android, duo }
    var deviceStyle = DeviceStyle.iphone { didSet { needsDisplay = true } }

    func inset(for shortSide: CGFloat) -> CGFloat {
        switch deviceStyle {
        case .iphone: return min(8.5, max(3.2, shortSide * 0.028))
        case .android: return min(6.5, max(2.8, shortSide * 0.022))
        case .duo: return min(4.0, max(1.7, shortSide * 0.012))
        }
    }

    private func outerRadius(_ rect: NSRect) -> CGFloat {
        let short = min(rect.width, rect.height)
        switch deviceStyle {
        case .iphone: return short * 0.153
        case .android: return short * 0.105
        case .duo: return short * (short / max(rect.width, rect.height) > 0.68 ? 0.06 : 0.09)
        }
    }

    func screenRadius(inset: CGFloat) -> CGFloat {
        max(0, outerRadius(bounds) - inset + 0.5)
    }

    private func metal(_ shades: [CGFloat], shape: NSBezierPath, angle: CGFloat) {
        let colors = shades.map { NSColor(calibratedWhite: $0, alpha: 1) }
        NSGradient(colors: colors)?.draw(in: shape, angle: angle)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width >= 8, bounds.height >= 8 else { return }
        let landscape = bounds.width > bounds.height
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        // Draw hardware in portrait coordinates so the buttons follow its long edges in landscape.
        let transform = NSAffineTransform()
        let frame: NSRect
        if landscape {
            transform.translateX(by: bounds.width, yBy: 0)
            transform.rotate(byDegrees: 90)
            transform.concat()
            frame = NSRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
        } else { frame = bounds }

        let rail = deviceStyle == .duo ? min(1.25, frame.width * 0.0045) : min(2, frame.width * 0.006)
        let lip = deviceStyle == .duo ? 0.65 : 0.95
        let body = frame.insetBy(dx: rail, dy: 0.8)
        let radius = outerRadius(frame)
        func outline(_ distance: CGFloat) -> NSBezierPath {
            let r = max(0, radius - distance)
            return NSBezierPath(roundedRect: body.insetBy(dx: distance, dy: distance), xRadius: r, yRadius: r)
        }
        func key(right: Bool, bottom: CGFloat, height: CGFloat) {
            let x = right ? body.maxX - 1 : frame.minX + 0.2
            let rect = NSRect(x: x, y: frame.height * bottom, width: rail + 0.8, height: frame.height * height)
            let path = NSBezierPath(roundedRect: rect, xRadius: rail / 2, yRadius: rail / 2)
            metal([0.12, 0.38, 0.14], shape: path, angle: 0)
        }
        switch deviceStyle {
        case .iphone:
            key(right: false, bottom: 0.785, height: 0.032)
            key(right: false, bottom: 0.674, height: 0.068)
            key(right: false, bottom: 0.59, height: 0.068)
            key(right: true, bottom: 0.604, height: 0.107)
        case .android, .duo:
            key(right: true, bottom: 0.675, height: 0.054)
            key(right: true, bottom: 0.512, height: 0.108)
        }
        let outer: [CGFloat]
        let inner: [CGFloat]
        switch deviceStyle {
        case .iphone:
            outer = [0.18, 0.40, 0.15, 0.38, 0.18]
            inner = [0.39, 0.16, 0.32, 0.13]
        case .android:
            outer = [0.14, 0.30, 0.18, 0.34, 0.19]
            inner = [0.31, 0.18, 0.24, 0.16]
        case .duo:
            outer = [0.22, 0.42, 0.20, 0.36, 0.20]
            inner = [0.42, 0.18, 0.35, 0.17]
        }
        metal(outer, shape: outline(0), angle: 20)
        metal(inner, shape: outline(lip * 0.55), angle: 108)
        NSColor(calibratedWhite: 0.043, alpha: 1).setFill()
        outline(lip * 1.6).fill()
        if deviceStyle == .duo {
            let seam = NSBezierPath()
            seam.move(to: NSPoint(x: body.minX + 0.65, y: body.minY + radius))
            seam.line(to: NSPoint(x: body.minX + 0.65, y: body.maxY - radius))
            NSColor(calibratedWhite: 0.42, alpha: 0.7).setStroke()
            seam.lineWidth = 0.4
            seam.stroke()
        }
    }
}
