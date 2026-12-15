import Cocoa

enum DeviceTools {
    static func simulatorApps(_ device: String) throws -> [String: [String: Any]] {
        let data = try run("xcrun", ["simctl", "listapps", device])
        guard let apps = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: [String: Any]] else {
            throw failure("无法解析应用清单")
        }
        return apps
    }

    static func process(_ tool: String, _ arguments: [String]) throws -> Process {
        let env = ProcessInfo.processInfo.environment
        var directories = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        directories += ["/usr/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let home = FileManager.default.homeDirectoryForCurrentUser
        directories += [home.appendingPathComponent(".local/bin").path, home.appendingPathComponent("go/bin").path]
        let sdk = env["ANDROID_HOME"] ?? env["ANDROID_SDK_ROOT"] ?? home.appendingPathComponent("Library/Android/sdk").path
        let sdkRoots = [sdk, "/opt/homebrew/share/android-commandlinetools", "/usr/local/share/android-commandlinetools"]
        directories += sdkRoots.flatMap { [$0 + "/platform-tools", $0 + "/emulator"] }
        let override = tool == "adb" ? env["SIM_USE_ADB"] : nil
        let projectTool = ["avdslim", "sqlcipher"].contains(tool)
            ? Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("tools/\(tool)").path : nil
        let candidates = tool.hasPrefix("/") ? [tool] : [override, projectTool].compactMap { $0 } + directories.map {
            URL(fileURLWithPath: $0).appendingPathComponent(tool).path
        }
        guard let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw failure("找不到工具 " + tool)
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        var environment = env
        environment["PATH"] = directories.joined(separator: ":")
        task.environment = environment
        return task
    }

    static func run(_ tool: String, _ arguments: [String], input: Data? = nil) throws -> Data {
        let task = try process(tool, arguments)
        let inputURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { if input != nil { try? FileManager.default.removeItem(at: inputURL) } }
        if let input {
            try input.write(to: inputURL, options: [.withoutOverwriting])
            task.standardInput = try FileHandle(forReadingFrom: inputURL)
        } else { task.standardInput = FileHandle.nullDevice }
        let output = Pipe()
        // Keep stdout parseable. Use a file for stderr so neither pipe can block the child.
        let errors = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: errors.path, contents: nil) else { throw failure("无法创建日志") }
        defer { try? FileManager.default.removeItem(at: errors) }
        let log = try FileHandle(forWritingTo: errors)
        defer { try? log.close() }
        task.standardOutput = output
        task.standardError = log
        try task.run()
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
        init(_ name: String) throws {
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                throw failure("设备 ID 无效")
            }
            let directory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/SimGrid/leases")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fd = open(directory.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw failure("无法打开设备锁") }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                throw failure("设备正由其他会话使用")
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
                    throw failure("缺少 SimSlim。请运行 ./scripts/setup.sh，或从「普通启动」选择设备。")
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
            guard min(screen.width, screen.height) > 0 else { throw failure("无法读取设备屏幕尺寸") }
            geometry = (pixels, screen)
        }

        func gesture(start: CGPoint, end: CGPoint, dragged: Bool, duration: Double, pixels: CGSize) throws {
            try prepare(pixels: pixels)
            guard let screen = geometry?.screen else { throw failure("设备屏幕尚未就绪") }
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
