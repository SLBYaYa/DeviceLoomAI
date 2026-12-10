import Cocoa

class IssuePanelSurface: NSView {
    static func color(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double(value >> 16) / 255,
                           green: Double(value >> 8 & 255) / 255,
                           blue: Double(value & 255) / 255, alpha: 1)
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.20
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 12, cornerHeight: 12, transform: nil)
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Self.color(0xFFFFFF, 0x252832).cgColor
            layer?.borderColor = Self.color(0xDEE3EE, 0x444A5A).cgColor
        }
    }
}

private final class IssueNoteView: NSTextView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            let origin = textContainerOrigin
            let padding = textContainer?.lineFragmentPadding ?? 0
            "描述这里的问题…".draw(at: CGPoint(x: origin.x + padding, y: origin.y), withAttributes: [
                .font: font ?? .systemFont(ofSize: 13), .foregroundColor: NSColor.placeholderTextColor
            ])
        }
    }

    var onCancel: (() -> Void)?
    var onConfirm: (() -> Void)?

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.keyCode == 36 {
            onConfirm?()
        } else {
            super.keyDown(with: event)
        }
    }
}

final class IssueAnnotationEditor: NSView, NSTextViewDelegate {
    private let surface = IssuePanelSurface()
    private let title = NSTextField(labelWithString: "标注问题")
    private let icon = NSImageView()
    private let note = IssueNoteView()
    private let field = NSScrollView()
    private let confirm = NSButton()
    private lazy var cancel = NSButton(title: "取消", target: self, action: #selector(close))
    private let status = NSTextField(labelWithString: "")
    private var viewport = CGRect.zero
    private var anchor = CGPoint.zero
    var onSave: ((String) -> Void)?
    var onClose: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        icon.image = NSImage(systemSymbolName: "bubble.left.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        icon.contentTintColor = IssuePanelSurface.color(0x2150E0, 0xADC0FF)
        note.setAccessibilityLabel("问题说明")
        note.delegate = self
        note.font = .systemFont(ofSize: 13)
        note.textColor = .labelColor
        note.insertionPointColor = .labelColor
        note.isRichText = false
        note.drawsBackground = false
        note.textContainerInset = NSSize(width: 5, height: 5)
        note.textContainer?.widthTracksTextView = true
        note.isVerticallyResizable = true
        note.autoresizingMask = [.width]
        note.onCancel = { [weak self] in self?.close() }
        note.onConfirm = { [weak self] in self?.save() }
        field.documentView = note
        field.drawsBackground = true
        field.hasVerticalScroller = true
        field.autohidesScrollers = true
        field.wantsLayer = true
        field.layer?.cornerRadius = 7
        field.layer?.borderWidth = 1

        confirm.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        confirm.imagePosition = .imageLeft
        confirm.imageHugsTitle = true
        confirm.isBordered = false
        confirm.setAccessibilityLabel("确认标注")
        confirm.toolTip = "确认标注"
        confirm.target = self
        confirm.action = #selector(save)
        confirm.wantsLayer = true
        confirm.layer?.cornerRadius = 7
        confirm.focusRingType = .exterior
        confirm.isEnabled = false
        cancel.isBordered = false
        cancel.font = .systemFont(ofSize: 12)
        cancel.contentTintColor = .secondaryLabelColor
        cancel.keyEquivalent = "\u{1b}"
        status.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        for view in [icon, title, field, confirm, cancel, status] { surface.addSubview(view) }
        addSubview(surface)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    func position(in viewport: CGRect, at anchor: CGPoint) {
        self.viewport = viewport
        self.anchor = anchor
        needsLayout = true
        needsDisplay = true
    }

    func startEditing() { window?.makeFirstResponder(note) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func layout() {
        super.layout()
        let available = bounds.insetBy(dx: 9, dy: 8)
        guard available.width > 0, available.height > 0 else { return }
        let useScreenWidth = viewport.width >= 208
        let horizontal = useScreenWidth ? viewport.insetBy(dx: 10, dy: 0).intersection(available) : available
        let width = min(horizontal.width, 278)
        let height = min(135, available.height)
        let preferredY = anchor.y >= viewport.midY ? anchor.y - height - 13 : anchor.y + 13
        let alternateY = anchor.y >= viewport.midY ? anchor.y + 13 : anchor.y - height - 13
        let vertical = viewport.insetBy(dx: 0, dy: 10).intersection(available)
        let fitsScreen = vertical.height >= height
        func fits(_ y: CGFloat, in region: CGRect) -> Bool { y >= region.minY && y + height <= region.maxY }
        let region = fitsScreen ? vertical : available
        let idealY = fits(preferredY, in: region) ? preferredY : (fits(alternateY, in: region) ? alternateY : preferredY)
        let y = min(region.maxY - height, max(region.minY, idealY))
        let x = min(horizontal.maxX - width, max(horizontal.minX, anchor.x - width / 2))
        surface.frame = CGRect(x: x, y: y, width: width, height: height).integral
        let w = surface.bounds.width, h = surface.bounds.height
        icon.frame = CGRect(x: 12, y: h - 30, width: 15, height: 17)
        title.frame = CGRect(x: 34, y: h - 30, width: w - 46, height: 17)
        field.frame = CGRect(x: 11, y: 44, width: w - 22, height: max(18, h - 83))
        let confirmWidth: CGFloat = w < 190 ? 34 : 66
        confirm.imagePosition = w < 190 ? .imageOnly : .imageLeft
        confirm.frame = CGRect(x: w - confirmWidth - 11, y: 10, width: confirmWidth, height: 26)
        cancel.frame = CGRect(x: confirm.frame.minX - 39, y: 10, width: 37, height: 26)
        status.frame = CGRect(x: 12, y: 15, width: max(0, cancel.frame.minX - 16), height: 15)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let bubble = surface.frame
        guard !bubble.isEmpty, !bubble.contains(anchor) else { return }
        let leader = NSBezierPath()
        leader.move(to: anchor)
        leader.line(to: CGPoint(x: min(bubble.maxX - 14, max(bubble.minX + 14, anchor.x)),
                                y: anchor.y > bubble.midY ? bubble.maxY : bubble.minY))
        leader.lineWidth = 1.5
        IssueAnnotation.markerColor.setStroke()
        leader.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func textDidChange(_ notification: Notification) { updateConfirmation() }

    private func updateConfirmation() {
        let count = note.string.trimmingCharacters(in: .whitespacesAndNewlines).count
        confirm.isEnabled = (1...IssueAnnotation.maximumLength).contains(count)
        status.stringValue = count >= 100 ? "\(count)/\(IssueAnnotation.maximumLength)" : ""
        status.textColor = count > IssueAnnotation.maximumLength ? .systemRed : .secondaryLabelColor
        note.needsDisplay = true
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            field.backgroundColor = IssuePanelSurface.color(0xF3F5FA, 0x1A1D25)
            field.layer?.borderColor = IssuePanelSurface.color(0xE5EAF4, 0x3D4351).cgColor
            let tint = confirm.isEnabled ? NSColor.white : NSColor.tertiaryLabelColor
            confirm.attributedTitle = NSAttributedString(string: "保存", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: tint
            ])
            confirm.contentTintColor = tint
            confirm.layer?.backgroundColor = (confirm.isEnabled ? IssueAnnotation.markerColor :
                IssuePanelSurface.color(0xEEF1F6, 0x343845)).cgColor
        }
    }

    func saving() {
        note.isEditable = false
        confirm.isEnabled = false
        cancel.isEnabled = false
        status.stringValue = "正在保存…"
        updateColors()
    }

    func failed() {
        note.isEditable = true
        cancel.isEnabled = true
        updateConfirmation()
        status.stringValue = "保存失败，请重试"
        status.textColor = .systemRed
        startEditing()
    }

    @objc func close() {
        removeFromSuperview()
        let completion = onClose
        onClose = nil
        completion?()
    }

    @objc private func save() {
        guard confirm.isEnabled else { return }
        onSave?(note.string)
    }
}
