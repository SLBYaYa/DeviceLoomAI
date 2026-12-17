import Cocoa

final class DeviceShortcuts: NSView {
    static let height: CGFloat = 36
    static let gap: CGFloat = 7
    static let reservedHeight: CGFloat = height + gap
    private static let buttonWidth: CGFloat = 34
    private static let inset: CGFloat = 5

    private weak var owner: SimTile?
    private let glass = WorkbenchGlass(radius: 18)
    private let rotate = WorkbenchButton()
    private let resources: WorkbenchButton
    private let preview = WorkbenchButton()
    private let shutdown = WorkbenchButton()
    private let isIOSSimulator: Bool
    private var buttons: [WorkbenchButton] = []
    var preferredWidth: CGFloat {
        CGFloat(buttons.count) * Self.buttonWidth + 2 * Self.inset
    }
    private var pendingHomeClick: DispatchWorkItem?

    init(owner: SimTile, resources: WorkbenchButton) {
        self.owner = owner
        self.resources = resources
        isIOSSimulator = owner.android == nil && owner.wiredIPhone == nil
        super.init(frame: .zero)
        let home = WorkbenchButton(symbol: "house", label: L("回到主屏幕"), target: self, action: #selector(goHome))
        home.setAccessibilityIdentifier("deviceHomeShortcut")
        if isIOSSimulator { home.toolTip = L("回到主屏幕 · 双击打开 App 切换器") }
        configure(rotate, symbol: "rectangle.portrait.rotate", label: L("旋转屏幕"), action: #selector(rotateScreen))
        rotate.setAccessibilityIdentifier("deviceRotate")
        configure(preview, symbol: "eye", label: L("暂停画面"), action: #selector(togglePreview))
        preview.setAccessibilityIdentifier("devicePreviewVisibility")
        configure(shutdown, symbol: "power", label: L("关闭模拟器"), action: #selector(shutDownDevice))
        shutdown.isDangerous = true
        shutdown.setAccessibilityIdentifier("deviceShutdown")
        buttons = (owner.wiredIPhone == nil ? [home, rotate] : []) + [preview, resources] + (owner.canShutDown ? [shutdown] : [])
        addSubview(glass)
        for button in buttons { addSubview(button) }
        showAnnotationMode(owner.isAnnotatingIssue)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        pendingHomeClick?.cancel()
    }

    override func layout() {
        super.layout()
        let buttonCount = CGFloat(buttons.count)
        let inset = min(Self.inset, bounds.width / 6)
        let available = bounds.width - 2 * inset
        let buttonWidth = max(1, min(Self.buttonWidth, floor(available / buttonCount)))
        let totalWidth = buttonWidth * buttonCount + 2 * inset
        glass.frame = NSRect(x: max(0, floor((bounds.width - totalWidth) / 2)), y: 0, width: totalWidth, height: Self.height)
        var x = glass.frame.minX + inset
        for button in buttons {
            button.frame = NSRect(x: x, y: 2, width: buttonWidth, height: Self.height - 4)
            x += buttonWidth
        }
    }

    func showShuttingDown(_ pending: Bool) {
        shutdown.isEnabled = !pending
        shutdown.image = WorkbenchChrome.icon(pending ? "hourglass" : "power")
        shutdown.toolTip = pending ? L("正在关闭模拟器") : L("关闭模拟器")
        shutdown.setAccessibilityLabel(shutdown.toolTip)
    }

    func showGeometryPending(_ pending: Bool) {
        rotate.isEnabled = !pending
    }

    func showAnnotationMode(_ active: Bool) {
        resources.isAccent = active
        resources.showsAccentBackground = active
        resources.toolTip = active ? L("点设备画面标注问题") : L("设备操作 · ") + (owner?.deviceName ?? "")
    }

    func showPreviewHidden(_ hidden: Bool) {
        let label = hidden ? L("恢复画面") : L("暂停画面")
        preview.image = WorkbenchChrome.icon(hidden ? "eye.slash" : "eye")
        preview.setAccessibilityLabel(label)
        preview.toolTip = label
    }

    private func configure(_ button: NSButton, symbol: String, label: String, action: Selector) {
        button.image = WorkbenchChrome.icon(symbol)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.target = self
        button.action = action
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    @objc private func goHome() {
        guard let owner else { return }
        guard isIOSSimulator, let event = NSApp.currentEvent, event.window === window,
              event.type == .leftMouseDown || event.type == .leftMouseUp else {
            owner.invokeDeviceShortcut("home")
            return
        }
        let doubleClick = event.clickCount == 2
        if doubleClick, let pendingHomeClick {
            pendingHomeClick.cancel()
            self.pendingHomeClick = nil
            owner.invokeDeviceShortcut("recents")
            return
        }
        if owner.pressSimulatorHome(recordAsRecents: doubleClick, replacesHome: doubleClick) { return }
        if doubleClick {
            owner.invokeDeviceShortcut("recents")
            return
        }
        let singleClick = DispatchWorkItem { [weak self, weak owner] in
            self?.pendingHomeClick = nil
            owner?.invokeDeviceShortcut("home")
        }
        pendingHomeClick?.cancel()
        pendingHomeClick = singleClick
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: singleClick)
    }
    @objc private func rotateScreen() { owner?.invokeDeviceShortcut("rotate") }
    @objc private func shutDownDevice() { owner?.invokeDeviceShortcut("shutdown") }
    @objc private func togglePreview() { owner?.togglePreviewVisibility() }
}
