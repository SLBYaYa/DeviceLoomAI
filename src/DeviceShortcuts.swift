import Cocoa

final class DeviceShortcuts: NSView {
    static let width: CGFloat = 154
    static let height: CGFloat = 32
    static let gap: CGFloat = 7
    static let reservedHeight: CGFloat = height + gap

    private weak var owner: SimTile?
    private let group = NSView()
    private let row = NSStackView()
    private let record = NSButton()
    private let rotate = NSButton()
    private let screenshotOnly: Bool

    init(owner: SimTile) {
        self.owner = owner
        screenshotOnly = owner.wiredIPhone != nil
        super.init(frame: .zero)
        let home = makeButton(symbol: "square.grid.3x3.fill", label: "回到主屏幕", action: #selector(goHome))
        let capture = makeButton(symbol: "camera", label: "保存截图", action: #selector(screenshot))
        configure(record, symbol: "record.circle", label: "开始录屏", action: #selector(recordScreen))
        configure(rotate, symbol: "rectangle.portrait.rotate", label: "旋转屏幕", action: #selector(rotateScreen))
        row.orientation = .horizontal
        row.spacing = 0
        row.alignment = .centerY
        row.distribution = .fillEqually
        for button in screenshotOnly ? [capture] : [home, capture, record] {
            row.addArrangedSubview(button)
            button.heightAnchor.constraint(equalToConstant: Self.height - 4).isActive = true
        }
        rotate.isHidden = screenshotOnly
        for view in [group, rotate] {
            view.wantsLayer = true
            view.layer?.cornerRadius = Self.height / 2
            view.layer?.borderWidth = 1
            addSubview(view)
        }
        group.addSubview(row)
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let width: CGFloat = screenshotOnly ? 40 : bounds.width - Self.height - 8
        group.frame = NSRect(x: screenshotOnly ? bounds.midX - width / 2 : 0, y: 0, width: width, height: Self.height)
        row.frame = group.bounds.insetBy(dx: 3, dy: 2)
        rotate.frame = NSRect(x: bounds.width - Self.height, y: 0, width: Self.height, height: Self.height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    func showRecording(_ active: Bool) {
        let label = active ? "停止录屏" : "开始录屏"
        record.image = icon(active ? "stop.circle.fill" : "record.circle")
        record.contentTintColor = active ? .systemRed : nil
        record.setAccessibilityLabel(label)
        record.toolTip = label
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for view in [group, rotate] {
                view.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
                view.layer?.borderColor = NSColor.separatorColor.cgColor
            }
        }
    }

    private func icon(_ symbol: String) -> NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
    }

    private func configure(_ button: NSButton, symbol: String, label: String, action: Selector) {
        button.image = icon(symbol)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.target = self
        button.action = action
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    private func makeButton(symbol: String, label: String, action: Selector) -> NSButton {
        let button = NSButton()
        configure(button, symbol: symbol, label: label, action: action)
        return button
    }

    @objc private func goHome() { owner?.invokeDeviceShortcut("home") }
    @objc private func screenshot() { owner?.invokeDeviceShortcut("screenshot") }
    @objc private func recordScreen() { owner?.invokeDeviceShortcut("record") }
    @objc private func rotateScreen() { owner?.invokeDeviceShortcut("rotate") }
}
