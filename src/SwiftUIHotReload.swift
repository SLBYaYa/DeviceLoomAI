import Cocoa
import UniformTypeIdentifiers

enum SwiftUIHotReload {
    struct Slot {
        let bundle: String
        let app: String
        let name: String
    }

    static func mountedSlots(device: String) throws -> [Slot] {
        let apps = try DeviceTools.simulatorApps(device)
        let tasks = try DeviceTools.run("xcrun", ["simctl", "spawn", device, "launchctl", "list"])
        var running: [String: Set<Int>] = [:]
        for line in String(decoding: tasks, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: "\t", maxSplits: 2)
            guard columns.count == 3, let pid = Int(columns[0]), columns[2].hasPrefix("UIKitApplication:"),
                  let bracket = columns[2].firstIndex(of: "[") else { continue }
            let bundle = String(columns[2][..<bracket].dropFirst("UIKitApplication:".count))
            running[bundle, default: []].insert(pid)
        }

        var result: [Slot] = []
        for (bundle, app) in apps {
            guard let pids = running[bundle], app["ApplicationType"] as? String == "User",
                  let container = app["DataContainer"] as? String, let url = URL(string: container), url.isFileURL else { continue }
            let directory = url.appendingPathComponent("Library/Caches/SimGridLiveView", isDirectory: true)
            let paths = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                      options: .skipsHiddenFiles)) ?? []
            for path in paths {
                let name = path.lastPathComponent
                let file = path.appendingPathComponent("host.json")
                guard let data = try? Data(contentsOf: file),
                      let host = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      host["protocol"] as? Int == 1, host["bundle"] as? String == bundle, host["slot"] as? String == name,
                      let session = host["session"] as? String, UUID(uuidString: session) != nil,
                      let pid = host["pid"] as? Int, pids.contains(pid) else { continue }
                let label = (app["CFBundleDisplayName"] ?? app["CFBundleName"]) as? String ?? bundle
                result.append(Slot(bundle: bundle, app: label, name: name))
            }
        }
        return result.sorted { ($0.app, $0.bundle, $0.name) < ($1.app, $1.bundle, $1.name) }
    }

    static func watchProcess(device: String, slot: Slot, sources: [URL], viewType: String,
                             project: URL = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()) throws -> Process {
        let python = project.appendingPathComponent("build/agent-venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw DeviceTools.failure("请先在 DeviceLoomAI 项目目录执行 ./scripts/setup.sh。")
        }
        let process = Process()
        process.executableURL = python
        process.arguments = [project.appendingPathComponent("agent/swiftui_desktop.py").path,
                             "--device", device, "--bundle", slot.bundle, "--slot", slot.name, "--type", viewType,
                             "--owner-pid", String(ProcessInfo.processInfo.processIdentifier), "--"] + sources.map(\.path)
        return process
    }

    static func configure(device: String, name: String, slots: [Slot]) throws {
        guard !slots.isEmpty else {
            throw DeviceTools.failure("请在这台模拟器打开已接入 SimGridLiveView 的 Debug 页面。")
        }
        let sources = NSOpenPanel()
        sources.title = "选择要监听的 Swift 源码"
        sources.allowedContentTypes = [.swiftSource]
        sources.allowsMultipleSelection = true
        guard sources.runModal() == .OK, let first = sources.urls.first else { return }

        let selection = NSPopUpButton()
        selection.addItems(withTitles: slots.map { "\($0.app) · \($0.name) · \($0.bundle)" })
        selection.setAccessibilityLabel("运行中的 SwiftUI 组件")
        let type = NSTextField(string: first.deletingPathExtension().lastPathComponent)
        type.setAccessibilityLabel("Swift 类型")
        let form = NSStackView(views: [NSTextField(labelWithString: "运行中的组件"), selection,
                                      NSTextField(labelWithString: "Swift 类型"), type])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 6
        for entry in [selection, type] { entry.widthAnchor.constraint(equalToConstant: 410).isActive = true }
        form.frame.size = form.fittingSize
        let alert = NSAlert()
        alert.messageText = "SwiftUI 热更新 · " + name
        alert.informativeText = "监听选中的 Swift 文件。保存后更新当前 Debug 页面。"
        alert.accessoryView = form
        alert.addButton(withTitle: "开始监听")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn, selection.indexOfSelectedItem >= 0 else { return }
        let slot = slots[selection.indexOfSelectedItem]
        let viewType = type.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard viewType.range(of: #"^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$"#, options: .regularExpression) != nil else {
            throw DeviceTools.failure("请输入 Swift 类型名，例如 LiveCard。")
        }
        let process = try watchProcess(device: device, slot: slot, sources: sources.urls, viewType: viewType)
        let report = DeviceReport(title: name + " · SwiftUI 热更新",
                                  body: "\(slot.app) · \(slot.name)\n关闭此窗口停止监听。\n\n")
        try report.stream(process, status: "监听源码保存", interruptOnClose: true)
    }
}
