import Cocoa

/// Feedback stays above the live surface, never in screenshots or input coordinates.
@MainActor final class DeviceMotion {
    private let seam = CAGradientLayer()
    private let badge = CALayer()
    private let label = CATextLayer()
    private var dismissal: DispatchWorkItem?
    private var vertical = true
    private var half = false
    private var animated: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func install(on layer: CALayer?) {
        seam.colors = [NSColor.clear, .black.withAlphaComponent(0.14), .black.withAlphaComponent(0.38),
                       .white.withAlphaComponent(0.17), .clear].map { $0.cgColor }
        seam.locations = [0, 0.39, 0.50, 0.56, 1]
        seam.opacity = 0
        seam.zPosition = 0.3
        badge.backgroundColor = NSColor(white: 0.08, alpha: 0.86).cgColor
        badge.borderColor = NSColor(white: 1, alpha: 0.24).cgColor
        badge.borderWidth = 0.8
        badge.cornerRadius = 14
        badge.opacity = 0
        badge.zPosition = 2
        label.foregroundColor = NSColor.white.cgColor
        label.alignmentMode = .center
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.fontSize = 12
        badge.addSublayer(label)
        layer?.addSublayer(seam)
        layer?.addSublayer(badge)
    }

    func layout(in bounds: CGRect, scale: CGFloat) {
        vertical = bounds.height < bounds.width * 1.12
        let width = min(140, max(0, bounds.width - 12))
        label.contentsScale = scale
        badge.frame = CGRect(x: bounds.midX - width / 2, y: bounds.maxY - 46, width: width, height: 28)
        label.frame = CGRect(x: 0, y: 5, width: width, height: 17)
        let beam = min(44, min(bounds.width, bounds.height) * 0.11)
        seam.frame = vertical ? CGRect(x: bounds.midX - beam/2, y: 0, width: beam, height: bounds.height)
                              : CGRect(x: 0, y: bounds.midY - beam/2, width: bounds.width, height: beam)
        seam.startPoint = vertical ? CGPoint(x: 0, y: 0.5) : CGPoint(x: 0.5, y: 0)
        seam.endPoint = vertical ? CGPoint(x: 1, y: 0.5) : CGPoint(x: 0.5, y: 1)
    }

    func rotate(_ layer: CALayer?, from old: CGSize, to size: CGSize, turns: Int) {
        guard animated, let layer, abs(turns) % 2 == 1, min(old.width, old.height, size.width, size.height) > 0 else { return }
        // AppKit may anchor a backing layer at a corner. Keep the screen center
        // fixed throughout the turn without modifying the live view's geometry.
        let offset = CGPoint(x: (0.5 - layer.anchorPoint.x) * size.width,
                             y: (0.5 - layer.anchorPoint.y) * size.height)
        let angle = (turns + 4) % 4 == 1 ? CGFloat.pi / 2 : -CGFloat.pi / 2
        let initial = min(old.width / size.height, old.height / size.width)
        let spin = CAKeyframeAnimation(keyPath: "transform")
        spin.values = (0...20).map { step in
            let remaining = 1 - CGFloat(step) / 20
            let zoom = 1 + (initial - 1) * remaining
            var matrix = CATransform3DMakeTranslation(offset.x, offset.y, 0)
            matrix = CATransform3DRotate(matrix, angle * remaining, 0, 0, 1)
            matrix = CATransform3DScale(matrix, zoom, zoom, 1)
            matrix = CATransform3DTranslate(matrix, -offset.x, -offset.y, 0)
            return NSValue(caTransform3D: matrix)
        }
        spin.isAdditive = true
        spin.duration = 0.26
        spin.timingFunction = CAMediaTimingFunction(controlPoints: 0.24, 0.85, 0.27, 1)
        layer.add(spin, forKey: "deviceRotation")
    }

    func setPose(_ pose: String?) {
        half = pose == "half-open"
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        seam.opacity = half ? 0.58 : 0
        CATransaction.commit()
    }

    func begin(_ pose: String?) {
        let names = ["closed": L("正在合上…"), "half-open": L("正在半开…"), "open": L("正在展开…")]
        display(pose.flatMap { names[$0] } ?? L("正在旋转…"), pending: true)
        guard animated, pose != nil else { return }
        let flash = CAKeyframeAnimation(keyPath: "opacity")
        flash.values = [seam.opacity, 1, 0.52, seam.opacity]
        flash.duration = 0.46
        seam.add(flash, forKey: "hinge")
        let sweep = CABasicAnimation(keyPath: vertical ? "transform.scale.x" : "transform.scale.y")
        sweep.fromValue = pose == "open" ? 5 : 0.15
        sweep.toValue = 1
        sweep.duration = 0.36
        sweep.timingFunction = CAMediaTimingFunction(name: .easeOut)
        seam.add(sweep, forKey: "sweep")
    }

    func finish(_ pose: String?, angle: Double?, success: Bool) {
        let index = LabHinge.index(pose)
        let degrees = angle.map { String(format: " · %.0f°", $0) } ?? ""
        let title = index < 0 ? L("已旋转") : LabHinge.titles[index] + degrees
        display(success ? title : L("切换失败"), pending: false)
    }

    func issueSaved(_ number: Int) {
        display(L("已保存 #\(number)"), pending: false, duration: 2.5)
    }

    private func display(_ text: String, pending: Bool, duration: Double = 1.15) {
        dismissal?.cancel()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        label.string = text
        badge.opacity = 1
        CATransaction.commit()
        if animated {
            let appear = CABasicAnimation(keyPath: "transform.translation.y")
            appear.fromValue = pending ? 6 : 2
            appear.toValue = 0
            appear.duration = 0.16
            badge.add(appear, forKey: "appear")
        }
        let hide = DispatchWorkItem { [weak self] in self?.badge.opacity = 0 }
        dismissal = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + (pending ? 12 : duration), execute: hide)
    }
}
