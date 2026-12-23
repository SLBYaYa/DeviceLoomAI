import AppKit

enum WorkbenchChrome {
    static let iconSize: CGFloat = 15
    static let iconBox = NSSize(width: 20, height: 20)
    static let labelFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    static let ink = IssuePanelSurface.color(0x293549, 0xE5EAF4)
    static let muted = IssuePanelSurface.color(0x53627A, 0xB3C1D5)
    static let accent = IssuePanelSurface.color(0x2455BB, 0xA9C5FF)
    static let accentFill = IssuePanelSurface.color(0xDCE8FF, 0x34496C)
    static let tint = IssuePanelSurface.color(0xEDF3FF, 0x303749)
    static let danger = IssuePanelSurface.color(0xB42339, 0xFF9DAA)
    static let dangerFill = IssuePanelSurface.color(0xFCE4E8, 0x522E38)
    private static var icons: [String: NSImage] = [:]

    static func icon(_ symbol: String) -> NSImage? {
        if let image = icons[symbol] { return image }
        if let glyph = WorkbenchGlyph(rawValue: symbol) {
            let image = NSImage(size: iconBox, flipped: false) { _ in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                context.saveGState()
                glyph.draw(in: context)
                context.restoreGState()
                return true
            }
            image.isTemplate = true
            icons[symbol] = image
            return image
        }
        guard !symbol.isEmpty, let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: iconSize, weight: .medium, scale: .medium)) else { return nil }
        let image = NSImage(size: iconBox, flipped: false) { bounds in
            let scale = min(1, bounds.width / glyph.size.width, bounds.height / glyph.size.height)
            let size = NSSize(width: glyph.size.width * scale, height: glyph.size.height * scale)
            let rect = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                              width: size.width, height: size.height)
            glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        image.isTemplate = true
        icons[symbol] = image
        return image
    }

    static func styleMenu(_ menu: NSPopUpButton) {
        menu.isBordered = false
        menu.controlSize = .regular
        menu.font = labelFont
        menu.cell?.lineBreakMode = .byTruncatingTail
    }

    static func group(_ controls: [NSView], height: CGFloat = 40) -> NSView {
        let container = NSView()
        let glass = WorkbenchGlass(radius: min(15, height / 2))
        let row = NSStackView(views: controls)
        row.spacing = 2
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(glass)
        container.addSubview(row)
        glass.autoresizingMask = [.width, .height]
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
            row.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3),
            container.heightAnchor.constraint(equalToConstant: height),
        ])
        return container
    }
}

final class WorkbenchGlass: NSView {
    init(radius: CGFloat) {
        super.init(frame: .zero)
        let surface: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = radius
            glass.tintColor = WorkbenchChrome.tint.withAlphaComponent(0.26)
            glass.contentView = NSView()
            surface = glass
        } else {
            let glass = NSVisualEffectView()
            glass.material = .popover
            glass.blendingMode = .withinWindow
            glass.wantsLayer = true
            glass.layer?.cornerRadius = radius
            glass.layer?.masksToBounds = true
            glass.layer?.borderWidth = 1
            surface = glass
        }
        addSubview(surface)
        surface.autoresizingMask = [.width, .height]
        refreshBorder()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        subviews.first?.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBorder()
    }

    private func refreshBorder() {
        guard let glass = subviews.first as? NSVisualEffectView else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            glass.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

final class WorkbenchButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !isDangerous }
    var isAccent = false {
        didSet { if oldValue != isAccent { updateTint() } }
    }
    var showsAccentBackground = false {
        didSet { if oldValue != showsAccentBackground { updateBackground() } }
    }
    var statusTintColor: NSColor? {
        didSet { updateTint() }
    }
    var isDangerous = false
    private var hovered = false
    private var hoverArea: NSTrackingArea?

    init(symbol: String = "", title: String = "", label: String = "", target: AnyObject? = nil, action: Selector? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        isBordered = false
        imageHugsTitle = true
        font = WorkbenchChrome.labelFont
        self.title = title
        self.image = WorkbenchChrome.icon(symbol)
        imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        self.target = target
        self.action = action
        setAccessibilityLabel(label)
        toolTip = label
        updateTint()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isEnabled: Bool {
        didSet { if oldValue != isEnabled { updateBackground() } }
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        updateBackground()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateTint()
        updateBackground()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        updateTint()
        updateBackground()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
    }

    private func updateBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let hoverFill = isDangerous ? WorkbenchChrome.dangerFill : WorkbenchChrome.accentFill
            let fill: NSColor
            if isEnabled && isHighlighted {
                fill = hoverFill.withAlphaComponent(0.88)
            } else if isEnabled && hovered {
                fill = hoverFill.withAlphaComponent(0.60)
            } else {
                fill = showsAccentBackground ? WorkbenchChrome.accentFill.withAlphaComponent(0.68) : .clear
            }
            layer?.backgroundColor = fill.cgColor
        }
    }

    private func updateTint() {
        contentTintColor = statusTintColor ?? (isDangerous && hovered ? WorkbenchChrome.danger : isAccent ? WorkbenchChrome.accent : WorkbenchChrome.ink)
    }
}
