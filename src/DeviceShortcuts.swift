import Cocoa

final class DeviceShortcuts: NSView {
    static let width: CGFloat = 186
    static let height: CGFloat = 32
    static let gap: CGFloat = 7
    static let reservedHeight: CGFloat = height + gap

    private weak var owner: SimTile?
    private let group = NSView()
    private let row = NSStackView()
    private let record = NSButton()
    private let rotate = NSButton()
    private let agent = NSButton()
    private let screenshotOnly: Bool

    init(owner: SimTile) {
        self.owner = owner
        screenshotOnly = owner.wiredIPhone != nil
        super.init(frame: .zero)
        let home = makeButton(symbol: "square.grid.3x3.fill", label: "回到主屏幕", action: #selector(goHome))
        let capture = makeButton(symbol: "camera", label: "保存截图", action: #selector(screenshot))
        configure(record, symbol: "record.circle", label: "开始录屏", action: #selector(recordScreen))
        configure(rotate, symbol: "rectangle.portrait.rotate", label: "旋转屏幕", action: #selector(rotateScreen))
        configure(agent, symbol: "ellipsis.bubble", label: "Agent", action: #selector(openAgentMenu))
        row.orientation = .horizontal
        row.spacing = 0
        row.alignment = .centerY
        row.distribution = .fillEqually
        for button in screenshotOnly ? [capture] : [home, capture, record] {
            row.addArrangedSubview(button)
            button.heightAnchor.constraint(equalToConstant: Self.height - 4).isActive = true
        }
        rotate.isHidden = screenshotOnly
        for view in [group, rotate, agent] {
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
        let width: CGFloat = screenshotOnly ? 40 : bounds.width - 2 * (Self.height + 7)
        let start = screenshotOnly ? (bounds.width - width - Self.height - 7) / 2 : 0
        group.frame = NSRect(x: start, y: 0, width: width, height: Self.height)
        row.frame = group.bounds.insetBy(dx: 3, dy: 2)
        rotate.frame = NSRect(x: group.frame.maxX + 7, y: 0, width: Self.height, height: Self.height)
        agent.frame = NSRect(x: (screenshotOnly ? group.frame.maxX : rotate.frame.maxX) + 7,
                             y: 0, width: Self.height, height: Self.height)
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

    func showAnnotationMode(_ active: Bool) {
        agent.image = icon(active ? "ellipsis.bubble.fill" : "ellipsis.bubble")
        agent.contentTintColor = active ? .controlAccentColor : nil
        agent.toolTip = active ? "点设备画面标注问题" : "Agent · 问题标注与问题清单"
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for view in [group, rotate, agent] {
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

    @objc private func openAgentMenu() {
        let menu = NSMenu()
        let title = owner?.isAnnotatingIssue == true ? "退出标注模式" : "标注问题"
        menu.addItem(withTitle: title, action: #selector(toggleAnnotation), keyEquivalent: "").target = self
        menu.addItem(withTitle: "查看全部问题", action: #selector(openIssueList), keyEquivalent: "").target = self
        menu.popUp(positioning: nil, at: NSPoint(x: agent.frame.minX, y: agent.frame.maxY), in: self)
    }

    @objc private func toggleAnnotation() { owner?.toggleIssueAnnotation() }
    @objc private func openIssueList() { IssueInbox.shared.show() }
}
