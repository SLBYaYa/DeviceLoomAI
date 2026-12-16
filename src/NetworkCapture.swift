import Cocoa
import SQLite3
import UniformTypeIdentifiers
import WebKit

final class NetworkCapture: NSView, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    private final class Assets: NSObject, WKURLSchemeHandler {
        static let scheme = "deviceloom-capture"
        static let host = "panel"

        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            guard let url = task.request.url, url.host == Self.host else {
                task.didFailWithError(URLError(.unsupportedURL))
                return
            }
            let type: String
            switch url.path {
            case "/index.html": type = "text/html"
            case "/capture.css": type = "text/css"
            case "/capture.js", "/workspace.js", "/language.js": type = "text/javascript"
            default: task.didFailWithError(URLError(.resourceUnavailable)); return
            }
            let file = url.deletingPathExtension().lastPathComponent
            guard let resource = Bundle.main.url(forResource: file, withExtension: url.pathExtension,
                                                 subdirectory: "NetworkCapture"),
                  let data = try? Data(contentsOf: resource) else {
                task.didFailWithError(URLError(.resourceUnavailable))
                return
            }
            task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
    }

    private final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        weak var owner: NetworkCapture?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            guard let owner else { replyHandler(nil, L("抓包面板已关闭")); return }
            owner.userContentController(controller, didReceive: message, replyHandler: replyHandler)
        }
    }

    private let browser: WKWebView
    private let supportsTransparentPage: Bool
    private let work = DispatchQueue(label: "DeviceLoom.NetworkCapture", qos: .utility)
    private let setup = DispatchQueue(label: "DeviceLoom.NetworkCapture.Setup", qos: .utility)
    private let operations = DispatchQueue(label: "DeviceLoom.CaptureWorkspace", qos: .userInitiated)
    private let composer = DispatchQueue(label: "DeviceLoom.CaptureComposer", qos: .userInitiated)
    private let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/SimGrid/network-capture", isDirectory: true)
    private let runtime = CaptureRuntime()
    private var preparation: UUID?
    private var process: Process?
    private var processError = ""
    private var finishing: [() -> Void] = []
    private var stopping = false
    private var installedSimulatorCertificates: [String: Data] = [:]
    private var networkProfiles: [String: String] = [:]
    private var decryptDomains = UserDefaults.standard.string(forKey: "networkCapture.decryptDomains") ?? ""
    private var automaticHTTPS = UserDefaults.standard.object(forKey: "networkCapture.automaticHTTPS") as? Bool ?? true
    private var androidHTTPSDisabled = UserDefaults.standard.dictionary(forKey: "networkCapture.androidHTTPSDisabled") as? [String: String] ?? [:]
    var onClose: (() -> Void)?
    var onActivity: ((Bool) -> Void)?
    var isActive: Bool { preparation != nil || (process?.isRunning == true && !stopping) }

    override init(frame: NSRect) {
        let bridge = Bridge()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(Assets(), forURLScheme: Assets.scheme)
        config.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: "networkCapture")
        browser = WKWebView(frame: .zero, configuration: config)
        supportsTransparentPage = browser.responds(to: NSSelectorFromString("_setDrawsBackground:")) ||
            browser.responds(to: NSSelectorFromString("setDrawsBackground:"))
        super.init(frame: frame)
        bridge.owner = self
        browser.navigationDelegate = self
        browser.autoresizingMask = [.width, .height]
        browser.frame = bounds
        addSubview(browser)
        browser.load(URLRequest(url: URL(string: "\(Assets.scheme)://\(Assets.host)/index.html?lang=\(AppLanguage.current.rawValue)")!))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyWorkspaceAppearance()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        applyWorkspaceAppearance()
    }

    func applyWorkspaceAppearance() {
        browser.appearance = effectiveAppearance
        let glass = supportsTransparentPage && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        if supportsTransparentPage { browser.setValue(!glass, forKey: "drawsBackground") }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            browser.underPageBackgroundColor = glass ? .clear : .underPageBackgroundColor
            let colors: [String: NSColor] = [
                "--surface": .underPageBackgroundColor, "--subtle": .controlBackgroundColor,
                "--line": .separatorColor, "--ink": .labelColor, "--muted": .secondaryLabelColor
            ]
            let values = colors.compactMapValues { color -> String? in
                guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
                let components = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent]
                return "#" + components.map { String(format: "%02x", Int((min(1, max(0, $0)) * 255).rounded())) }.joined()
            }
            guard let data = try? JSONSerialization.data(withJSONObject: values),
                  let style = String(data: data, encoding: .utf8) else { return }
            browser.evaluateJavaScript("""
                document.documentElement?.toggleAttribute('data-native-glass', \(glass));
                for (const [name, value] of Object.entries(\(style))) {
                    document.documentElement?.style.setProperty(name, value);
                }
                """)
        }
    }

    func setPanelVisible(_ visible: Bool) {
        isHidden = !visible
        browser.evaluateJavaScript("window.capturePanelVisible = \(visible)")
    }

    func start(resume: Bool = false) {
        guard process == nil, preparation == nil else { return }
        processError = ""
        networkProfiles = [:]
        let request = UUID()
        preparation = request
        onActivity?(true)
        let runtime = runtime
        setup.async { [weak self] in
            let prepared = Result { (try runtime.prepare(), try runtime.script("capture_service.py")) }
            DispatchQueue.main.async {
                guard let self, self.preparation == request else { return }
                self.preparation = nil
                switch prepared {
                case .success(let (python, service)): self.launch(python: python, service: service, resume: resume)
                case .failure(let error):
                    self.processError = error.localizedDescription
                    self.onActivity?(false)
                }
            }
        }
    }

    private func launch(python: URL, service: URL, resume: Bool) {
        let task = Process()
        task.executableURL = python
        task.arguments = ["-B", service.path, "--parent", String(ProcessInfo.processInfo.processIdentifier),
                          "--decrypt", decryptDomains]
        if automaticHTTPS { task.arguments?.append("--auto-debug-https") }
        if let selection = try? JSONSerialization.data(withJSONObject: androidHTTPSDisabled) {
            task.arguments?.append(contentsOf: ["--android-disabled-https", String(decoding: selection, as: UTF8.self)])
        }
        if resume { task.arguments?.append("--resume") }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let errors = try? FileHandle(forWritingTo: log) else {
            processError = L("无法打开抓包日志。")
            onActivity?(false)
            return
        }
        task.standardError = errors
        task.standardOutput = FileHandle.nullDevice
        task.terminationHandler = { [weak self] task in
            try? errors.close()
            let reader = try? FileHandle(forReadingFrom: log)
            let message = String(decoding: (try? reader?.read(upToCount: 4096)) ?? Data(), as: UTF8.self)
            try? reader?.close()
            try? FileManager.default.removeItem(at: log)
            DispatchQueue.main.async {
                guard let self else { return }
                self.process = nil
                self.stopping = false
                if task.terminationStatus != 0 { self.processError = message.isEmpty ? L("抓包进程退出") : message }
                self.onActivity?(false)
                let completions = self.finishing
                self.finishing.removeAll()
                completions.forEach { $0() }
            }
        }
        do {
            try task.run()
            process = task
            onActivity?(true)
        } catch {
            try? errors.close()
            try? FileManager.default.removeItem(at: log)
            processError = error.localizedDescription
            onActivity?(false)
        }
    }

    func stop(_ completion: (() -> Void)? = nil) {
        if preparation != nil {
            preparation = nil
            onActivity?(false)
        }
        guard let process else { completion?(); return }
        if let completion { finishing.append(completion) }
        guard !stopping else { return }
        stopping = true
        if process.isRunning { process.terminate() }
    }

    private func setDomains(_ domains: String, device: String? = nil) throws {
        let entries = domains.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let domain = #"^(?:\*\.)?[a-zA-Z0-9][a-zA-Z0-9.-]{0,251}$"#
        guard entries.count <= 40,
              entries.allSatisfy({ $0.range(of: domain, options: .regularExpression) != nil }) else {
            throw DeviceTools.failure(L("请输入有效的解密域名，最多 40 个。"))
        }
        let value = entries.joined(separator: ",")
        if device != nil, process?.isRunning != true || stopping {
            throw DeviceTools.failure(L("继续抓包后可应用设备域名。"))
        }
        if let process, process.isRunning, !stopping {
            var request: [String: Any] = ["pid": process.processIdentifier, "domains": value]
            if let device { request["device"] = device }
            let update = try JSONSerialization.data(withJSONObject: request)
            try update.write(to: root.appendingPathComponent("decrypt-settings.json"), options: .atomic)
        }
        if device == nil {
            decryptDomains = value
            UserDefaults.standard.set(value, forKey: "networkCapture.decryptDomains")
        }
    }

    private func setAutomaticHTTPS(_ enabled: Bool, androidDisabled: [String: String], retryAndroid: [String: String] = [:]) throws {
        if let process, process.isRunning, !stopping {
            let request: [String: Any] = ["pid": process.processIdentifier, "enabled": enabled,
                                          "androidDisabled": androidDisabled, "retryAndroid": retryAndroid]
            let update = try JSONSerialization.data(withJSONObject: request)
            try update.write(to: root.appendingPathComponent("auto-https-settings.json"), options: .atomic)
        }
        automaticHTTPS = enabled
        androidHTTPSDisabled = androidDisabled
        UserDefaults.standard.set(enabled, forKey: "networkCapture.automaticHTTPS")
        UserDefaults.standard.set(androidDisabled, forKey: "networkCapture.androidHTTPSDisabled")
    }

    private func androidCaptureRoute(_ request: [String: Any]) -> (id: String, serial: String, avd: String)? {
        guard let id = request["device"] as? String,
              id.range(of: #"^android:emulator-[0-9]{1,8}$"#, options: .regularExpression) != nil else { return nil }
        return Self.read(root.appendingPathComponent("requests.sqlite")) { db in
            guard let row = Self.rows(db, """
                SELECT value FROM capture_state, json_each(capture_state.data, '$.devices')
                WHERE json_extract(value, '$.udid') = ? AND json_extract(value, '$.state') = 'active'
                """, argument: id).first, let avd = Self.object(row)?["avdName"] as? String, !avd.isEmpty else { return nil }
            return (id, String(id.dropFirst("android:".count)), avd)
        } ?? nil
    }

    private func prepareAndroidCertificate(_ serial: String, avd: String, reply: @escaping (Any?, String?) -> Void) {
        work.async {
            do {
                let result = try DeviceTools.run("adb", ["-s", serial, "emu", "avd", "name"])
                let current = String(decoding: result, as: UTF8.self).split(whereSeparator: \.isNewline).first
                guard let current, current == avd else { throw DeviceTools.failure(L("Android 模拟器已更换，请重新选择。")) }
                let certificate = self.root.appendingPathComponent("ca/mitmproxy-ca-cert.pem")
                guard FileManager.default.fileExists(atPath: certificate.path) else { throw DeviceTools.failure(L("启动抓包后会生成调试证书。")) }
                _ = try DeviceTools.run("adb", ["-s", serial, "push", certificate.path, "/sdcard/Download/DeviceLoomAI-Capture.crt"])
                _ = try DeviceTools.run("adb", ["-s", serial, "shell", "am", "start", "-a", "android.settings.SECURITY_SETTINGS"])
                DispatchQueue.main.async { reply(true, nil) }
            } catch { DispatchQueue.main.async { reply(nil, error.localizedDescription) } }
        }
    }

    // Runs on the capture work queue. Trust applies to this simulator only.
    private func installSimulatorCertificate(_ device: String, force: Bool) throws {
        let certificate = root.appendingPathComponent("ca/mitmproxy-ca-cert.pem")
        guard let contents = try? Data(contentsOf: certificate) else {
            throw DeviceTools.failure(L("启动抓包后可安装调试证书。"))
        }
        if !force && installedSimulatorCertificates[device] == contents { return }
        _ = try DeviceTools.run("xcrun", ["simctl", "keychain", device, "add-root-cert", certificate.path])
        installedSimulatorCertificates[device] = contents
    }

    private func prepareSimulatorHTTPS(_ device: String, host: String, retry: Bool,
                                       reply: @escaping (Any?, String?) -> Void) {
        guard let process, process.isRunning, !stopping else { reply(nil, L("继续抓包后可开启 HTTPS 解密。")); return }
        work.async {
            do {
                try self.installSimulatorCertificate(device, force: retry)
                DispatchQueue.main.async {
                    guard self.process === process, process.isRunning, !self.stopping else {
                        reply(nil, L("证书已安装到模拟器。继续抓包后可开启解密。"))
                        return
                    }
                    do {
                        let action = UUID().uuidString
                        let directory = self.root.appendingPathComponent("https-actions", isDirectory: true)
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                                attributes: [.posixPermissions: 0o700])
                        let data = try JSONSerialization.data(withJSONObject: [
                            "pid": process.processIdentifier, "device": device, "host": host
                        ] as [String: Any])
                        try data.write(to: directory.appendingPathComponent(action + ".json"), options: .atomic)
                        reply(action, nil)
                    } catch { reply(nil, error.localizedDescription) }
                }
            } catch {
                DispatchQueue.main.async { reply(nil, error.localizedDescription) }
            }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.scheme == Assets.scheme,
              message.frameInfo.request.url?.host == Assets.host,
              let request = message.body as? [String: Any], let action = request["action"] as? String else {
            replyHandler(nil, L("无效的抓包面板请求")); return
        }
        switch action {
        case "snapshot":
            let version = request["version"] as? String
            let running = process != nil
            let preparing = preparation != nil
            let isStopping = stopping
            let serviceError = processError
            let showResponse = CommandLine.arguments.contains("--resume-network-capture")
            let database = root.appendingPathComponent("requests.sqlite")
            let configuredDomains = decryptDomains
            let automaticHTTPS = automaticHTTPS
            work.async {
                let update = Self.read(database) { db -> [String: Any] in
                    let raw = Self.rows(db, "SELECT data FROM capture_state WHERE id = 1").first ?? "{}"
                    let sequence = Self.rows(db, "SELECT latest_seq || '/' || cleared_before FROM capture_log WHERE id = 1").first
                        ?? Self.rows(db, "SELECT CAST(COALESCE(max(seq), 0) AS TEXT) FROM requests").first ?? "0"
                    let token = [raw, sequence, String(running), String(preparing), String(isStopping), serviceError, configuredDomains,
                                 String(automaticHTTPS)].joined(separator: "|")
                    if token == version { return ["version": token] }
                    let state = Self.object(raw) ?? [:]
                    let items = Self.rows(db, "SELECT meta FROM requests ORDER BY seq DESC").compactMap(Self.object)
                    return ["version": token, "state": state, "items": items, "running": running,
                            "preparing": preparing, "stopping": isStopping, "error": serviceError, "configuredDomains": configuredDomains,
                            "automaticHTTPS": automaticHTTPS, "showResponse": showResponse]
                } ?? ["state": [:], "items": [], "running": running, "preparing": preparing, "stopping": isStopping,
                      "error": serviceError, "configuredDomains": configuredDomains, "automaticHTTPS": automaticHTTPS,
                      "showResponse": showResponse]
                DispatchQueue.main.async { replyHandler(update, nil) }
            }
        case "detail":
            guard let id = request["id"] as? String, UUID(uuidString: id) != nil else {
                replyHandler(nil, L("请求 ID 无效")); return
            }
            let database = root.appendingPathComponent("requests.sqlite")
            work.async {
                let result = Self.read(database) { db in
                    Self.rows(db, "SELECT detail FROM requests WHERE id = ?", argument: id).first.flatMap(Self.object)
                } ?? nil
                DispatchQueue.main.async { replyHandler(result, result == nil ? L("请求已不在当前会话") : nil) }
            }
        case "webSocketMessages":
            guard let id = request["id"] as? String, UUID(uuidString: id) != nil else {
                replyHandler(nil, L("请求 ID 无效")); return
            }
            let database = root.appendingPathComponent("requests.sqlite")
            work.async {
                let messages = Self.read(database) { db in
                    Self.rows(db, """
                        SELECT json_set(data, '$.sequence', seq) FROM websocket_messages
                        WHERE request_id = ? ORDER BY seq DESC LIMIT 100
                        """, argument: id).compactMap(Self.object)
                } ?? []
                DispatchQueue.main.async { replyHandler(messages, nil) }
            }
        case "networkProfile":
            guard let process, process.isRunning, !stopping,
                  let profile = request["profile"] as? String, ["normal", "mobile", "slow", "latency"].contains(profile),
                  let device = request["device"] as? String, (1...100).contains(device.utf8.count) else {
                replyHandler(nil, L("开始抓包并选择有效的弱网配置。")); return
            }
            var desired = device == "*" ? [:] : networkProfiles
            desired[device] = profile
            do {
                let data = try JSONSerialization.data(withJSONObject: ["pid": process.processIdentifier, "profiles": desired])
                try data.write(to: root.appendingPathComponent("network-profile.json"), options: .atomic)
                networkProfiles = desired
                replyHandler(true, nil)
            } catch { replyHandler(nil, error.localizedDescription) }
        case "copyText":
            guard let text = request["text"] as? String, !text.isEmpty, text.utf8.count <= 1_048_576 else {
                replyHandler(nil, L("没有可复制的内容，或内容超过 1 MB。")); return
            }
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            if clipboard.setString(text, forType: .string) { replyHandler(true, nil) }
            else { replyHandler(nil, L("无法写入剪贴板。")) }
        case "start":
            do {
                if let domains = request["domains"] as? String { try setDomains(domains) }
                start(resume: request["resume"] as? Bool == true)
                replyHandler(true, nil)
            } catch { replyHandler(nil, error.localizedDescription) }
        case "decryptDomains":
            guard let domains = request["domains"] as? String else {
                replyHandler(nil, L("解密域名无效")); return
            }
            do {
                try setDomains(domains, device: request["device"] as? String)
                replyHandler(true, nil)
            } catch { replyHandler(nil, error.localizedDescription) }
        case "automaticHTTPS":
            guard let enabled = request["enabled"] as? Bool else {
                replyHandler(nil, L("自动解密设置无效")); return
            }
            do {
                try setAutomaticHTTPS(enabled, androidDisabled: androidHTTPSDisabled)
                replyHandler(true, nil)
            } catch { replyHandler(nil, error.localizedDescription) }
        case "prepareAndroidCertificate", "androidAutomaticHTTPS", "retryAndroidHTTPS":
            guard process?.isRunning == true, !stopping, let route = androidCaptureRoute(request) else {
                replyHandler(nil, L("请选择已接入抓包的 Android 模拟器。")); return
            }
            if action == "prepareAndroidCertificate" {
                prepareAndroidCertificate(route.serial, avd: route.avd, reply: replyHandler)
            } else if let enabled = request["enabled"] as? Bool ?? (action == "retryAndroidHTTPS" ? true : nil) {
                var disabled = androidHTTPSDisabled
                disabled[route.id] = enabled ? nil : route.avd
                do {
                    try setAutomaticHTTPS(automaticHTTPS, androidDisabled: disabled,
                                          retryAndroid: enabled ? [route.id: route.avd] : [:])
                    replyHandler(true, nil)
                } catch { replyHandler(nil, error.localizedDescription) }
            } else {
                replyHandler(nil, L("Android 解密设置无效。"))
            }
        case "showAuthorization":
            let url = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.system_extension.network_extension.extension-point")!
            if NSWorkspace.shared.open(url) { replyHandler(true, nil) }
            else { replyHandler(nil, L("无法打开 macOS 网络扩展设置。")) }
        case "trustSimulator":
            guard let id = request["device"] as? String, UUID(uuidString: id)?.uuidString == id else {
                replyHandler(nil, L("请选择在线的 iOS 模拟器")); return
            }
            work.async {
                do {
                    try self.installSimulatorCertificate(id, force: true)
                    DispatchQueue.main.async { replyHandler(true, nil) }
                } catch {
                    DispatchQueue.main.async { replyHandler(nil, error.localizedDescription) }
                }
            }
        case "prepareSimulatorHTTPS":
            guard let id = request["device"] as? String, UUID(uuidString: id)?.uuidString == id,
                  let host = request["host"] as? String,
                  host.range(of: #"^[a-zA-Z0-9:][a-zA-Z0-9.:-]{0,252}$"#, options: .regularExpression) != nil else {
                replyHandler(nil, L("请选择 iOS 模拟器上的有效域名。")); return
            }
            prepareSimulatorHTTPS(id, host: host, retry: request["retry"] as? Bool == true, reply: replyHandler)
        case "stop":
            stop()
            replyHandler(true, nil)
        case "close":
            onClose?()
            replyHandler(true, nil)
        case "certificate":
            let certificate = root.appendingPathComponent("ca/mitmproxy-ca-cert.pem")
            if FileManager.default.fileExists(atPath: certificate.path) {
                NSWorkspace.shared.activateFileViewerSelecting([certificate])
                replyHandler(true, nil)
            } else {
                replyHandler(nil, L("启动抓包后会生成调试证书。"))
            }
        case "export":
            var exportRequest = request
            exportRequest["command"] = request["session"] == nil ? "exportHAR" : "archiveHAR"
            export(exportRequest, reply: replyHandler)
        case "clearRequests":
            guard let window else { replyHandler(nil, L("抓包窗口已关闭。")); return }
            let alert = NSAlert()
            alert.messageText = L("清空未固定的抓包记录？")
            alert.informativeText = L("会清空所有设备的未固定记录。已固定的请求与已保存的会话会保留。")
            alert.addButton(withTitle: L("取消"))
            alert.addButton(withTitle: L("清空记录"))
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertSecondButtonReturn, let self else { replyHandler(NSNull(), nil); return }
                self.runWorkspace(["command": "clearRequests"], reply: replyHandler)
            }
        case "importHAR":
            importHAR(replyHandler)
        case "workspace":
            let allowed = ["snippets", "marks", "mark", "sessions", "saveSession", "sessionRows", "sessionDetail",
                           "compareSessions", "importCurl", "send", "presets", "savePreset", "performance",
                           "linkIssue", "nearbyIssues"]
            guard let command = request["command"] as? String, allowed.contains(command) else {
                replyHandler(nil, L("未知抓包工作台操作。")); return
            }
            runWorkspace(request, reply: replyHandler)
        case "captureRule", "resolveBreakpoint":
            guard let process, process.isRunning, !stopping else { replyHandler(nil, L("请先开始抓包。")); return }
            var operation = request
            operation["command"] = action == "captureRule" ? "updateRules" : "breakpoint"
            operation["pid"] = process.processIdentifier
            runWorkspace(operation, reply: replyHandler)
        case "openFixture":
            openFixture(replyHandler)
        case "appLogs":
            guard let id = request["device"] as? String, UUID(uuidString: id)?.uuidString == id else {
                replyHandler(nil, L("请选择 iOS 模拟器查看应用日志。")); return
            }
            work.async {
                do {
                    let targets = try Self.logTargets(for: id)
                    DispatchQueue.main.async {
                        guard !targets.isEmpty else { replyHandler(nil, L("这台模拟器还没有运行中的 App。")); return }
                        self.chooseLogs(for: id, targets: targets)
                        replyHandler(true, nil)
                    }
                } catch {
                    DispatchQueue.main.async { replyHandler(nil, error.localizedDescription) }
                }
            }
        default:
            replyHandler(nil, L("未知操作"))
        }
    }

    private struct LogTarget {
        let name: String
        let executable: String
        let bundle: String
        let pid: Int
    }

    private static func logTargets(for device: String) throws -> [LogTarget] {
        let list = try DeviceTools.run("sim-use", ["app-state", "--json", "--device", device])
        let result = try JSONSerialization.jsonObject(with: list) as? [String: Any]
        let running = (result?["data"] as? [String: Any])?["apps"] as? [[String: Any]] ?? []
        let installed = try DeviceTools.simulatorApps(device)
        return running.compactMap { app in
            guard let bundle = app["bundleId"] as? String, !bundle.hasPrefix("com.apple."),
                  let pid = app["pid"] as? Int, pid > 0,
                  let info = installed[bundle], let executable = info["CFBundleExecutable"] as? String,
                  executable.range(of: #"^[\p{L}\p{N}_. -]{1,128}$"#, options: .regularExpression) != nil else { return nil }
            let name = (info["CFBundleDisplayName"] ?? info["CFBundleName"]) as? String ?? bundle
            return LogTarget(name: name, executable: executable, bundle: bundle, pid: pid)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func chooseLogs(for device: String, targets: [LogTarget]) {
        guard let window else { return }
        if targets.count == 1 {
            openLogs(for: device, target: targets[0])
            return
        }
        let alert = NSAlert()
        alert.messageText = L("查看应用日志")
        let choices = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        for target in targets { choices.addItem(withTitle: target.name + " · " + target.bundle) }
        alert.accessoryView = choices
        alert.addButton(withTitle: L("查看"))
        alert.addButton(withTitle: L("取消"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, targets.indices.contains(choices.indexOfSelectedItem) else { return }
            self?.openLogs(for: device, target: targets[choices.indexOfSelectedItem])
        }
    }

    private func openLogs(for device: String, target: LogTarget) {
        let predicate = "processID == \(target.pid) AND process == \"\(target.executable)\""
        let prefix = ["simctl", "spawn", device, "log"]
        work.async {
            let history = try? DeviceTools.run("xcrun", prefix + ["show", "--last", "1m", "--style", "compact", "--info", "--predicate", predicate])
            let text = history.map { String(decoding: $0.suffix(64_000), as: UTF8.self) } ?? ""
            DispatchQueue.main.async {
                do {
                    let stream = try DeviceTools.process("xcrun", prefix + ["stream", "--style", "compact", "--level", "debug", "--predicate", predicate])
                    try DeviceReport(title: target.name + L(" · 应用日志"), body: text).stream(stream)
                } catch { NSApp.presentError(error) }
            }
        }
    }

    private func workspaceOutput(_ request: [String: Any]) throws -> Data {
        let script = try runtime.script("capture_workspace.py")
        guard let python = runtime.installedPython else { throw DeviceTools.failure(L("请先点击开始，准备抓包组件。")) }
        let data = try JSONSerialization.data(withJSONObject: request)
        return try DeviceTools.run(python.path, ["-B", script.path, "--root", root.path], input: data)
    }

    private func runWorkspace(_ request: [String: Any], reply: @escaping (Any?, String?) -> Void) {
        let queue = request["command"] as? String == "send" ? composer : operations
        queue.async {
            do {
                let result = try JSONSerialization.jsonObject(with: self.workspaceOutput(request))
                DispatchQueue.main.async { reply(result, nil) }
            } catch { DispatchQueue.main.async { reply(nil, error.localizedDescription) } }
        }
    }

    private func importHAR(_ reply: @escaping (Any?, String?) -> Void) {
        guard let window else { reply(nil, L("抓包窗口已关闭。")); return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "har") ?? .json, .json]
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let file = panel.url, let self else { reply(NSNull(), nil); return }
            self.runWorkspace(["command": "importHAR", "path": file.path], reply: reply)
        }
    }

    private func openFixture(_ reply: @escaping (Any?, String?) -> Void) {
        guard let window else { reply(nil, L("抓包窗口已关闭。")); return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .json]
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { reply(NSNull(), nil); return }
            do {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let bytes = try file.read(upToCount: 65_537) ?? Data()
                guard bytes.count <= 65_536, let text = String(data: bytes, encoding: .utf8) else {
                    reply(nil, L("请选择不超过 64 KiB 的 UTF-8 文本。")); return
                }
                reply(text, nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }

    private func export(_ request: [String: Any], reply: @escaping (Any?, String?) -> Void) {
        guard let window else { reply(nil, L("抓包窗口已关闭。")); return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "DeviceLoomAI.har"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let destination = panel.url, let self else { reply(false, nil); return }
            self.operations.async {
                do {
                    let data = try self.workspaceOutput(request)
                    try data.write(to: destination, options: .atomic)
                    DispatchQueue.main.async { reply(true, nil) }
                } catch { DispatchQueue.main.async { reply(nil, error.localizedDescription) } }
            }
        }
    }

    private static func read<T>(_ url: URL, read: (OpaquePointer) -> T) -> T? {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        guard status == SQLITE_OK, let db else { return nil }
        sqlite3_busy_timeout(db, 200)
        return read(db)
    }

    private static func rows(_ db: OpaquePointer, _ query: String, argument: String? = nil) -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        if let argument {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(statement, 1, argument, -1, transient)
        }
        var values: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let data = sqlite3_column_text(statement, 0) { values.append(String(cString: data)) }
        }
        return values
    }

    private static func object(_ data: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(data.utf8))) as? [String: Any]
    }
}
