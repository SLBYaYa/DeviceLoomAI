import AppKit

enum WorkbenchGlyph: String {
    case home = "house", bolt, record = "record.circle", stop = "stop.circle.fill"
    case camera, rotate = "rectangle.portrait.rotate", eye, eyeOff = "eye.slash"
    case foldClosed, foldHalfOpen, foldOpen
    case chat = "ellipsis.bubble", power, more = "ellipsis.circle", grip, pip = "pip.enter"
    case focus = "arrow.up.left.and.arrow.down.right", terminal, waveform, list = "list.bullet.rectangle"
    case plus, minus, checkmark, fit = "rectangle.grid.2x2", refresh = "arrow.clockwise", appearance = "circle.lefthalf.filled"

    func draw(in context: CGContext) {
        context.setStrokeColor(gray: 0, alpha: 1)
        context.setFillColor(gray: 0, alpha: 1)
        context.setLineWidth(1.5)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        switch self {
        case .home:
            line(context, [(2.4, 9.8), (10, 16.7), (17.6, 9.8)])
            line(context, [(4.6, 11.6), (4.6, 3.5), (8, 3.5), (8, 7.7), (12, 7.7),
                           (12, 3.5), (15.4, 3.5), (15.4, 11.6)])
        case .fit:
            for x: CGFloat in [3.2, 11.5] {
                for y: CGFloat in [3.2, 11.5] {
                    rounded(context, CGRect(x: x, y: y, width: 5.3, height: 5.3), radius: 1.1)
                }
            }
        case .bolt:
            line(context, [(10.8, 17.2), (4.6, 9.1), (9.7, 9.1), (8.9, 2.8), (15.3, 11.1), (10.2, 11.1)], closed: true)
        case .record, .stop:
            context.strokeEllipse(in: CGRect(x: 3.1, y: 3.1, width: 13.8, height: 13.8))
            let center = CGRect(x: 7.5, y: 7.5, width: 5, height: 5)
            if self == .record { context.fillEllipse(in: center) }
            else { rounded(context, center, radius: 0.8, filled: true) }
        case .camera:
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 4.1, y: 4.3))
            path.addLine(to: CGPoint(x: 15.9, y: 4.3))
            path.addQuadCurve(to: CGPoint(x: 17.4, y: 5.8), control: CGPoint(x: 17.4, y: 4.3))
            path.addLine(to: CGPoint(x: 17.4, y: 12.1))
            path.addQuadCurve(to: CGPoint(x: 15.9, y: 13.6), control: CGPoint(x: 17.4, y: 13.6))
            for point: (CGFloat, CGFloat) in [(13.5, 13.6), (12.1, 15.4), (7.9, 15.4), (6.5, 13.6), (4.1, 13.6)] {
                path.addLine(to: CGPoint(x: point.0, y: point.1))
            }
            path.addQuadCurve(to: CGPoint(x: 2.6, y: 12.1), control: CGPoint(x: 2.6, y: 13.6))
            path.addLine(to: CGPoint(x: 2.6, y: 5.8))
            path.addQuadCurve(to: CGPoint(x: 4.1, y: 4.3), control: CGPoint(x: 2.6, y: 4.3))
            path.closeSubpath()
            context.addPath(path)
            context.strokePath()
            context.strokeEllipse(in: CGRect(x: 7.4, y: 6.5, width: 5.2, height: 5.2))
        case .foldClosed:
            rounded(context, CGRect(x: 5.6, y: 2.5, width: 8.8, height: 15), radius: 2)
            line(context, [(8.8, 5), (11.2, 5)])
        case .foldHalfOpen:
            // Two foreshortened panels meeting at the hinge.
            for side: CGFloat in [-1, 1] {
                let edge = 10 + side * 6.8
                let path = CGMutablePath()
                path.move(to: CGPoint(x: 10, y: 2.8))
                path.addLine(to: CGPoint(x: edge - side, y: 5))
                path.addQuadCurve(to: CGPoint(x: edge, y: 6.4), control: CGPoint(x: edge, y: 5.4))
                path.addLine(to: CGPoint(x: edge, y: 16))
                path.addQuadCurve(to: CGPoint(x: edge - side * 1.5, y: 17), control: CGPoint(x: edge, y: 17.6))
                path.addLine(to: CGPoint(x: 10, y: 15))
                context.addPath(path)
                context.strokePath()
            }
            line(context, [(10, 2.8), (10, 15)])
        case .foldOpen:
            rounded(context, CGRect(x: 2, y: 3.5, width: 16, height: 13), radius: 2)
            line(context, [(10, 3.5), (10, 16.5)])
        case .rotate:
            rounded(context, CGRect(x: 4.1, y: 3.7, width: 7.6, height: 11.2), radius: 1.6)
            context.move(to: CGPoint(x: 13.6, y: 16.9))
            context.addQuadCurve(to: CGPoint(x: 15.5, y: 6.9), control: CGPoint(x: 18.8, y: 12.6))
            context.strokePath()
            line(context, [(15, 10.2), (15.5, 6.9), (18.1, 8.2)])
        case .eye, .eyeOff:
            context.move(to: CGPoint(x: 2.1, y: 10))
            context.addQuadCurve(to: CGPoint(x: 17.9, y: 10), control: CGPoint(x: 10, y: 20))
            context.addQuadCurve(to: CGPoint(x: 2.1, y: 10), control: CGPoint(x: 10, y: 0))
            context.closePath()
            context.strokePath()
            context.strokeEllipse(in: CGRect(x: 7.7, y: 7.7, width: 4.6, height: 4.6))
            if self == .eyeOff {
                context.setBlendMode(.clear)
                context.setLineWidth(3.6)
                line(context, [(4, 16), (16, 4)])
                context.setBlendMode(.normal)
                context.setLineWidth(1.5)
                line(context, [(4, 16), (16, 4)])
            }
        case .chat:
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 6.7, y: 5.5))
            path.addLines(between: [CGPoint(x: 6.7, y: 3.5), CGPoint(x: 10, y: 5.5), CGPoint(x: 15, y: 5.5)])
            path.addQuadCurve(to: CGPoint(x: 17, y: 7.5), control: CGPoint(x: 17, y: 5.5))
            path.addLine(to: CGPoint(x: 17, y: 14))
            path.addQuadCurve(to: CGPoint(x: 15, y: 16), control: CGPoint(x: 17, y: 16))
            path.addLine(to: CGPoint(x: 5, y: 16))
            path.addQuadCurve(to: CGPoint(x: 3, y: 14), control: CGPoint(x: 3, y: 16))
            path.addLine(to: CGPoint(x: 3, y: 7.5))
            path.addQuadCurve(to: CGPoint(x: 5, y: 5.5), control: CGPoint(x: 3, y: 5.5))
            path.closeSubpath()
            context.addPath(path)
            context.strokePath()
            dots(context, xs: [6.8, 10, 13.2], ys: [10.8], radius: 0.85)
        case .power:
            context.addArc(center: CGPoint(x: 10, y: 9.2), radius: 6.4,
                           startAngle: 2.18, endAngle: 7.24, clockwise: false)
            context.strokePath()
            line(context, [(10, 17.4), (10, 10.7)])
        case .more:
            context.strokeEllipse(in: CGRect(x: 3.1, y: 3.1, width: 13.8, height: 13.8))
            dots(context, xs: [6.7, 10, 13.3], ys: [10], radius: 0.9)
        case .grip:
            dots(context, xs: [7.4, 12.6], ys: [5, 10, 15], radius: 1.25)
        case .pip:
            rounded(context, CGRect(x: 2.6, y: 5.1, width: 14.8, height: 10.8), radius: 1.8)
            rounded(context, CGRect(x: 9.4, y: 7.1, width: 6, height: 4.4), radius: 0.8, filled: true)
        case .focus:
            line(context, [(4, 16), (16, 4)])
            line(context, [(4, 11), (4, 16), (9, 16)])
            line(context, [(11, 4), (16, 4), (16, 9)])
        case .terminal:
            rounded(context, CGRect(x: 2.7, y: 4.3, width: 14.6, height: 11.4), radius: 1.8)
            line(context, [(5.5, 12), (7.8, 10), (5.5, 8)])
            line(context, [(10.1, 8), (13.9, 8)])
        case .waveform:
            for (x, half): (CGFloat, CGFloat) in [(3.5, 2), (6.75, 4.5), (10, 6.7), (13.25, 4.5), (16.5, 2)] {
                line(context, [(x, 10 - half), (x, 10 + half)])
            }
        case .list:
            rounded(context, CGRect(x: 3, y: 4, width: 14, height: 12), radius: 1.8)
            for y: CGFloat in [7.3, 10, 12.7] {
                dots(context, xs: [6.5], ys: [y], radius: 0.65)
                line(context, [(9.1, y), (13.9, y)])
            }
        case .plus, .minus:
            line(context, [(4, 10), (16, 10)])
            if self == .plus { line(context, [(10, 4), (10, 16)]) }
        case .checkmark:
            line(context, [(4.2, 9.6), (8.1, 5.7), (15.8, 14.2)])
        case .refresh:
            context.addArc(center: CGPoint(x: 10, y: 10), radius: 6.3,
                           startAngle: 0.05, endAngle: 0.73, clockwise: true)
            context.strokePath()
            line(context, [(14.7, 17), (14.7, 14.2), (11.9, 14.2)])
        case .appearance:
            context.strokeEllipse(in: CGRect(x: 3.2, y: 3.2, width: 13.6, height: 13.6))
            context.addArc(center: CGPoint(x: 10, y: 10), radius: 6.15,
                           startAngle: .pi / 2, endAngle: 3 * .pi / 2, clockwise: false)
            context.closePath()
            context.fillPath()
        }
    }

    private func rounded(_ context: CGContext, _ rect: CGRect, radius: CGFloat, filled: Bool = false) {
        context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        if filled { context.fillPath() }
        else { context.strokePath() }
    }

    private func line(_ context: CGContext, _ points: [(CGFloat, CGFloat)], closed: Bool = false) {
        context.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
        if closed { context.closePath() }
        context.strokePath()
    }

    private func dots(_ context: CGContext, xs: [CGFloat], ys: [CGFloat], radius: CGFloat) {
        for x in xs {
            for y in ys {
                context.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
            }
        }
    }
}
