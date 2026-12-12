import Cocoa

final class DeviceShortcuts: NSView {
    static let width: CGFloat = 218
    static let height: CGFloat = 32
    static let gap: CGFloat = 7
    static let reservedHeight: CGFloat = height + gap

    private weak var owner: SimTile?
    private let group = NSView()
    private let row = NSStackView()
    private let record = NSButton()
    private let rotate = NSButton()
    private let agent = NSButton()
    private let hotRefresh = NSButton()
    private let screenshotOnly: Bool
    private let supportsHotRefresh: Bool
    var preferredWidth: CGFloat { Self.width + (supportsHotRefresh ? 34 : 0) }
    private var agentActions: IssuePanelSurface?
    private var eventMonitor: Any?

    init(owner: SimTile) {
        self.owner = owner
        screenshotOnly = owner.wiredIPhone != nil
        supportsHotRefresh = owner.android == nil && owner.wiredIPhone == nil
        super.init(frame: .zero)
        let home = makeButton(symbol: "square.grid.3x3.fill", label: "回到主屏幕", action: #selector(goHome))
        let capture = makeButton(symbol: "camera", label: "保存截图", action: #selector(screenshot))
        configure(record, symbol: "record.circle", label: "开始录屏", action: #selector(recordScreen))
        configure(rotate, symbol: "rectangle.portrait.rotate", label: "旋转屏幕", action: #selector(rotateScreen))
        configure(agent, symbol: "ellipsis.bubble", label: "Agent", action: #selector(openAgentMenu))
        configure(hotRefresh, symbol: "bolt.circle", label: "热刷新", action: #selector(refreshCode))
        hotRefresh.setAccessibilityIdentifier("nativeHotRefresh")
        row.orientation = .horizontal
        row.spacing = 0
        row.alignment = .centerY
        row.distribution = .fillEqually
        let shortcuts = supportsHotRefresh ? [home, hotRefresh, capture, record] : [home, capture, record]
        for button in screenshotOnly ? [capture] : shortcuts {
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

    deinit {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
    }

    override func layout() {
        super.layout()
        let labelled = bounds.width >= (supportsHotRefresh ? 232 : 200)
        let agentWidth: CGFloat = labelled ? 64 : Self.height
        let width: CGFloat = screenshotOnly ? 40 : max(1, bounds.width - Self.height - agentWidth - 14)
        let start = screenshotOnly ? max(0, (bounds.width - width - agentWidth - 7) / 2) : 0
        group.frame = NSRect(x: start, y: 0, width: width, height: Self.height)
        row.frame = group.bounds.insetBy(dx: 3, dy: 2)
        rotate.frame = NSRect(x: group.frame.maxX + 7, y: 0, width: Self.height, height: Self.height)
        agent.frame = NSRect(x: (screenshotOnly ? group.frame.maxX : rotate.frame.maxX) + 7,
                             y: 0, width: agentWidth, height: Self.height)
        agent.title = labelled ? "Agent" : ""
        agent.font = .systemFont(ofSize: 11, weight: .semibold)
        agent.imageHugsTitle = true
        agent.imagePosition = labelled ? .imageLeft : .imageOnly
        placeAgentActions()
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
        refreshColors()
        agent.toolTip = active ? "点设备画面标注问题" : "Agent · 问题标注与问题清单"
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for view in [group, rotate] {
                view.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
                view.layer?.borderColor = NSColor.separatorColor.cgColor
            }
            let active = owner?.isAnnotatingIssue == true
            agent.layer?.backgroundColor = (active ? IssuePanelSurface.color(0xE8EEFF, 0x263A6C) :
                IssuePanelSurface.color(0xF5F7FB, 0x2A2F3C)).cgColor
            agent.layer?.borderColor = (active ? IssuePanelSurface.color(0xB6C8FF, 0x516DB9) :
                IssuePanelSurface.color(0xE0E6F1, 0x444A5A)).cgColor
            agent.contentTintColor = IssuePanelSurface.color(0x3154A1, 0xBACEFF)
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
        hotRefresh.image = icon("hourglass")
        hotRefresh.toolTip = "正在刷新"
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak owner] in
            let result = Result {
                let data = try DeviceTools.run(python.path, [script.path, "refresh", "--device", device])
                return try JSONDecoder().decode(RefreshResult.self, from: data)
            }
            DispatchQueue.main.async {
                guard let self, let owner else { return }
                self.hotRefresh.isEnabled = true
                self.hotRefresh.image = self.icon("bolt.circle")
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
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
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
