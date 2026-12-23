import Cocoa

/// Read-only inspection of the same advisory locks used by the desktop, CLI and MCP.
enum DeviceControl: Equatable {
    case watching(Int), guest(String), browser(String), ai(String), automation(String), external, returning

    static let state = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/SimGrid")
    static let leases = state.appendingPathComponent("leases")

    static func holder(_ device: String, in directory: URL = leases) -> Self? {
        guard !device.contains("/"), !device.isEmpty else { return nil }
        let fd = open(directory.appendingPathComponent(device).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // Do not create or truncate lock files, even if the owner crashed.
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return nil }
        guard errno == EWOULDBLOCK else { return nil }
        let controllers = directory.appendingPathComponent(".controllers")
        guard let record = try? String(contentsOf: controllers.appendingPathComponent(device), encoding: .ascii) else {
            return .external
        }
        let parts = record.split(separator: ":")
        guard parts.count == 2 || (parts.count == 3 && parts.last == "tool"), let pid = pid_t(parts[0]), pid > 0, kill(pid, 0) == 0,
              parts[1].count == 32, parts[1].allSatisfy({ $0.isHexDigit }) else { return .external }
        let id = String(parts[1])
        return FileManager.default.fileExists(atPath: controllers.appendingPathComponent("stop-" + id).path)
            ? .returning : (parts.count == 3 ? .automation(id) : .ai(id))
    }

    var title: String {
        switch self {
        case .guest: return L("共享接管")
        case .browser: return L("本机网页")
        case .ai: return L("AI 接管")
        case .automation: return L("工具接管")
        case .external: return L("外部占用")
        case .returning: return L("收回中…")
        case .watching(let n): return L("\(n) 人观看")
        }
    }

    var help: String {
        switch self {
        case .external: return L("外部任务占用中，请在启动它的工具中释放设备。")
        case .watching: return L("仅观看，未接管。点击管理共享。")
        case .returning: return L("正在等待当前操作结束。")
        default: return L("\(title) · 点击收回这台设备的控制权")
        }
    }

    var symbol: String {
        switch self {
        case .external: return "lock.fill"
        case .returning: return "hourglass"
        case .watching: return "eye.fill"
        default: return "stop.circle.fill"
        }
    }

    var color: NSColor {
        switch self {
        case .external, .returning: return .systemOrange
        case .watching: return WorkbenchChrome.accent
        case .ai, .automation: return .systemPurple
        default: return WorkbenchChrome.danger
        }
    }
}

struct SharingSnapshot: Decodable {
    struct Owner: Decodable {
        let id: String
        let guest: Bool
    }
    let url: String?
    let control, paused: Bool
    let owners: [String: Owner]
    let viewers: [String: Int]
    struct Posture: Decodable {
        let pose: String
        let angle: Double?
        let revision: String
    }
    var postures: [String: Posture]? = nil
    var lastIssue: String? = nil
    static let offline = SharingSnapshot(url: nil, control: false, paused: false, owners: [:], viewers: [:])

    func status(_ device: String, holder: DeviceControl?) -> DeviceControl? {
        if let owner = owners[device] { return owner.guest ? .guest(owner.id) : .browser(owner.id) }
        if let holder { return holder }
        if let count = viewers[device], count > 0 { return .watching(count) }
        return nil
    }
}

/// Only the Mac talks to these management routes. The local credential never goes in a share link.
private struct DashboardService: Decodable {
    let port: UInt16
    let token: String

    static func current() throws -> Self {
        let file = DeviceControl.state.appendingPathComponent("dashboard.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    static func start() async throws -> Self {
        let root = DeviceTools.projectRoot()
        return try await Task.detached {
            let python = root.appendingPathComponent("build/agent-venv/bin/python").path
            guard FileManager.default.isExecutableFile(atPath: python) else {
                throw DeviceTools.failure(L("请在项目目录运行 ./scripts/setup.sh，再从该项目的 build 目录打开 DeviceLoomAI。"))
            }
            _ = try DeviceTools.run(python, [root.appendingPathComponent("agent/dashboard.py").path, "url"], timeout: 16)
            return try current()
        }.value
    }

    func request(_ route: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/lan" + route)!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: method == "GET" ? 2 : 15)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            let error = try? JSONDecoder().decode([String: String].self, from: data)["error"]
            throw DeviceTools.failure(error.map { AppLanguage.current.translation(for: $0) } ?? L("无法连接运行台"))
        }
        return data
    }

    func snapshot() async throws -> SharingSnapshot {
        try JSONDecoder().decode(SharingSnapshot.self, from: await request("/state"))
    }
}

@MainActor final class DeviceSharing: NSObject {
    private let panel = NSPopover()
    private let status = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let permission = NSButton(checkboxWithTitle: L("允许访客接管设备"), target: nil, action: nil)
    private let primary = NSButton(title: "", target: nil, action: nil)
    private let copy = NSButton(title: L("复制链接"), target: nil, action: nil)
    private let stop = NSButton(title: L("停止共享"), target: nil, action: nil)
    private var snapshot = SharingSnapshot.offline
    private var timer: Timer?
    private var fetching = false
    private var busy = false
    private var revision = 0
    private var message: String?
    var onSharedIssue: (() -> Void)?
    private var lastSharedIssue: String?
    private var seenPostures = [String: String]()
    var tiles: () -> [SimTile] = { [] }
    lazy var button = WorkbenchButton(symbol: "rectangle.on.rectangle", title: L("共享设备"),
        label: L("共享设备"), target: self, action: #selector(show))

    override init() {
        super.init()
        button.setAccessibilityIdentifier("deviceSharing")
        status.font = .systemFont(ofSize: 14, weight: .semibold)
        detail.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: 12)
        detail.preferredMaxLayoutWidth = 310
        for control in [primary, copy, stop] { control.target = self; control.bezelStyle = .rounded }
        primary.action = #selector(toggle)
        copy.action = #selector(copyLink)
        stop.action = #selector(stopSharing)
        let actions = NSStackView(views: [primary, copy, stop])
        actions.spacing = 6
        let stack = NSStackView(views: [status, permission, detail, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.widthAnchor.constraint(equalToConstant: 346).isActive = true
        detail.widthAnchor.constraint(equalToConstant: 310).isActive = true
        let controller = NSViewController()
        controller.view = stack
        panel.contentViewController = controller
        panel.behavior = .transient
        render()
    }

    func startMonitoring() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                if self.panel.isShown || self.button.window?.occlusionState.contains(.visible) == true { self.refresh() }
            }
        }
    }

    @objc func show() {
        if panel.isShown { panel.performClose(nil); return }
        message = nil
        render()
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        refresh()
    }

    func refresh() {
        guard !fetching, !busy else { return }
        fetching = true
        let version = revision
        let keys = tiles().map { $0.inventoryKey }
        Task {
            let read = Task.detached(priority: .utility) {
                var locks: [String: DeviceControl] = [:]
                for key in keys { locks[key] = DeviceControl.holder(key) }
                return locks
            }
            let state = (try? await DashboardService.current().snapshot()) ?? .offline
            let locks = await read.value
            fetching = false
            guard version == revision else { refresh(); return }
            if state.url != snapshot.url || state.paused != snapshot.paused { message = nil }
            if state.url == nil && snapshot.url != nil { permission.state = .off }
            if let id = state.lastIssue, id != lastSharedIssue {
                lastSharedIssue = id
                onSharedIssue?()
            }
            snapshot = state
            for tile in tiles() {
                let key = tile.inventoryKey
                if let posture = state.postures?[key], seenPostures[key] != posture.revision {
                    seenPostures[key] = posture.revision
                    tile.receivedPosture(posture.pose, angle: posture.angle)
                }
                let holder = tile.hasLocalInput ? nil : locks[key]
                tile.showControl(state.status(key, holder: holder))
            }
            render()
        }
    }

    private func render() {
        let active = snapshot.url != nil
        let paused = snapshot.paused
        let count = snapshot.viewers.values.reduce(0, +)
        let taking = snapshot.owners.values.filter { $0.guest }.count
        let title = paused ? L("已暂停") : active ? L("共享中") : L("共享设备")
        if button.title != title || button.image == nil {
            button.title = title
            button.image = WorkbenchChrome.icon(paused ? "pause.circle.fill" : active ? "record.circle" : "rectangle.on.rectangle")
            button.statusTintColor = paused ? .systemOrange : active ? WorkbenchChrome.danger : nil
            button.showsAccentBackground = active
        }
        status.stringValue = busy ? L("正在更新共享…") : active ? L("\(title) · \(count) 人观看 · \(taking) 台被接管") : L("局域网共享")
        button.toolTip = status.stringValue
        button.setAccessibilityValue(status.stringValue)
        if active { permission.state = snapshot.control ? .on : .off }
        permission.isEnabled = !active && !busy
        primary.title = !active ? L("开始共享") : paused ? L("恢复共享") : L("暂停共享")
        copy.isHidden = !active
        stop.isHidden = !active
        for item in [primary, copy, stop] { item.isEnabled = !busy }
        detail.stringValue = message ?? (!active ? L("同一局域网内持有链接的人可观看所有在线设备。仅在可信网络共享。")
            : paused ? L("访客画面和操作已暂停。恢复后沿用原链接，需重新接管。")
            : L("链接仅供同一局域网使用。停止共享后链接失效，更改权限请先停止共享。"))
        panel.contentSize = panel.contentViewController!.view.fittingSize
    }

    @objc private func toggle() {
        if snapshot.url == nil { perform("", body: ["control": permission.state == .on]) }
        else { perform(snapshot.paused ? "/resume" : "/pause") }
    }

    @objc private func stopSharing() { perform("", method: "DELETE") }

    @objc private func copyLink() {
        guard let link = snapshot.url, var url = URLComponents(string: link) else { return }
        url.queryItems = [URLQueryItem(name: "lang", value: AppLanguage.current.rawValue)]
        guard let string = url.string else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        message = L("共享链接已复制")
        render()
    }

    // Legacy scripts hold flock without an interruption channel. Identify the owner
    // on demand, never unlink the lease or signal an arbitrary process on a stale PID.
    private func inspectExternal(_ tile: SimTile) {
        let key = tile.inventoryKey
        Task { [weak self, weak tile] in
            guard let self, let tile else { return }
            let owner = await Task.detached { LegacyOwner.lookup(key) }.value
            guard let window = tile.window, DeviceControl.holder(key) == .external else { refresh(); return }
            let alert = NSAlert()
            alert.messageText = owner.map { "\($0.name) · PID \($0.pid)" } ?? L("外部占用")
            alert.informativeText = L("独立进程锁定了设备，暂停共享不会解除该锁。请在原工具中停止任务，释放后工作台会自动恢复。")
            alert.addButton(withTitle: L("重新检查"))
            if owner?.canEnd == true {
                alert.informativeText += "\n" + L("结束启动脚本将中断其全部任务。仅在确认脚本不再使用时操作。")
                alert.addButton(withTitle: L("结束启动脚本")).hasDestructiveAction = true
            }
            alert.beginSheetModal(for: window) { [weak self, weak tile] response in
                guard let self else { return }
                if response == .alertSecondButtonReturn, let owner, owner.canEnd {
                    Task {
                        let stopped = await Task.detached { owner.stopIfUnchanged(key) }.value
                        if !stopped { tile?.showControlHint(L("进程状态已改变，请重新检查。")) }
                        self.refresh()
                    }
                } else { self.refresh() }
            }
        }
    }

    func interrupt(_ tile: SimTile, _ control: DeviceControl) {
        switch control {
        case .guest(let id), .browser(let id):
            guard !busy else { return }
            tile.showControl(.returning)
            perform("/interrupt", body: ["device": tile.inventoryKey, "id": id])
        case .ai(let id), .automation(let id):
            let folder = DeviceControl.leases.appendingPathComponent(".controllers")
            guard DeviceControl.holder(tile.inventoryKey) == control else { refresh(); return }
            do {
                try Data().write(to: folder.appendingPathComponent("stop-" + id), options: .withoutOverwriting)
                tile.showControl(.returning)
            } catch { tile.showControlHint(control.help) }
        case .watching: show()
        case .external: inspectExternal(tile)
        case .returning:
            tile.showControlHint(control.help)
            refresh()
        }
    }

    private func perform(_ route: String, method: String = "POST", body: [String: Any]? = nil) {
        guard !busy else { return }
        busy = true
        revision += 1
        message = nil
        render()
        Task {
            do {
                let service: DashboardService
                if route.isEmpty && method == "POST" { service = try await DashboardService.start() }
                else { service = try DashboardService.current() }
                _ = try await service.request(route, method: method, body: body)
                snapshot = try await service.snapshot()
                if method == "DELETE" { permission.state = .off }
            } catch {
                message = error.localizedDescription
                if !panel.isShown { panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
            }
            busy = false
            render()
            refresh()
        }
    }
}

private struct LegacyOwner: Equatable {
    let pid: pid_t
    let name: String
    let start: String
    let canEnd: Bool

    static func lookup(_ device: String) -> Self? {
        guard DeviceControl.holder(device) == .external else { return nil }
        let path = DeviceControl.leases.appendingPathComponent(device).path
        func read(_ tool: String, _ args: [String]) -> String? {
            guard let data = try? DeviceTools.run(tool, args, timeout: 2) else { return nil }
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let result = read("/usr/sbin/lsof", ["-nP", "-t", path]), let pid = pid_t(result),
              pid > 1, pid != getpid(),
              let stamp = read("/bin/ps", ["-p", result, "-o", "lstart="]),
              let executable = read("/bin/ps", ["-p", result, "-o", "comm="]) else { return nil }
        var name = URL(fileURLWithPath: executable).lastPathComponent
        var canEnd = false
        // Only detached Python boot wrappers, owned by this user, with a single
        // independent emulator child qualify. Never target the emulator itself.
        if name.lowercased().hasPrefix("python"),
           let args = read("/bin/ps", ["-p", result, "-o", "args="]),
           let script = args.split(separator: " ").first(where: { $0.hasSuffix(".py") }) {
            name = URL(fileURLWithPath: String(script)).lastPathComponent
            if name.hasSuffix("_boot.py"),
               read("/bin/ps", ["-p", result, "-o", "uid="]) == String(getuid()),
               read("/bin/ps", ["-p", result, "-o", "ppid="]) == "1",
               let child = read("/usr/bin/pgrep", ["-P", result]), pid_t(child) != nil,
               let childPath = read("/bin/ps", ["-p", child, "-o", "comm="]),
               URL(fileURLWithPath: childPath).lastPathComponent.hasPrefix("qemu-system-"),
               read("/bin/ps", ["-p", child, "-o", "pgid="]) == child {
                canEnd = true
            }
        }
        return Self(pid: pid, name: name, start: stamp, canEnd: canEnd)
    }

    func stopIfUnchanged(_ key: String) -> Bool {
        canEnd && Self.lookup(key) == self && DeviceControl.holder(key) == .external && kill(pid, SIGTERM) == 0
    }
}
