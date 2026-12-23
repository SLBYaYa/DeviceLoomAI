import Cocoa

final class FoldPostureBar: NSView {
    private let glass = WorkbenchGlass(radius: 14)
    private let selection = NSView()
    private var buttons: [WorkbenchButton] = []
    private var highlightedIndex = -1
    var onSelect: ((String) -> Void)?
    var compact = false {
        didSet { if oldValue != compact { invalidateIntrinsicContentSize() } }
    }
    override var intrinsicContentSize: NSSize { NSSize(width: compact ? 78 : 96, height: 28) }

    init() {
        super.init(frame: .zero)
        setAccessibilityIdentifier("deviceFoldPosture")
        setAccessibilityLabel(L("折叠姿态"))
        setAccessibilityRole(.radioGroup)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(glass)
        selection.wantsLayer = true
        selection.layer?.cornerRadius = 12
        selection.isHidden = true
        addSubview(selection)
        updateColor()
        let symbols: [WorkbenchGlyph] = [.foldClosed, .foldHalfOpen, .foldOpen]
        for (index, symbol) in symbols.enumerated() {
            let button = WorkbenchButton(symbol: symbol.rawValue, label: LabHinge.titles[index],
                                         target: self, action: #selector(choose(_:)))
            button.tag = index
            button.layer?.cornerRadius = 12
            button.setAccessibilityIdentifier("deviceFold." + LabHinge.keys[index])
            button.setAccessibilityRole(.radioButton)
            buttons.append(button)
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func choose(_ sender: NSButton) {
        guard sender.isEnabled else { return }
        onSelect?(LabHinge.keys[sender.tag])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            selection.layer?.backgroundColor = WorkbenchChrome.accentFill.withAlphaComponent(0.92).cgColor
        }
    }

    override func layout() {
        super.layout()
        glass.frame = bounds
        let width = (bounds.width - 6) / CGFloat(buttons.count)
        for button in buttons {
            button.frame = NSRect(x: 3 + CGFloat(button.tag) * width, y: 2, width: width, height: 24)
        }
        if buttons.indices.contains(highlightedIndex) { selection.frame = buttons[highlightedIndex].frame }
    }

    // Slide on dispatch. Only a confirmed device posture is selected for accessibility.
    func show(_ pose: String?, pending: String? = nil, busy: Bool = false) {
        let confirmed = LabHinge.index(pose)
        let next = LabHinge.index(pending ?? pose)
        for button in buttons {
            button.isEnabled = !busy || pending != nil
            button.isAccent = button.tag == next
            button.setAccessibilityValue(button.tag == confirmed ? 1 : 0)
        }
        let previous = highlightedIndex
        highlightedIndex = next
        selection.isHidden = !buttons.indices.contains(next)
        selection.layer?.removeAnimation(forKey: "posturePending")
        guard !selection.isHidden, let layer = selection.layer else { return }
        let motion = window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let destination = buttons[next].frame
        if previous != next {
            let offset = selection.frame.midX - destination.midX
            selection.frame = destination
            if motion && previous >= 0 && offset != 0 {
                let slide = CABasicAnimation(keyPath: "transform.translation.x")
                slide.fromValue = offset
                slide.toValue = 0
                slide.duration = 0.19
                slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(slide, forKey: "postureSlide")
            }
        }
        if pending != nil && motion {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0.48
            pulse.duration = 0.48
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(pulse, forKey: "posturePending")
        }
    }
}

final class DeviceShortcuts: NSView {
    static let height: CGFloat = 36
    static let gap: CGFloat = 7
    static let reservedHeight: CGFloat = height + gap
    private static let buttonWidth: CGFloat = 34
    private static let inset: CGFloat = 5

    private weak var owner: SimTile?
    private let glass = WorkbenchGlass(radius: 18)
    private let rotate = WorkbenchButton()
    private let annotate = WorkbenchButton()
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
        isIOSSimulator = owner.android == nil && owner.wiredIPhone == nil
        super.init(frame: .zero)
        let home = WorkbenchButton(symbol: "house", label: L("回到主屏幕"), target: self, action: #selector(goHome))
        home.setAccessibilityIdentifier("deviceHomeShortcut")
        if isIOSSimulator { home.toolTip = L("回到主屏幕 · 双击打开 App 切换器") }
        configure(rotate, symbol: "rectangle.portrait.rotate", label: L("旋转屏幕"), action: #selector(rotateScreen))
        rotate.setAccessibilityIdentifier("deviceRotate")
        configure(preview, symbol: "eye", label: L("暂停画面"), action: #selector(togglePreview))
        preview.setAccessibilityIdentifier("devicePreviewVisibility")
        configure(annotate, symbol: "ellipsis.bubble", label: L("标注问题"), action: #selector(toggleAnnotation))
        annotate.setAccessibilityIdentifier("deviceAnnotateIssue")
        resources.toolTip = L("设备操作 · ") + owner.deviceName
        configure(shutdown, symbol: "power", label: L("关闭模拟器"), action: #selector(shutDownDevice))
        shutdown.isDangerous = true
        shutdown.setAccessibilityIdentifier("deviceShutdown")
        buttons = (owner.wiredIPhone == nil ? [home, rotate] : []) + [preview, annotate, resources] + (owner.canShutDown ? [shutdown] : [])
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
        annotate.isAccent = active
        annotate.showsAccentBackground = active
        annotate.setAccessibilityLabel(active ? L("退出标注模式") : L("标注问题"))
        annotate.toolTip = active ? L("点设备画面标注问题") : L("标注问题")
    }

    func showPreviewHidden(_ hidden: Bool) {
        annotate.isEnabled = !hidden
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
    @objc private func toggleAnnotation() { owner?.toggleIssueAnnotation() }
}
