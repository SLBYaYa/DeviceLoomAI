import Cocoa

enum DeviceTools {
    static func projectRoot(for bundle: Bundle = .main) -> URL {
        if let runtime = bundle.resourceURL?.appendingPathComponent("Runtime", isDirectory: true),
           FileManager.default.isExecutableFile(atPath: runtime.appendingPathComponent("build/agent-venv/bin/python").path) {
            return runtime
        }
        if let path = bundle.object(forInfoDictionaryKey: "DeviceLoomProjectRoot") as? String, path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
    }

    static var managedAndroidRoot: URL {
        if let path = ProcessInfo.processInfo.environment["DEVICELOOM_ANDROID_ROOT"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SimGrid/Android", isDirectory: true)
    }

    static var androidSDKRoots: [URL] {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configured = [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"]].compactMap { $0 }.filter { !$0.isEmpty }
        return configured.map { URL(fileURLWithPath: $0, isDirectory: true) } + [
            home.appendingPathComponent("Library/Android/sdk", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/share/android-commandlinetools", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/share/android-commandlinetools", isDirectory: true),
            managedAndroidRoot.appendingPathComponent("sdk", isDirectory: true),
        ]
    }

    static func simulatorApps(_ device: String, timeout: TimeInterval? = nil) throws -> [String: [String: Any]] {
        let data = try run("xcrun", ["simctl", "listapps", device], timeout: timeout)
        guard let apps = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: [String: Any]] else {
            throw failure(L("无法解析应用清单"))
        }
        return apps
    }

    static func process(_ tool: String, _ arguments: [String], environment overrides: [String: String] = [:]) throws -> Process {
        let env = ProcessInfo.processInfo.environment
        var directories = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        directories += ["/usr/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let home = FileManager.default.homeDirectoryForCurrentUser
        directories += [home.appendingPathComponent(".local/bin").path, home.appendingPathComponent("go/bin").path]
        directories += androidSDKRoots.flatMap { [$0.appendingPathComponent("platform-tools").path, $0.appendingPathComponent("emulator").path] }
        let override = tool == "adb" ? env["SIM_USE_ADB"] : nil
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("Runtime/build")
        let hasRuntime = bundled.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        if let bundled, hasRuntime {
            directories.insert(bundled.appendingPathComponent("tools").path, at: 0)
            if tool == "python3" { directories.insert(bundled.appendingPathComponent("agent-venv/bin").path, at: 0) }
        }
        let projectTool = ["avdslim", "sqlcipher"].contains(tool)
            ? projectRoot().appendingPathComponent("build/tools/\(tool)").path : nil
        let candidates = tool.hasPrefix("/") ? [tool] : [override, projectTool].compactMap { $0 } + directories.map {
            URL(fileURLWithPath: $0).appendingPathComponent(tool).path
        }
        guard let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw failure(L("找不到工具 ") + tool)
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        var environment = env
        environment["PATH"] = directories.joined(separator: ":")
        if hasRuntime {
            environment["PYTHONDONTWRITEBYTECODE"] = "1"
            environment["PYTHONNOUSERSITE"] = "1"
            environment.removeValue(forKey: "PYTHONHOME")
            environment.removeValue(forKey: "PYTHONPATH")
        }
        environment.merge(overrides) { _, value in value }
        task.environment = environment
        return task
    }

    static func run(_ tool: String, _ arguments: [String], input: Data? = nil, environment: [String: String] = [:],
                    timeout: TimeInterval? = nil) throws -> Data {
        let task = try process(tool, arguments, environment: environment)
        let inputURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { if input != nil { try? FileManager.default.removeItem(at: inputURL) } }
        if let input {
            try input.write(to: inputURL, options: [.withoutOverwriting])
            task.standardInput = try FileHandle(forReadingFrom: inputURL)
        } else { task.standardInput = FileHandle.nullDevice }
        let output = Pipe()
        // Keep stdout parseable. Use a file for stderr so neither pipe can block the child.
        let errors = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: errors.path, contents: nil) else { throw failure(L("无法创建日志")) }
        defer { try? FileManager.default.removeItem(at: errors) }
        let log = try FileHandle(forWritingTo: errors)
        defer { try? log.close() }
        task.standardOutput = output
        task.standardError = log
        try task.run()
        var deadline: DispatchWorkItem?
        if let timeout {
            let item = DispatchWorkItem { [weak task] in
                if let task, task.isRunning { task.terminate() }
            }
            deadline = item
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: item)
        }
        defer { deadline?.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            let message = (try? String(contentsOf: errors, encoding: .utf8)) ?? ""
            let details = message.isEmpty ? String(decoding: data.prefix(16_384), as: UTF8.self) : message
            throw failure(details.isEmpty ? "\(tool) exited \(task.terminationStatus)" : details)
        }
        return data
    }

    final class Lease {
        private let descriptor: Int32
        static func isBusy(_ error: Error) -> Bool {
            (error as NSError).domain == "DeviceLoom.Lease" && (error as NSError).code == Int(EWOULDBLOCK)
        }
        init(_ name: String, directory: URL? = nil, wait: Bool = false) throws {
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                throw failure(L("设备 ID 无效"))
            }
            let directory = directory ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/SimGrid/leases")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fd = open(directory.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw failure(L("无法打开设备锁")) }
            let flags = wait ? LOCK_EX : LOCK_EX | LOCK_NB
            var result: Int32
            repeat { result = flock(fd, flags) } while result != 0 && errno == EINTR
            guard result == 0 else {
                let code = errno
                close(fd)
                throw NSError(domain: "DeviceLoom.Lease", code: Int(code),
                              userInfo: [NSLocalizedDescriptionKey: L("设备正由其他会话使用")])
            }
            descriptor = fd
        }
        deinit { close(descriptor) }
    }

    static func changeServices(device: String, mode: String) throws {
        let lease = try Lease(device.uppercased())
        try withExtendedLifetime(lease) {
            let args = mode == "on" ? ["on", device, "--no-reboot"] : ["off", device]
            _ = try run("simslim", args)
        }
    }

    static func bootIOSSimulator(_ device: String, slim: Bool = true) throws {
        let lease = try Lease(device.uppercased())
        try withExtendedLifetime(lease) {
            if slim {
                guard (try? process("simslim", [])) != nil else {
                    throw failure(L("缺少 SimSlim。请运行 ./scripts/setup.sh，或从「普通启动」选择设备。"))
                }
                _ = try run("simslim", ["boot", device])
                _ = try run("simslim", ["on", device, "--no-reboot"])
            } else {
                _ = try run("xcrun", ["simctl", "bootstatus", device, "-b"])
            }
        }
    }

    static func simulatorNavigation(_ button: String, device: String) throws {
        if button == "recents", let helper = Bundle.main.url(forResource: "simgrid-fold", withExtension: nil) {
            _ = try run("xcrun", ["simctl", "spawn", device, helper.path, "home", "2"])
        } else if button == "recents" {
            _ = try run("sim-use", ["ios", "batch", "--device", device,
                                   "--step", "button home", "--step", "sleep 0.12", "--step", "button home"])
        } else {
            _ = try run("sim-use", ["button", "home", "--device", device])
        }
    }

    static func failure(_ text: String) -> NSError {
        NSError(domain: "SimGrid", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    struct Outline: Decodable {
        struct Device: Decodable {
            struct Screen: Decodable { let width, height: CGFloat }
            let screen: Screen
        }
        let data: Device
    }

    // Owned by one card and accessed only on its serial input queue.
    final class Input {
        let device: String
        private var geometry: (pixels: CGSize, screen: Outline.Device.Screen)?

        init(device: String) { self.device = device }

        func prepare(pixels: CGSize) throws {
            guard geometry?.pixels != pixels else { return }
            let data = try run("sim-use", ["ui", "--json", "--no-raw", "--device", device])
            let screen = try JSONDecoder().decode(Outline.self, from: data).data.screen
            guard min(screen.width, screen.height) > 0 else { throw failure(L("无法读取设备屏幕尺寸")) }
            geometry = (pixels, screen)
        }

        func gesture(start: CGPoint, end: CGPoint, dragged: Bool, duration: Double, pixels: CGSize) throws {
            try prepare(pixels: pixels)
            guard let screen = geometry?.screen else { throw failure(L("设备屏幕尚未就绪")) }
            let portrait = pixels.height >= pixels.width
            let short = min(screen.width, screen.height), long = max(screen.width, screen.height)
            let width = portrait ? short : long, height = portrait ? long : short
            func point(_ fraction: CGPoint) -> (Int, Int) {
                (Int(min(width - 1, max(0, width * fraction.x))), Int(min(height - 1, max(0, height * fraction.y))))
            }
            let (x, y) = point(start), (ex, ey) = point(end)
            let space = portrait ? "native" : "ui"
            var args: [String]
            if dragged {
                args = ["swipe", "--from", "\(x),\(y)", "--to", "\(ex),\(ey)", "--duration", String(duration), "--coordinate-space", space]
            } else if portrait && duration < 0.3 {
                args = ["tap", "--point", "\(x),\(y)", "--duration", "0.05"]
            } else {
                args = ["touch", "--x", String(x), "--y", String(y), "--down", "--up", "--delay", String(duration), "--coordinate-space", space]
            }
            do { _ = try run("sim-use", args + ["--device", device]) }
            catch { geometry = nil; throw error }
        }
    }
}
