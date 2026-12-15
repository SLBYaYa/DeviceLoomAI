import Cocoa
import UniformTypeIdentifiers

final class DeviceMenu: NSObject {
    private weak var tile: SimTile?
    private let jobs = DispatchQueue(label: "SimGrid.device.actions", qos: .userInitiated)
    private let id: String
    private let name: String
    private let android: Bool
    private var captureItems: [NSMenuItem] = []
    private var shuttingDown = false

    init(tile: SimTile) {
        self.tile = tile
        id = tile.udid
        name = tile.deviceName
        android = tile.android != nil
    }

    func invokeShortcut(_ key: String) {
        guard let tile else { return }
        let operation = key == "rotate" ? (tile.isDeviceLandscape ? "portrait" : "landscapeLeft") : key
        let entry = NSMenuItem(title: key == "rotate" ? "旋转屏幕" : "", action: nil, keyEquivalent: "")
        entry.representedObject = operation
        performAction(entry)
    }

    private func item(_ label: String, _ key: String, in menu: NSMenu) {
        let entry = menu.addItem(withTitle: label, action: #selector(performAction(_:)), keyEquivalent: "")
        entry.target = self
        entry.representedObject = key
    }

    private func group(_ label: String, _ entries: [(String, String)], in menu: NSMenu) {
        let parent = menu.addItem(withTitle: label, action: nil, keyEquivalent: "")
        let sub = NSMenu(title: label)
        parent.submenu = sub
        for (title, key) in entries { item(title, key, in: sub) }
    }

    func populate(_ menu: NSMenu) {
        item("查看数据库…", "database", in: menu)
        if tile?.wiredIPhone != nil {
            item("保存截图…", "screenshot", in: menu)
            item("复制设备 ID", "copy", in: menu)
            return
        }
        item("回到主屏幕", "home", in: menu)
        if !android { item("最近使用的 App", "recents", in: menu) }
        item("粘贴文字…", "paste", in: menu)
        item("保存截图…", "screenshot", in: menu)
        item("开始或停止录屏…", "record", in: menu)
        let workflows = menu.addItem(withTitle: "回归测试", action: nil, keyEquivalent: "")
        let recorder = NSMenu()
        workflows.submenu = recorder
        let capture = recorder.addItem(withTitle: "开始录制操作", action: #selector(performAction(_:)), keyEquivalent: "")
        capture.target = self
        capture.representedObject = "captureWorkflow"
        captureItems.append(capture)
        item("添加文字断言…", "captureAssertion", in: recorder)
        group("查看与调试", [("实时设备日志", "logs"), ("读取 UI 树", "tree"), ("运行中的应用", "runningApps")] +
            (android ? [("崩溃日志", "crashes")] : [("构建并启动 Xcode 工程…", "xcodeBuild"),
                ("使用项目 Make 构建并启动…", "makeBuild"), ("SwiftUI 热更新…", "swiftUIReload"),
             ("记录源码断点调用栈…", "breakpoint"), ("导出诊断包…", "diagnose")]), in: menu)
        group("应用", [("打开网址或深层链接…", "url"), ("安装应用…", "install"), ("启动应用…", "launch"),
                       ("停止应用…", "terminate"), ("卸载应用…", "uninstall")], in: menu)
        group("设备环境", [("深色模式", "dark"), ("浅色模式", "light"), ("锁屏按钮", "lock")] +
              (android ? [("返回", "back"), ("最近任务", "recents")] :
                [("设置 GPS 位置…", "location"), ("清除 GPS 位置", "clearGPS"), ("导入照片或视频…", "media"),
                 ("推送通知…", "push"), ("增大系统字号", "larger"), ("减小系统字号", "smaller")]), in: menu)
        if tile?.foldable == true || (android && id.hasPrefix("emulator-")) {
            group("折叠姿态", [("合上", "closed"), ("半开", "half-open"), ("展开", "open")], in: menu)
        }
        if android {
            let emulator = id.hasPrefix("emulator-")
            group("Android 调试", [("初始化 UI 桥接…", "androidInit"), ("固定为竖屏", "portrait"),
                ("固定为横屏", "landscapeLeft"), ("恢复自动旋转", "freeRotation")] +
                (emulator ? [("模拟指纹…", "fingerprint"), ("设置 GPS 位置…", "location")] : []), in: menu)
            if tile?.android?.supportsResourceTuning == true {
                group("内存与服务", [("查看 Android 内存", "androidMemory"),
                    ("精简后台服务…", "androidSlim"), ("恢复精简设置…", "androidRestore")], in: menu)
                item("关机…", "shutdown", in: menu)
            }
        } else {
            group("传感器与方向", [("生物识别通过", "biometricSuccess"), ("生物识别失败", "biometricFail"),
                ("设备竖屏", "portrait"), ("设备向左横屏", "landscapeLeft"), ("设备向右横屏", "landscapeRight"), ("切换预览旋转 90°", "rotatePreview")], in: menu)
            group("触摸手势", [("双指放大", "pinch-out"), ("双指缩小", "pinch-in"), ("双指顺时针旋转", "rotate-cw"),
                             ("双指逆时针旋转", "rotate-ccw"), ("从屏幕左侧滑入", "swipe-from-left-edge")], in: menu)
            group("内存与服务", [("查看内存和服务", "memory"), ("查看 CPU 和进程", "processes"),
                ("查看服务类别", "categories"), ("精简后台服务…", "slim"), ("恢复全部服务…", "restore"),
                ("应用精简配置…", "profile"), ("验证配置…", "verify"), ("保存精简配置…", "saveProfile"),
                ("启用服务类别…", "enable"), ("停用服务类别…", "disable"), ("检查依赖的系统功能…", "doctor")], in: menu)
            group("磁盘与模拟器", [("查看磁盘占用", "size"), ("分析可清理空间", "disk-plan"),
                ("永久清理指定类别…", "disk-clean"), ("克隆模拟器…", "clone"), ("重命名…", "rename"),
                ("重新启动…", "reboot"), ("关机…", "shutdown"), ("抹掉设备内容…", "erase"), ("删除模拟器…", "delete")], in: menu)
        }
        menu.addItem(.separator())
        AppAppearance.shared.addSubmenu(to: menu)
        item("复制设备 ID", "copy", in: menu)
    }

    private func ask(_ label: String, hint: String = "", value: String = "") -> String? {
        let alert = NSAlert()
        alert.messageText = label
        alert.informativeText = hint.isEmpty ? name : hint
        let field = NSTextField(string: value)
        field.frame.size = NSSize(width: 360, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
        return field.stringValue
    }

    private func confirm(_ action: String, detail: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = action + " · " + name
        alert.informativeText = detail
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: action)
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func file(_ title: String, types: [UTType] = [], directory: Bool = false) -> URL? {
        let panel = NSOpenPanel()
        panel.message = title + " · " + name
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.allowedContentTypes = types
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func save(_ title: String, type: UTType, suffix: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = title
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name + suffix
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func choose(_ label: String, values: [(String, String)]) -> String? {
        guard !values.isEmpty else { tile?.presentError(DeviceTools.failure("没有符合条件的项目")); return nil }
        let alert = NSAlert()
        alert.messageText = label
        alert.informativeText = name
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 390, height: 26))
        picker.addItems(withTitles: values.map(\.0))
        alert.accessoryView = picker
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return values[picker.indexOfSelectedItem].1
    }

    private func job<T>(write: Bool = false, onFailure: (() -> Void)? = nil,
                        _ body: @escaping () throws -> T, finished: @escaping (T) -> Void) {
        jobs.async {
            do {
                let lease = write ? try DeviceTools.Lease(self.android ? "android:" + self.id : self.id.uppercased()) : nil
                let value = try withExtendedLifetime(lease) { try body() }
                DispatchQueue.main.async { finished(value) }
            } catch {
                DispatchQueue.main.async {
                    onFailure?()
                    self.tile?.presentError(error)
                }
            }
        }
    }

    private func run(_ tool: String, _ args: [String], report: String? = nil, write: Bool = false,
                     refresh: Bool = false, input: Data? = nil, after: (() -> Void)? = nil) {
        job(write: write, { try DeviceTools.run(tool, args, input: input) }) { data in
            if let report {
                let body = String(decoding: data, as: UTF8.self)
                _ = DeviceReport(title: self.name + " · " + report, body: body.isEmpty ? "已完成" : body)
            }
            if refresh { self.tile?.onRefresh?() }
            after?()
        }
    }

    private func simctl(_ args: [String], refresh: Bool = false) {
        run("xcrun", ["simctl", args[0], id] + args.dropFirst(), write: true, refresh: refresh)
    }

    // adb shell sends its arguments to a remote shell, unlike a local Process.
    private func shell(_ args: [String]) -> [String] {
        ["-s", id, "shell"] + args.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    }

    private func changePosture(_ arguments: [String], sender: NSMenuItem) {
        let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("agent/fold_device.py")
        let target = android ? "android:" + id : id
        // The shared CLI acquires the same device lease as MCP.
        job({ try DeviceTools.run("python3", [script.path, "--device", target] + arguments) }) { data in
            struct Verified: Decodable { let angleDegrees: Double?; let activePanel: SimTile.Panel? }
            do {
                let verified = try JSONDecoder().decode(Verified.self, from: data)
                if let panel = verified.activePanel { self.tile?.showPanel(panel) }
                if let angle = verified.angleDegrees { sender.toolTip = String(format: "设备回读 %.1f°", angle) }
            } catch { self.tile?.presentError(error) }
        }
    }

    @objc private func performAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        switch key {
        case "database": tile?.onDatabase?()
        case "closed", "half-open", "open":
            changePosture([key], sender: sender)
        case "androidInit":
            if confirm("初始化 UI 桥接", detail: "sim-use 将向所选 Android 设备安装用于 UI 检查的桥接组件。") {
                run("sim-use", ["android", "init", "--device", id], report: sender.title, write: true)
            }
        case "fingerprint":
            guard let raw = ask("模拟已登记指纹", value: "1"), let finger = Int(raw), finger > 0 else { return }
            run("adb", ["-s", id, "emu", "finger", "touch", String(finger)], report: sender.title, write: true)
        case "biometricSuccess", "biometricFail":
            run("xcrun", ["devicectl", "device", "simulate", "biometrics", "--device", id,
                key == "biometricSuccess" ? "--success" : "--failure"], report: sender.title, write: true)
        case "portrait", "landscapeLeft", "landscapeRight", "freeRotation":
            if android {
                let orientation = key == "freeRotation" ? ["free"] : ["lock", key == "portrait" ? "0" : "1"]
                run("adb", shell(["wm", "user-rotation"] + orientation), write: true) { [weak tile] in
                    tile?.refreshAndroidOrientation()
                }
            } else if tile?.foldable == true {
                let direction = key == "landscapeLeft" ? "landscape-left" : (key == "landscapeRight" ? "landscape-right" : "portrait")
                changePosture(["--orientation", direction], sender: sender)
            } else {
                job(write: true, { try DeviceTools.run("xcrun", ["devicectl", "device", "orientation", "set", "--device", self.id, key]) }) { _ in
                    self.tile?.showDeviceOrientation(turns: key == "portrait" ? 0 : (key == "landscapeLeft" ? 1 : 3))
                }
            }
        case "rotatePreview": tile?.togglePreviewRotation()
        case "home", "lock", "back", "recents":
            if !android, key == "home" || key == "recents",
               tile?.pressSimulatorHome(count: key == "recents" ? 2 : 1) == true { return }
            let observedRevision = tile?.workflowCapture.revision
            let remember = { [weak tile] in
                guard let tile, tile.workflowCapture.active, tile.workflowCapture.revision == observedRevision else { return }
                tile.workflowCapture.button(key)
                tile.refreshWorkflowSnapshot()
            }
            if android {
                let keys = ["home": "KEYCODE_HOME", "lock": "KEYCODE_POWER", "back": "KEYCODE_BACK", "recents": "KEYCODE_APP_SWITCH"]
                run("adb", shell(["input", "keyevent", keys[key]!]), write: true, after: remember)
            } else if key == "home" || key == "recents" {
                job(write: true, { try DeviceTools.simulatorNavigation(key, device: self.id) }) { remember() }
            } else { run("sim-use", ["button", key, "--device", id], write: true, after: remember) }
        case "pinch-out", "pinch-in", "rotate-cw", "rotate-ccw", "swipe-from-left-edge":
            run("sim-use", ["gesture", key, "--device", id], write: true)
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(tile?.wiredIPhone == nil ? id : "iphone:" + id, forType: .string)
        case "paste":
            if let text = ask("粘贴文字") {
                let observedRevision = tile?.workflowCapture.revision
                run("sim-use", ["paste", "--stdin", "--device", id], write: true, input: Data(text.utf8)) { [weak tile] in
                    guard let tile, tile.workflowCapture.active, tile.workflowCapture.revision == observedRevision else { return }
                    tile.workflowCapture.pasteParameter()
                    tile.refreshWorkflowSnapshot()
                }
            }
        case "captureWorkflow":
            guard let tile else { return }
            if !tile.workflowCapture.active {
                tile.workflowCapture.start()
                tile.refreshWorkflowSnapshot()
            } else if !tile.workflowCapture.hasSteps {
                tile.workflowCapture.stopEmpty()
            } else {
                guard let url = save("保存回归测试", type: UTType(filenameExtension: "mob", conformingTo: .plainText) ?? .plainText, suffix: ".mob") else { return }
                do { try tile.workflowCapture.save(to: url) }
                catch { tile.presentError(error) }
            }
            for item in captureItems { item.title = tile.workflowCapture.active ? "停止并保存录制…" : "开始录制操作" }
        case "captureAssertion":
            guard let tile, tile.workflowCapture.active else { return }
            if let text = ask("添加文字断言", hint: "输入回归测试中应该出现的文字。") {
                tile.workflowCapture.assertText(text)
            }
        case "screenshot":
            guard let url = save("保存截图", type: .png, suffix: ".png") else { return }
            if let phone = tile?.wiredIPhone {
                job({ try phone.screenshot().write(to: url, options: .atomic) }) { }
            } else if android {
                job({ try DeviceTools.run("adb", ["-s", self.id, "exec-out", "screencap", "-p"]).write(to: url, options: .atomic) }) { }
            } else if let tile, tile.foldable {
                guard let display = tile.activeDisplayID else { tile.presentError(DeviceTools.failure("请等待设备画面加载后重试")); return }
                run("xcrun", ["simctl", "io", id, "screenshot", "--display=\(display)", url.path])
            } else { run("sim-use", ["screenshot", "--device", id, "--output", url.path]) }
        case "record":
            if DeviceRecording.isRecording(id) { DeviceRecording.stop(id); return }
            guard let url = save("保存录屏", type: .mpeg4Movie, suffix: ".mp4") else { return }
            do {
                if tile?.foldable == true && tile?.activeDisplayID == nil { throw DeviceTools.failure("请等待设备画面加载后重试") }
                _ = try DeviceRecording(id: id, android: android, displayID: tile?.activeDisplayID, destination: url) { [weak self] result in
                    self?.tile?.recordingChanged(false)
                    if case let .failure(error) = result { self?.tile?.presentError(error) }
                }
                tile?.recordingChanged(true)
            } catch { tile?.presentError(error) }
        case "tree": run("sim-use", ["ui", "--device", id], report: sender.title)
        case "runningApps": run("sim-use", ["app-state", "--device", id], report: sender.title)
        case "xcodeBuild": startXcodeBuild()
        case "makeBuild": startXcodeBuild(usingMake: true)
        case "swiftUIReload":
            job({ try SwiftUIHotReload.mountedSlots(device: self.id) }) { slots in
                do { try SwiftUIHotReload.configure(device: self.id, name: self.name, slots: slots) }
                catch { self.tile?.presentError(error) }
            }
        case "logs":
            do {
                let task = try android ? DeviceTools.process("adb", ["-s", id, "logcat", "-T", "1"]) :
                    DeviceTools.process("xcrun", ["simctl", "spawn", id, "log", "stream", "--style", "compact", "--level", "info"])
                try DeviceReport(title: name + " · 日志").stream(task)
            } catch { tile?.presentError(error) }
        case "crashes": run("adb", ["-s", id, "logcat", "-b", "crash", "-d", "-t", "500"], report: sender.title)
        case "diagnose":
            if let url = file("选择诊断包输出目录", directory: true) {
                run("xcrun", ["simctl", "diagnose", "-b", "--udid=" + id, "--output=" + url.path], report: "诊断包")
            }
        case "url":
            if let url = ask("打开网址或深层链接", value: "https://") {
                if android { run("adb", shell(["am", "start", "-a", "android.intent.action.VIEW", "-d", url]), write: true) }
                else { simctl(["openurl", url]) }
            }
        case "install":
            let types: [UTType] = android ? [UTType(filenameExtension: "apk") ?? .data] : [.applicationBundle]
            guard let url = file("安装应用", types: types) else { return }
            if android { run("adb", ["-s", id, "install", "-r", url.path], report: "安装应用", write: true) }
            else { simctl(["install", url.path]) }
        case "launch", "terminate", "uninstall", "breakpoint": appAction(key, title: sender.title)
        case "dark", "light":
            if android { run("adb", shell(["cmd", "uimode", "night", key == "dark" ? "yes" : "no"]), write: true) }
            else { simctl(["ui", "appearance", key]) }
        case "larger", "smaller": simctl(["ui", "content_size", key == "larger" ? "increment" : "decrement"])
        case "location":
            guard let raw = ask("设置 GPS 位置", hint: "纬度,经度", value: "31.2304,121.4737") else { return }
            let numbers = raw.split(separator: ",", omittingEmptySubsequences: false).compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard numbers.count == 2, (-90...90).contains(numbers[0]), (-180...180).contains(numbers[1]),
                  raw.filter({ $0 == "," }).count == 1 else { tile?.presentError(DeviceTools.failure("请输入有效的纬度、经度")); return }
            if android {
                run("adb", ["-s", id, "emu", "geo", "fix", String(numbers[1]), String(numbers[0])], report: sender.title, write: true)
            } else { simctl(["location", "set", "\(numbers[0]),\(numbers[1])"]) }
        case "clearGPS": simctl(["location", "clear"])
        case "media":
            if let url = file("导入照片或视频", types: [.image, .movie]) { simctl(["addmedia", url.path]) }
        case "push":
            if let url = file("选择通知负载", types: [.json, UTType(filenameExtension: "apns") ?? .data]),
               let bundle = ask("目标 App 的 Bundle ID") { simctl(["push", bundle, url.path]) }
        case "memory": tile?.measureMemory()
        case "slim": tile?.slimDevice()
        case "restore": tile?.restoreDevice()
        case "androidMemory", "androidSlim", "androidRestore":
            guard let device = tile?.android else { return }
            let action: AndroidDevice.ResourceAction
            switch key {
            case "androidSlim":
                guard confirm("精简后台服务", detail: "avdslim 会停用此模拟器的部分后台组件。可通过同一菜单恢复。") else { return }
                action = .slim
            case "androidRestore":
                guard confirm("恢复精简设置", detail: "恢复 avdslim 为此模拟器记录的精简设置。") else { return }
                action = .restore
            default: action = .measure
            }
            job(write: action != .measure, { try device.resources(action) }) { data in
                _ = DeviceReport(title: self.name + " · " + sender.title, body: String(decoding: data, as: UTF8.self))
            }
        case "processes": run("simslim", ["top", id, "--json"], report: sender.title)
        case "categories": run("simslim", ["profiles"], report: sender.title)
        case "profile", "verify":
            guard let url = file("选择精简配置", types: [.json]) else { return }
            if key == "profile" {
                guard confirm("应用配置", detail: "将在线停用配置中指定的后台服务。") else { return }
                run("simslim", ["on", id, "--no-reboot", "--profile", url.path], report: sender.title, write: true)
            } else { run("simslim", ["verify", id, "--profile", url.path], report: sender.title) }
        case "doctor":
            job({
                let data = try DeviceTools.run("simslim", ["doctor", "--list", "--json"])
                return try JSONDecoder().decode([Category].self, from: data)
            }) { features in
                if let feature = self.choose(sender.title, values: features.map { ($0.name, $0.id) }) {
                    self.run("simslim", ["doctor", self.id, "--requires", feature], report: sender.title)
                }
            }
        case "saveProfile": saveProfile()
        case "enable", "disable", "disk-clean": selectCategory(key, title: sender.title)
        case "size", "disk-plan": run("simslim", [key, id], report: sender.title)
        case "rename", "clone":
            if let value = ask(sender.title, value: name + (key == "clone" ? " 副本" : "")) {
                run("simslim", [key, id, value], report: sender.title, write: true, refresh: true)
            }
        case "erase", "delete":
            let action = key == "delete" ? "删除模拟器" : "抹掉设备内容"
            guard confirm(action, detail: "这将永久删除该模拟器的 App、数据和设置。") else { return }
            run("simslim", [key, id], report: action, write: true, refresh: true)
        case "shutdown":
            shutdownSimulator()
        case "reboot":
            if confirm(sender.title, detail: "这台模拟器上运行的 App 将停止。") { simctl([key], refresh: true) }
        default: break
        }
    }

    private func shutdownSimulator() {
        guard let tile, tile.canShutDown, !shuttingDown else { return }
        let recording = DeviceRecording.isRecording(id)
        let detail = recording ? "会先保存当前录屏，再关闭这台模拟器。" : "这台模拟器上运行的 App 将停止。"
        guard confirm("关闭模拟器", detail: detail) else { return }
        shuttingDown = true
        tile.showShuttingDown(true)
        let reset = { [weak self] in
            self?.shuttingDown = false
            self?.tile?.showShuttingDown(false)
        }
        let androidDevice = tile.android
        DeviceRecording.stop(id) { [weak self] in
            guard let self else { return }
            self.job(write: true, onFailure: reset, {
                if let androidDevice { try androidDevice.shutdown() }
                else { _ = try DeviceTools.run("xcrun", ["simctl", "shutdown", self.id]) }
            }) { _ in
                reset()
                self.tile?.onRefresh?()
            }
        }
    }

    private func appAction(_ key: String, title: String) {
        job({
            if self.android {
                let data = try DeviceTools.run("adb", ["-s", self.id, "shell", "pm", "list", "packages"])
                return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("package:") }
                    .map { String($0.dropFirst(8)) }.sorted().map { ($0, $0) }
            }
            let apps = try DeviceTools.simulatorApps(self.id)
            let available = key == "breakpoint" ? apps.filter { $0.value["ApplicationType"] as? String == "User" } : apps
            return available.map { id, info in ((info["CFBundleDisplayName"] as? String ?? id) + " · " + id, id) }
                .sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
        }) { apps in
            guard let bundle = self.choose(title, values: apps) else { return }
            if key == "breakpoint" {
                guard let source = self.file("选择与 Debug 构建匹配的源码"),
                      let raw = self.ask("设置源码断点", hint: source.lastPathComponent + " · 行号", value: "1"),
                      let line = Int(raw), line > 0 else { return }
                self.startBreakpoint(bundle: bundle, source: source, line: line)
                return
            }
            if key == "uninstall" && !self.confirm("卸载应用", detail: bundle + " 的本地数据也将删除。") { return }
            if self.android && key == "launch" {
                self.job(write: true, {
                    let intent = ["-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER"]
                    let resolved = try DeviceTools.run("adb", self.shell(["cmd", "package", "resolve-activity", "--brief"] + intent + ["-p", bundle]))
                    let component = String(decoding: resolved, as: UTF8.self).split(whereSeparator: \.isNewline).last?
                        .trimmingCharacters(in: .whitespaces) ?? ""
                    guard component.hasPrefix(bundle + "/"),
                          component.dropFirst(bundle.count + 1).range(of: #"^[A-Za-z0-9_.$]+$"#, options: .regularExpression) != nil else {
                        throw DeviceTools.failure(bundle + " 没有可启动的 Activity")
                    }
                    return try DeviceTools.run("adb", self.shell(["am", "start"] + intent + ["-n", component]))
                }) { data in
                    _ = DeviceReport(title: self.name + " · " + title, body: String(decoding: data, as: UTF8.self))
                }
            } else if self.android {
                let args = key == "terminate" ? self.shell(["am", "force-stop", bundle]) : ["-s", self.id, "uninstall", bundle]
                self.run("adb", args, report: title, write: true)
            } else { self.simctl([key, bundle]) }
        }
    }

    func startXcodeBuild(usingMake: Bool = false) {
        let types = ["xcodeproj", "xcworkspace"].compactMap { UTType(filenameExtension: $0) }
        guard let project = file("选择 Xcode 工程", types: types),
              let scheme = ask("选择构建 Scheme", hint: project.lastPathComponent,
                               value: project.deletingPathExtension().lastPathComponent) else { return }
        let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let python = root.appendingPathComponent("build/agent-venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            tile?.presentError(DeviceTools.failure("请先在 DeviceLoomAI 项目目录运行 ./scripts/setup.sh。"))
            return
        }
        let process = Process()
        process.executableURL = python
        var arguments = [root.appendingPathComponent("agent/ci.py").path, "build",
                         "--device", id, "--project", project.path, "--scheme", scheme]
        if usingMake {
            guard let app = ask("Make 构建产物", hint: project.lastPathComponent, value: scheme + ".app") else { return }
            arguments += ["--make-app", app]
        }
        process.arguments = arguments
        do {
            let report = DeviceReport(title: name + " · 构建并启动",
                body: "正在构建 \(scheme)。iOS 模拟器的 Debug 构建会自动尝试启用热更新。\n\n")
            try report.stream(process, status: "构建并启动")
        } catch { tile?.presentError(error) }
    }

    func startBreakpoint(bundle: String, source: URL, line: Int) {
        job({
            let lock = try DeviceTools.Lease(self.id.uppercased())
            let debugger = try SourceBreakpoint.debugger(device: self.id, bundle: bundle, source: source, line: line)
            return (lock, debugger)
        }) { lease, debugger in
            self.tile?.debuggerLease = lease
            do {
                let report = DeviceReport(title: self.name + " · 源码断点")
                try report.stream(debugger, status: source.lastPathComponent + " · " + String(line), interruptOnClose: true) {
                    withExtendedLifetime(lease) {}
                }
            } catch { self.tile?.presentError(error) }
        }
    }

    private struct Category: Decodable {
        let id, name: String
        let downside: String?
        let canClean: Bool?
    }

    private func selectCategory(_ key: String, title: String) {
        let cleaning = key == "disk-clean"
        job({
            let output = try DeviceTools.run("simslim", [cleaning ? "disk-categories" : "profiles", "--json"])
            return try JSONDecoder().decode([Category].self, from: output).filter { !cleaning || $0.canClean == true }
        }) { categories in
            guard let chosen = self.choose(title, values: categories.map { ($0.name + " · " + $0.id, $0.id) }),
                  let entry = categories.first(where: { $0.id == chosen }) else { return }
            if cleaning || key == "disable" {
                let message = (cleaning ? "此操作会永久删除所选类别的数据。\n" : "") + (entry.downside ?? entry.name)
                guard self.confirm(cleaning ? "永久清理" : "停用服务", detail: message) else { return }
            }
            let args = cleaning ? [key, self.id, "--categories", chosen, "--confirm", "--preserve-boot-state"] : [key, self.id, chosen]
            self.run("simslim", args, report: title, write: true, refresh: cleaning)
        }
    }

    private func saveProfile() {
        job({
            let data = try DeviceTools.run("simslim", ["profiles", "--json"])
            return try JSONDecoder().decode([Category].self, from: data)
        }) { categories in
            let alert = NSAlert()
            alert.messageText = "保存精简配置"
            alert.informativeText = "勾选需要保留的后台服务类别。"
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            let toggles = categories.map { NSButton(checkboxWithTitle: $0.name, target: nil, action: nil) }
            for button in toggles { stack.addArrangedSubview(button) }
            let size = stack.fittingSize
            stack.frame = NSRect(origin: .zero, size: NSSize(width: max(size.width, 340), height: size.height))
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 365, height: min(size.height, 310)))
            scroll.documentView = stack
            scroll.hasVerticalScroller = true
            alert.accessoryView = scroll
            alert.addButton(withTitle: "选择保存位置…")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn,
                  let url = self.save("保存精简配置", type: .json, suffix: "-profile.json") else { return }
            let retained = zip(categories, toggles).compactMap { $0.1.state == .on ? $0.0.id : nil }
            do {
                let data = try JSONSerialization.data(withJSONObject: ["name": url.deletingPathExtension().lastPathComponent,
                    "except": retained, "keep": []] as [String: Any], options: [.prettyPrinted, .sortedKeys])
                try data.write(to: url, options: .atomic)
            } catch { self.tile?.presentError(error) }
        }
    }
}
