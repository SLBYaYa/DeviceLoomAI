import AppKit

/// Draws the case around the live framebuffer. The guest supplies all pixels inside the glass.
final class BezelView: NSView {
    enum DeviceStyle {
        case iphone, ipad, android, duoCover, duoInner

        var thickness: CGFloat {
            switch self {
            case .iphone: return 0.038
            case .ipad: return 0.027
            case .android: return 0.015
            case .duoCover: return 0.027
            case .duoInner: return 0.020
            }
        }

        var corner: CGFloat {
            switch self {
            case .iphone: return 0.185
            // The iPad status bar uses the corners of the framebuffer.
            case .ipad: return 0.030
            case .android: return 0
            case .duoCover: return 0.105
            case .duoInner: return 0.082
            }
        }

        var isDuo: Bool { self == .duoCover || self == .duoInner }
        var continuous: Bool { self != .android }

        func caseRatio(for aspect: CGFloat, turns: Int = 0) -> CGSize {
            let short = min(1, aspect)
            let edge = 2 * thickness * short
            let buttonClearance = 2 * BezelView.buttonDepth * short
            return CGSize(width: aspect + edge + (self == .ipad || turns % 2 == 0 ? buttonClearance : 0),
                          height: 1 + edge + (self == .ipad || turns % 2 != 0 ? buttonClearance : 0))
        }
    }

    enum Control { case power, volumeUp, volumeDown }

    private struct Key {
        let frame: CGRect
        let outward: CGVector
        let controls: [Control]

        func control(at point: CGPoint) -> Control? {
            let target = frame.insetBy(dx: -2, dy: -1)
            guard target.contains(point), !controls.isEmpty else { return nil }
            return controls[point.y < frame.midY ? 0 : controls.count - 1]
        }
    }

    private static let buttonDepth: CGFloat = 0.010
    var deviceStyle = DeviceStyle.iphone { didSet { if deviceStyle != oldValue { needsDisplay = true } } }
    private(set) var quarterTurns = 0
    var pressedControl: Control? {
        didSet { if pressedControl != oldValue { needsDisplay = true } }
    }
    private let screenMask = CAShapeLayer()
    private var cachedGlass = CGRect.zero
    private var cachedStyle: DeviceStyle?
    private var cachedCorner: CGFloat = -1
    private var screenSize = CGSize.zero
    var androidCornerFraction: CGFloat = 0

    var glassCorner: CGFloat { shortSide * (deviceStyle == .android ? androidCornerFraction : deviceStyle.corner) }
    private var shortSide: CGFloat { min(screenSize.width, screenSize.height) }
    private var buttonClearance: CGFloat { shortSide * Self.buttonDepth }
    private var rail: CGFloat { shortSide * deviceStyle.thickness }

    private var hardwareBounds: CGRect {
        let odd = quarterTurns % 2 != 0
        let size = odd ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        return CGRect(origin: .zero, size: size)
    }

    private var hardwareTransform: CGAffineTransform {
        let frame = hardwareBounds
        return CGAffineTransform(translationX: bounds.midX, y: bounds.midY)
            .rotated(by: -CGFloat(quarterTurns) * .pi / 2)
            .translatedBy(x: -frame.midX, y: -frame.midY)
    }

    private var keys: [Key] {
        let frame = hardwareBounds
        let depth = buttonClearance + min(1.2, rail * 0.18)
        func key(_ side: CGFloat, _ start: CGFloat, _ length: CGFloat, _ controls: [Control] = []) -> Key {
            let rect = CGRect(x: side < 0 ? frame.minX : frame.maxX - depth,
                              y: frame.height * start, width: depth, height: frame.height * length)
            return Key(frame: rect, outward: CGVector(dx: side, dy: 0), controls: controls)
        }

        switch deviceStyle {
        case .iphone:
            return [key(-1, 0.786, 0.035), key(-1, 0.687, 0.068), key(-1, 0.601, 0.068),
                    key(1, 0.600, 0.106, [.power])]
        case .ipad:
            let top = CGRect(x: frame.width * 0.83, y: frame.maxY - depth, width: frame.width * 0.085, height: depth)
            return [Key(frame: top, outward: CGVector(dx: 0, dy: 1), controls: [.power]),
                    key(1, 0.858, 0.046), key(1, 0.799, 0.046)]
        case .android:
            return [key(1, 0.714, 0.054, [.power]), key(1, 0.578, 0.103, [.volumeDown, .volumeUp])]
        case .duoCover, .duoInner:
            return [key(1, 0.699, 0.062, [.power]), key(1, 0.586, 0.084)]
        }
    }

    func control(at visualPoint: CGPoint) -> Control? {
        guard bounds.contains(visualPoint) else { return nil }
        let point = visualPoint.applying(hardwareTransform.inverted())
        return keys.lazy.compactMap { $0.control(at: point) }.first
    }

    func fittedSize(in available: CGSize, aspect: CGFloat, turns: Int) -> CGSize {
        let ratio = deviceStyle.caseRatio(for: aspect, turns: turns)
        let height = min(available.width / ratio.width, available.height / ratio.height)
        return CGSize(width: ratio.width * height, height: ratio.height * height)
    }

    func layoutGlass(_ display: NSView, aspect: CGFloat, turns: Int) {
        let ratio = deviceStyle.caseRatio(for: aspect, turns: turns)
        let height = min(bounds.width / ratio.width, bounds.height / ratio.height)
        screenSize = CGSize(width: height * aspect, height: height)
        if quarterTurns != turns {
            quarterTurns = turns
            needsDisplay = true
        }

        let frame = CGRect(x: bounds.midX - screenSize.width / 2, y: bounds.midY - height / 2,
                           width: screenSize.width, height: height)
        if display.frame != frame { display.frame = frame }
        screenMask.contentsScale = display.layer?.contentsScale ?? 1
        guard cachedGlass != display.bounds || cachedStyle != deviceStyle || cachedCorner != glassCorner else { return }

        cachedGlass = display.bounds
        cachedStyle = deviceStyle
        cachedCorner = glassCorner
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        screenMask.frame = display.bounds
        screenMask.path = outline(display.bounds, corner: glassCorner)
        if display.layer?.mask !== screenMask { display.layer?.mask = screenMask }
        CATransaction.commit()
        needsDisplay = true
    }

    func containsGlass(_ point: CGPoint) -> Bool {
        screenMask.path?.contains(point) == true
    }

    private func outline(_ rect: CGRect, corner: CGFloat) -> CGPath {
        let r = max(0, min(corner, min(rect.width, rect.height) / 2))
        if !deviceStyle.continuous || r == 0 {
            return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        let path = CGMutablePath()
        func appendCorner(at x: CGFloat, _ y: CGFloat, from: CGVector, to: CGVector) {
            func point(_ a: CGFloat, _ b: CGFloat) -> CGPoint {
                CGPoint(x: x + r * (a * from.dx + b * to.dx), y: y + r * (a * from.dy + b * to.dy))
            }
            path.addLine(to: point(1, 0))
            path.addCurve(to: point(0.207, 0.207), control1: point(0.53, 0), control2: point(0.375, 0.045))
            path.addCurve(to: point(0, 1), control1: point(0.045, 0.375), control2: point(0, 0.53))
        }
        path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        appendCorner(at: rect.maxX, rect.minY, from: CGVector(dx: -1, dy: 0), to: CGVector(dx: 0, dy: 1))
        appendCorner(at: rect.maxX, rect.maxY, from: CGVector(dx: 0, dy: -1), to: CGVector(dx: -1, dy: 0))
        appendCorner(at: rect.minX, rect.maxY, from: CGVector(dx: 1, dy: 0), to: CGVector(dx: 0, dy: -1))
        appendCorner(at: rect.minX, rect.minY, from: CGVector(dx: 0, dy: 1), to: CGVector(dx: 1, dy: 0))
        path.closeSubpath()
        return path
    }

    private func gradient(_ stops: [CGFloat], in path: NSBezierPath, angle: CGFloat) {
        let colors = stops.map { NSColor(srgbRed: $0, green: $0, blue: $0 + 0.012, alpha: 1) }
        NSGradient(colors: colors)?.draw(in: path, angle: angle)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, shortSide >= 8 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(hardwareTransform)

        let body = hardwareBounds.insetBy(dx: buttonClearance, dy: deviceStyle == .ipad ? buttonClearance : 0)
        let outerCorner = glassCorner + rail * (deviceStyle == .android ? 1.45 : 1.10)
        let metal = max(0.6, rail * 0.46)
        let highlight = min(1.15, metal * 0.42)
        func shell(_ distance: CGFloat) -> NSBezierPath {
            let rect = body.insetBy(dx: distance, dy: distance)
            return NSBezierPath(cgPath: outline(rect, corner: outerCorner - distance))
        }

        for key in keys {
            let inset = key.controls.contains { $0 == pressedControl } ? min(1, buttonClearance * 0.36) : 0
            let rect = key.frame.offsetBy(dx: -key.outward.dx * inset, dy: -key.outward.dy * inset)
            let radius = min(1.65, min(rect.width, rect.height) * 0.43)
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            gradient([0.47, 0.24, 0.16, 0.30], in: path, angle: key.outward.dy > 0 ? 270 : key.outward.dx < 0 ? 0 : 180)
            NSColor(calibratedWhite: 0.56, alpha: 0.36).setStroke()
            path.lineWidth = min(0.7, highlight)
            path.stroke()
        }

        gradient([0.32, 0.55, 0.28, 0.37], in: shell(highlight / 2), angle: 28)
        gradient([0.19, 0.31, 0.15, 0.25], in: shell(highlight), angle: 32)
        NSColor(srgbRed: 0.026, green: 0.028, blue: 0.033, alpha: 1).setFill()
        shell(metal).fill()

        if deviceStyle.isDuo {
            let hinge = NSBezierPath()
            hinge.move(to: CGPoint(x: body.minX + highlight, y: body.minY + outerCorner))
            hinge.line(to: CGPoint(x: body.minX + highlight, y: body.maxY - outerCorner))
            NSColor(calibratedWhite: 0.66, alpha: deviceStyle == .duoCover ? 0.74 : 0.38).setStroke()
            hinge.lineWidth = deviceStyle == .duoCover ? highlight : highlight * 0.55
            hinge.stroke()
        }
    }
}
