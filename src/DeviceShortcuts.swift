import Cocoa

final class DeviceShortcuts: NSView {
    static let height: CGFloat = 36
    static let gap: CGFloat = 7
    static let reservedHeight: CGFloat = height + gap
    private static let buttonWidth: CGFloat = 34

    private weak var owner: SimTile?
    private let glass = WorkbenchGlass(radius: 18)
    private let divider = NSBox()
    private let record = WorkbenchButton()
    private let rotate = WorkbenchButton()
    private let agent = WorkbenchButton()
    private let hotRefresh = WorkbenchButton()
    private let preview = WorkbenchButton()
    private let shutdown = WorkbenchButton()
    private let screenshotOnly: Bool
    private let supportsHotRefresh: Bool
    private let supportsShutdown: Bool
    private var primaryButtons: [WorkbenchButton] = []
    private var accessoryButtons: [WorkbenchButton] {
        (screenshotOnly ? [] : [rotate]) + [preview, agent] + (supportsShutdown ? [shutdown] : [])
    }
    var preferredWidth: CGFloat {
        CGFloat(primaryButtons.count + accessoryButtons.count) * Self.buttonWidth + 20
    }
    private var agentActions: IssuePanelSurface?
    private var eventMonitor: Any?
    private var pendingHomeClick: DispatchWorkItem?

    init(owner: SimTile) {
        self.owner = owner
        screenshotOnly = owner.wiredIPhone != nil
        supportsHotRefresh = owner.android == nil && owner.wiredIPhone == nil
        supportsShutdown = owner.canShutDown
        super.init(frame: .zero)
        let home = WorkbenchButton(symbol: "square.grid.2x2", label: "回到主屏幕", target: self, action: #selector(goHome))
        home.setAccessibilityIdentifier("deviceHomeShortcut")
        if supportsHotRefresh { home.toolTip = "回到主屏幕 · 双击打开 App 切换器" }
        let capture = WorkbenchButton(symbol: "camera", label: "保存截图", target: self, action: #selector(screenshot))
        capture.setAccessibilityIdentifier("deviceScreenshot")
        configure(record, symbol: "record.circle", label: "开始录屏", action: #selector(recordScreen))
        record.setAccessibilityIdentifier("deviceRecording")
        configure(rotate, symbol: "rectangle.portrait.rotate", label: "旋转屏幕", action: #selector(rotateScreen))
        configure(agent, symbol: "ellipsis.bubble", label: "Agent", action: #selector(openAgentMenu))
        agent.setAccessibilityIdentifier("deviceAgentShortcut")
        configure(hotRefresh, symbol: "bolt", label: "热刷新", action: #selector(refreshCode))
        hotRefresh.setAccessibilityIdentifier("nativeHotRefresh")
        preview.title = ""
        configure(preview, symbol: "eye", label: "暂停画面", action: #selector(togglePreview))
        preview.setAccessibilityIdentifier("devicePreviewVisibility")
        configure(shutdown, symbol: "power", label: "关闭模拟器", action: #selector(shutDownDevice))
        shutdown.isDangerous = true
        shutdown.setAccessibilityIdentifier("deviceShutdown")
        shutdown.isHidden = !supportsShutdown
        primaryButtons = screenshotOnly ? [capture] : supportsHotRefresh ? [home, hotRefresh, record, capture] : [home, record, capture]
        rotate.isHidden = screenshotOnly
        divider.boxType = .separator
        addSubview(glass)
        addSubview(divider)
        for button in primaryButtons + [rotate, preview, agent, shutdown] { addSubview(button) }
        showAnnotationMode(owner.isAnnotatingIssue)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        pendingHomeClick?.cancel()
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
    }

    override func layout() {
        super.layout()
        let accessories = accessoryButtons
        let buttonCount = CGFloat(primaryButtons.count + accessories.count)
        let dividerGap: CGFloat = bounds.width >= 180 ? 10 : 6
        let inset: CGFloat = bounds.width >= 180 ? 5 : 3
        let available = bounds.width - 2 * inset - dividerGap
        let buttonWidth = max(1, min(Self.buttonWidth, floor(available / buttonCount)))
        let totalWidth = buttonWidth * buttonCount + dividerGap + 2 * inset
        glass.frame = NSRect(x: max(0, floor((bounds.width - totalWidth) / 2)), y: 0, width: totalWidth, height: Self.height)
        var x = glass.frame.minX + inset
        for button in primaryButtons {
            button.frame = NSRect(x: x, y: 2, width: buttonWidth, height: Self.height - 4)
            x += buttonWidth
        }
        divider.frame = NSRect(x: x + floor(dividerGap / 2), y: 9, width: 1, height: Self.height - 18)
        x += dividerGap
        for button in accessories {
            button.frame = NSRect(x: x, y: 2, width: buttonWidth, height: Self.height - 4)
            x += buttonWidth
        }
        placeAgentActions()
    }

    func showRecording(_ active: Bool) {
        let label = active ? "停止录屏" : "开始录屏"
        record.image = WorkbenchChrome.icon(active ? "stop.circle.fill" : "record.circle")
        record.statusTintColor = active ? WorkbenchChrome.danger : nil
        record.setAccessibilityLabel(label)
        record.toolTip = label
    }

    func showShuttingDown(_ pending: Bool) {
        shutdown.isEnabled = !pending
        shutdown.image = WorkbenchChrome.icon(pending ? "hourglass" : "power")
        shutdown.toolTip = pending ? "正在关闭模拟器" : "关闭模拟器"
        shutdown.setAccessibilityLabel(shutdown.toolTip)
    }

    func showAnnotationMode(_ active: Bool) {
        agent.isAccent = active
        agent.showsAccentBackground = active
        agent.toolTip = active ? "点设备画面标注问题" : "Agent · 问题标注与问题清单"
    }

    func showPreviewHidden(_ hidden: Bool) {
        let label = hidden ? "恢复画面" : "暂停画面"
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
        guard supportsHotRefresh, let event = NSApp.currentEvent, event.window === window,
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
    @objc private func screenshot() { owner?.invokeDeviceShortcut("screenshot") }
    @objc private func recordScreen() { owner?.invokeDeviceShortcut("record") }
    @objc private func rotateScreen() { owner?.invokeDeviceShortcut("rotate") }
    @objc private func shutDownDevice() { owner?.invokeDeviceShortcut("shutdown") }
    @objc private func togglePreview() { owner?.togglePreviewVisibility() }

    @objc private func refreshCode() {
        guard let owner, hotRefresh.isEnabled else { return }
        let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let python = root.appendingPathComponent("build/agent-venv/bin/python")
        let script = root.appendingPathComponent("agent/ci.py")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            owner.presentError(DeviceTools.failure("请先在 DeviceLoomAI 项目目录运行 ./scripts/setup.sh。"))
            return
        }
        let device = owner.udid
        hotRefresh.isEnabled = false
        hotRefresh.image = WorkbenchChrome.icon("hourglass")
        hotRefresh.toolTip = "正在刷新"
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak owner] in
            let result = Result {
                let data = try DeviceTools.run(python.path, [script.path, "refresh", "--device", device])
                return try JSONDecoder().decode(RefreshResult.self, from: data)
            }
            DispatchQueue.main.async {
                guard let self, let owner else { return }
                self.hotRefresh.isEnabled = true
                self.hotRefresh.image = WorkbenchChrome.icon("bolt")
                switch result {
                case .failure(let error):
                    self.hotRefresh.toolTip = "热刷新失败"
                    owner.presentError(error)
                case .success(let result):
                    let duration = result.duration_ms.map { " · " + String(format: "%.1f 秒", Double($0) / 1000) } ?? ""
                    switch result.mode {
                    case "hot_reload": self.hotRefresh.toolTip = "已热更新 · App 继续运行" + duration
                    case "layout_refresh": self.hotRefresh.toolTip = "已刷新当前界面" + duration
                    case "incremental_build": self.hotRefresh.toolTip = "已增量构建并启动 App" + duration
                    case "superseded": self.hotRefresh.toolTip = "检测到新的保存 · 点击刷新最新版本"
                    case "setup":
                        self.hotRefresh.toolTip = "先构建并启动 Xcode 工程"
                        owner.setupNativeRefresh()
                    default:
                        self.hotRefresh.toolTip = "需要重新构建"
                        let detail = result.custom_build == true ? "当前 App 由项目自己的构建命令启动，请使用同一流程重新构建。" :
                            (result.reason ?? "热刷新未完成")
                        owner.presentError(DeviceTools.failure(detail))
                    }
                }
            }
        }
    }

    private struct RefreshResult: Decodable {
        let mode: String
        let reason: String?
        let custom_build: Bool?
        let duration_ms: Int?
    }

    @objc private func openAgentMenu() {
        if agentActions != nil {
            hideAgentActions()
            return
        }
        guard let owner else { return }
        let panel = IssuePanelSurface()
        let active = owner.isAnnotatingIssue
        let mark = ActionRow(title: active ? "退出标注模式" : "标注问题",
                             symbol: active ? "xmark.circle" : "mappin.circle",
                             target: self, action: #selector(toggleAnnotation))
        let all = ActionRow(title: "查看全部问题", symbol: "list.bullet.rectangle",
                            target: self, action: #selector(openIssueList))
        for row in [all, mark] { panel.addSubview(row) }
        agentActions = panel
        owner.addSubview(panel)
        placeAgentActions()
        let trigger = NSApp.currentEvent?.type
        if trigger == .keyDown || trigger == .keyUp {
            window?.makeFirstResponder(mark)
        }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, let panel = self.agentActions else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self.hideAgentActions()
                    self.window?.makeFirstResponder(self.agent)
                    return nil
                }
                return event
            }
            if event.window !== panel.window ||
                (!panel.bounds.contains(panel.convert(event.locationInWindow, from: nil)) &&
                 !self.agent.bounds.contains(self.agent.convert(event.locationInWindow, from: nil))) {
                self.hideAgentActions()
            }
            return event
        }
    }

    func placeAgentActions() {
        guard let owner, let panel = agentActions else { return }
        let width = min(182, owner.bounds.width - 16)
        guard width > 0 else { return }
        let button = owner.convert(agent.bounds, from: agent)
        let x = min(owner.bounds.maxX - width - 8, max(owner.bounds.minX + 8, button.maxX - width))
        let height: CGFloat = 74
        panel.frame = CGRect(x: x, y: min(button.maxY + 7, owner.bounds.maxY - height - 8),
                             width: width, height: height).integral
        for (index, row) in panel.subviews.enumerated() {
            row.frame = CGRect(x: 5, y: 5 + CGFloat(index) * 32, width: width - 10, height: 32)
        }
    }

    func hideAgentActions() {
        agentActions?.removeFromSuperview()
        agentActions = nil
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    @objc private func toggleAnnotation() {
        hideAgentActions()
        owner?.toggleIssueAnnotation()
    }

    @objc private func openIssueList() {
        hideAgentActions()
        IssueInbox.shared.show()
    }

    private final class ActionRow: NSButton {
        private var hover: NSTrackingArea?

        init(title: String, symbol: String, target: AnyObject, action: Selector) {
            super.init(frame: .zero)
            cell = ItemCell()
            self.title = title
            self.target = target
            self.action = action
            alignment = .left
            image = WorkbenchChrome.icon(symbol)
            imagePosition = .imageLeft
            imageHugsTitle = true
            font = .systemFont(ofSize: 12, weight: .medium)
            isBordered = false
            focusRingType = .exterior
            wantsLayer = true
            layer?.cornerRadius = 7
            contentTintColor = .labelColor
        }

        required init?(coder: NSCoder) { fatalError() }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hover { removeTrackingArea(hover) }
            let next = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
                                      owner: self, userInfo: nil)
            addTrackingArea(next)
            hover = next
        }

        override func mouseEntered(with event: NSEvent) {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = IssuePanelSurface.color(0xEFF3FC, 0x343E56).cgColor
            }
        }

        override func mouseExited(with event: NSEvent) { layer?.backgroundColor = nil }

        private final class ItemCell: NSButtonCell {
            override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
                super.drawInterior(withFrame: cellFrame.insetBy(dx: 7, dy: 0), in: controlView)
            }
        }
    }
}
