import SwiftUI

@MainActor
final class DeviceTestLab: NSObject, ObservableObject, NSWindowDelegate {
    enum Mode: String, CaseIterable {
        case inspector = "Screen Inspector", sync = "Sync Control", auto = "AI Auto Test"
        var title: String {
            guard AppLanguage.current == .chinese else { return rawValue }
            switch self {
            case .inspector: return L("多屏检测")
            case .sync: return L("同步操作")
            case .auto: return L("AI 自动测试")
            }
        }
    }

    @Published var mode = Mode.inspector {
        didSet {
            if oldValue != mode && !busy {
                status = [:]
                message = ""
            }
        }
    }
    @Published private(set) var tiles: [SimTile] = []
    @Published var selected: Set<String> = []
    @Published var source = ""
    @Published var keyboard = false
    @Published var postures = true
    @Published var rotate = false
    @Published var prompt = ""
    @Published var script = "inspect\nswipe up\nwait 1\ninspect"
    @Published var iterations = 1
    @Published var apps: [String: String] = [:]
    @Published var processes: [String: [PerformanceApp]] = [:]
    @Published private(set) var syncing = false
    @Published private(set) var running = false
    @Published private(set) var planning = false
    @Published private(set) var status: [String: String] = [:]
    @Published private(set) var message = ""
    @Published private(set) var report: URL?
    @Published private(set) var failed: Set<String> = []
    var activityChanged: ((Bool) -> Void)?
    private var panel: NSWindow?
    private var runTask: Task<Void, Never>?
    private var workers: [String: Task<Void, Never>] = [:]
    private var queues: [String: [LabInput]] = [:]
    private var session = UUID()
    private var retry: LabPlan?
    private var initialized = false

    var targets: [SimTile] { tiles.filter { selected.contains($0.inventoryKey) } }
    var busy: Bool { running || syncing || planning }
    var canRetry: Bool { !failed.isEmpty && !busy && retry?.mode == mode.rawValue }

    func update(_ all: [SimTile]) {
        let next = all.filter { $0.wiredIPhone == nil }
        guard !next.elementsEqual(tiles, by: { $0 === $1 }) else { return }
        if syncing && targets.contains(where: { old in !next.contains { old === $0 } }) {
            stopSync()
            message = L("设备已断开，同步已停止")
        }
        tiles = next
        let ids = Set(next.map(\.inventoryKey))
        selected.formIntersection(ids)
        processes = processes.filter { ids.contains($0.key) }
        apps = apps.filter { ids.contains($0.key) }
        selectInitialDevices()
    }

    private func selectInitialDevices() {
        guard !initialized, panel != nil, !tiles.isEmpty else { return }
        initialized = true
        selected = Set(tiles.filter { $0.android?.supportsResourceTuning != false }.map(\.inventoryKey))
        source = targets.first?.inventoryKey ?? ""
    }

    func show() {
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 548, height: 640),
                                 styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "DeviceLoomAI · " + L("设备测试")
            window.isReleasedWhenClosed = false
            window.isFloatingPanel = true
            window.hidesOnDeactivate = true
            window.delegate = self
            let host = NSHostingView(rootView: LabView(model: self))
            host.sizingOptions = []
            window.contentView = host
            window.contentMinSize = NSSize(width: 490, height: 440)
            window.setContentSize(NSSize(width: 548, height: 640))
            window.setFrameAutosaveName("DeviceLoomAI Test Lab")
            window.center()
            panel = window
            selectInitialDevices()
        }
        panel?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if syncing { stopSync() }
        keyboard = false
    }

    func startSync() {
        guard !busy, selected.contains(source), let primary = targets.first(where: { $0.inventoryKey == source }),
              targets.count > 1 else { return }
        session = UUID()
        syncing = true
        status = [source: L("主设备")]
        message = L("正在同步。关闭此窗口将停止同步。")
        activityChanged?(true)
        primary.onLabInput = { [weak self] event in self?.relay(event) }
    }

    func stopSync() {
        session = UUID()
        for tile in tiles { tile.onLabInput = nil }
        for task in workers.values { task.cancel() }
        workers.removeAll()
        queues.removeAll()
        syncing = false
        keyboard = false
        status = [:]
        message = L("同步已停止")
        activityChanged?(false)
    }

    private func relay(_ event: LabInput) {
        guard syncing else { return }
        if case .keyboard = event, !keyboard { return }
        let generation = session
        for tile in targets where tile.inventoryKey != source {
            let id = tile.inventoryKey
            if case let .geometry(key) = event, LabHinge.keys.contains(key), !tile.supportsFolding { continue }
            guard (queues[id]?.count ?? 0) < 64 else {
                stopSync()
                message = L("跟随设备响应过慢，同步已停止")
                return
            }
            queues[id, default: []].append(event)
            if workers[id] != nil { continue }
            workers[id] = Task {
                do {
                    while generation == session, let action = queues[id]?.first {
                        queues[id]?.removeFirst()
                        status[id] = L("同步中")
                        try await tile.applyLabInput(action)
                    }
                    if generation == session {
                        workers[id] = nil
                        status[id] = L("已同步")
                    }
                } catch {
                    guard generation == session else { return }
                    stopSync()
                    message = tile.deviceName + " · " + L("同步已停止") + " · " + String(error.localizedDescription.prefix(180))
                }
            }
        }
    }

    func loadApps() {
        for tile in targets {
            let device = tile.labDevice
            Task {
                do {
                    let items = try await Task.detached { try PerformanceSampler.applications(device) }.value
                    guard tiles.contains(where: { $0 === tile }) else { return }
                    processes[device.id] = items
                    if !items.contains(where: { $0.id == apps[device.id] }) { apps[device.id] = nil }
                } catch { message = device.name + " · " + String(error.localizedDescription.prefix(160)) }
            }
        }
    }

    func generate() {
        guard !busy else { return }
        planning = true
        message = ""
        Task {
            defer { planning = false }
            do {
                script = try await LabStep.plan(prompt)
                message = L("请先核对生成的步骤，再开始测试")
            } catch { message = error.localizedDescription }
        }
    }

    func start(retryFailed: Bool = false, root: URL = LabReport.root) {
        guard !busy, mode != .sync else { return }
        do {
            let plan: LabPlan
            if retryFailed, let retry { plan = retry }
            else if mode == .inspector { plan = LabPlan(postures: postures, rotate: rotate) }
            else { plan = LabPlan(steps: try LabStep.parse(script), iterations: iterations, apps: apps) }
            let devices = retryFailed ? tiles.filter { failed.contains($0.inventoryKey) } : targets
            guard !devices.isEmpty else { throw DeviceTools.failure(L("请选择在线设备")) }
            let folder = try LabReport.directory(under: root)
            running = true
            activityChanged?(true)
            failed = []
            report = nil
            status = [:]
            retry = plan
            message = plan.mode
            let started = Date()
            let runners = devices.map { tile in
                LabRunner(tile: tile, folder: folder, plan: plan,
                          connected: { [weak self] in self?.tiles.contains(where: { $0 === tile }) == true },
                          progress: { [weak self] value in self?.status[tile.inventoryKey] = value })
            }
            runTask = Task {
                defer {
                    running = false
                    runTask = nil
                    activityChanged?(false)
                }
                let rows = await withTaskGroup(of: LabResult.self) { group in
                    for runner in runners { group.addTask { await runner.run() } }
                    var found: [String: LabResult] = [:]
                    for await row in group { found[row.id] = row }
                    return devices.compactMap { found[$0.inventoryKey] }
                }
                failed = Set(rows.filter(\.failed).map(\.id))
                let summary = LabReport(mode: plan.mode, started: started, results: rows)
                do {
                    report = try await Task.detached { try summary.save(in: folder) }.value
                    let count = rows.reduce(0) { $0 + $1.issues }
                    message = (Task.isCancelled ? L("已取消") : L("已完成")) + " · " +
                        L("\(count) 项待核对") + " · " + L("失败") + " \(failed.count)"
                } catch { message = error.localizedDescription }
            }
        } catch { message = error.localizedDescription }
    }

    func cancel() {
        message = L("正在停止并恢复屏幕…")
        runTask?.cancel()
    }
}

private struct LabView: View {
    @ObservedObject var model: DeviceTestLab

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.mode) {
                ForEach(DeviceTestLab.Mode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }.pickerStyle(.segmented).labelsHidden().padding(16).disabled(model.busy)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(L("设备")).font(.headline)
                        Text("\(model.targets.count) / \(model.tiles.count)").monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                        if model.mode == .auto {
                            Button(L("刷新进程")) { model.loadApps() }
                        }
                        Button(L("全选")) { model.selected = Set(model.tiles.map(\.inventoryKey)) }
                        Button(L("清空")) { model.selected.removeAll() }
                    }.controlSize(.small).disabled(model.busy)
                    if model.tiles.isEmpty {
                        Text(L("请先启动 iOS 模拟器或连接 Android 设备")).foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(model.tiles, id: \.inventoryKey) { tile in
                                device(tile)
                            }
                        }.padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                    Group {
                        switch model.mode {
                        case .inspector: inspector
                        case .sync: sync
                        case .auto: autoTest
                        }
                    }.disabled(model.busy)
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .onChange(of: model.selected) { _, ids in
            if !ids.contains(model.source) { model.source = model.targets.first?.inventoryKey ?? "" }
        }
        .onChange(of: model.mode) { _, mode in
            if mode == .auto { model.loadApps() }
        }
    }

    private func device(_ tile: SimTile) -> some View {
        let id = tile.inventoryKey
        return HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { model.selected.contains(id) }, set: { allowed in
                if allowed { model.selected.insert(id) } else { model.selected.remove(id) }
            })).labelsHidden().accessibilityLabel(tile.deviceName).disabled(model.busy)
            Image(systemName: tile.supportsFolding ? "rectangle.split.2x1" : tile.cardPreview.span == 2 ? "ipad" : "iphone")
                .frame(width: 20).foregroundStyle(model.selected.contains(id) ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(tile.deviceName).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(tile.android?.serial ?? "iOS · " + String(tile.udid.prefix(8))).font(.caption).foregroundStyle(.secondary)
            }.help(id)
            Spacer()
            if let status = model.status[id], model.running || model.syncing || model.mode != .auto {
                Text(status).font(.caption).lineLimit(2).foregroundStyle(model.failed.contains(id) ? Color.red : .secondary)
            } else if model.mode == .auto && model.selected.contains(id) {
                Picker(L("性能采样进程"), selection: Binding(get: { model.apps[id] ?? "" },
                    set: { model.apps[id] = $0.isEmpty ? nil : $0 })) {
                    let first = model.processes[id]?.first?.name
                    Text(L("自动选择进程") + (first.map { " · " + $0 } ?? "")).tag("")
                    ForEach(model.processes[id] ?? []) { app in Text(app.title).tag(app.id) }
                }.labelsHidden().frame(width: 195).disabled(model.busy)
            }
        }.padding(8)
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L("检查屏幕适配"), systemImage: "viewfinder").font(.headline)
            Toggle(L("折叠设备依次合上、半开、展开"), isOn: $model.postures)
                .disabled(!model.targets.contains(where: \.supportsFolding))
            Toggle(L("分别检查竖屏和横屏"), isOn: $model.rotate)
            note(L("在各设备打开同一页面。检测文字贴边、截断、重叠及纯色画面，结束后尝试恢复屏幕状态。"))
            note(L("橙框标出疑似布局问题，请对照截图核实。"))
        }
    }

    private var sync: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L("从一台设备同步到其他已选设备"), systemImage: "arrow.triangle.branch").font(.headline)
            Picker(L("主设备"), selection: $model.source) {
                if model.targets.isEmpty { Text(L("请选择在线设备")).tag("") }
                ForEach(model.targets, id: \.inventoryKey) { tile in
                    Text(tile.deviceName + " · " + (tile.android?.serial ?? String(tile.udid.prefix(8)))).tag(tile.inventoryKey)
                }
            }
            Toggle(L("同步键盘输入和粘贴（包括敏感信息）"), isOn: $model.keyboard)
            note(L("在工作台的主设备上点击、长按、滑动、回到主屏幕或旋转。折叠操作只发给折叠设备。"))
            note(L("触摸按屏幕比例映射，请先对齐页面。关闭窗口会停止同步。"))
        }
    }

    private var autoTest: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L("测试步骤"), systemImage: "checklist").font(.headline)
            HStack {
                TextField(LabStep.canPlan ? L("描述要验证的场景") : L("例如：合上，半开，展开"), text: $model.prompt)
                Button(LabStep.canPlan ? L("本机 AI 生成") : L("生成步骤")) { model.generate() }
                    .disabled(model.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !LabStep.canPlan { note(L("本机 AI 暂不可用。可用逗号分隔操作，按离线规则生成步骤。")) }
            HStack {
                Menu(L("选择模板")) {
                    Button(L("列表滚动")) { model.script = "inspect\nswipe up\nwait 1\ninspect\nswipe down\ninspect" }
                    Button(L("横竖屏切换")) { model.script = "portrait\ninspect\nlandscape\ninspect" }
                    Button(L("折叠姿态")) { model.script = "closed\ninspect\nhalf-open\ninspect\nopen\ninspect" }
                    Button(L("点击并检查文本")) { model.script = L("点击 设置\n检查文本 通用\n检查画面") }
                }.fixedSize()
                Spacer()
                Stepper(L("重复 \(model.iterations) 次"), value: $model.iterations, in: 1...20)
            }
            TextEditor(text: $model.script).font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden).frame(height: 106).padding(8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
            note(L("每行一步。tap 匹配唯一完整文本，expect 检查包含的文本。支持 swipe up/down/left/right、wait 秒数、home、inspect、portrait、landscape、closed、half-open、open。"))
            note(L("从当前页面执行。请选择要分析的运行中进程，先确认点击不会触发真实交易或删除。"))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !model.message.isEmpty {
                HStack {
                    if model.running || model.planning { ProgressView().controlSize(.small) }
                    Text(model.message).lineLimit(3).help(model.message)
                }
            }
            HStack {
                if model.mode != .sync {
                    if let url = model.report {
                        Button(L("打开报告")) { NSWorkspace.shared.open(url) }
                        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                            Image(systemName: "folder")
                        }.help(L("显示报告文件"))
                    }
                    if model.canRetry {
                        Button(L("重跑失败设备")) { model.start(retryFailed: true) }
                    }
                }
                Spacer()
                if model.syncing {
                    Button(L("停止同步")) { model.stopSync() }.keyboardShortcut(.cancelAction)
                } else if model.running {
                    Button(L("取消")) { model.cancel() }.keyboardShortcut(.cancelAction)
                } else if model.mode == .sync {
                    Button(L("开始同步")) { model.startSync() }.buttonStyle(.borderedProminent)
                        .disabled(model.targets.count < 2 || !model.selected.contains(model.source))
                } else {
                    Button(model.mode == .inspector ? L("开始检测") : L("运行测试")) { model.start() }
                        .buttonStyle(.borderedProminent).disabled(model.planning || model.targets.isEmpty)
                }
            }
            if model.mode != .sync { note(L("报告和截图仅保存在本机，分享前请检查敏感信息。")) }
        }.padding(16)
    }
}
