import Cocoa

final class WorkbenchScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    override func drawKnob() {
        let knob = rect(for: .knob)
        guard !knob.isEmpty else { return }
        let bar = NSRect(x: knob.midX - 2, y: knob.minY, width: 4, height: knob.height)
        WorkbenchChrome.muted.withAlphaComponent(0.60).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
    }
}

final class WorkspaceDivider: NSView {
    static let thickness: CGFloat = 12
    var onDrag: ((CGFloat) -> Void)?
    var onResizeEnd: (() -> Void)?
    var onReset: (() -> Void)?
    private var lastX: CGFloat?
    private var hover = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel(L("调整调试侧栏宽度"))
        toolTip = L("左右拖动调整侧栏宽度 · 双击恢复默认")
    }

    required init?(coder: NSCoder) { fatalError() }

    static func width(_ preferred: CGFloat?, available: CGFloat) -> CGFloat {
        let normal = min(720, max(330, floor(available * 0.54)))
        let maxWidth = max(1, min(1200, available - 285 - thickness))
        let minWidth = min(315, maxWidth)
        return min(maxWidth, max(minWidth, preferred ?? normal))
    }

    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onReset?(); return }
        window?.makeFirstResponder(self)
        lastX = event.locationInWindow.x
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let lastX else { return }
        self.lastX = event.locationInWindow.x
        onDrag?(lastX - event.locationInWindow.x)
    }

    override func mouseUp(with event: NSEvent) {
        if lastX != nil { onResizeEnd?() }
        lastX = nil
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: onDrag?(20)
        case 124: onDrag?(-20)
        default: super.keyDown(with: event); return
        }
        onResizeEnd?()
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = hover || lastX != nil || window?.firstResponder === self
        (active ? WorkbenchChrome.accent : WorkbenchChrome.muted).withAlphaComponent(active ? 0.75 : 0.30).setFill()
        let grip = NSRect(x: bounds.midX - 1.5, y: bounds.midY - 20, width: 3, height: 40)
        NSBezierPath(roundedRect: grip, xRadius: 1.5, yRadius: 1.5).fill()
    }
}
