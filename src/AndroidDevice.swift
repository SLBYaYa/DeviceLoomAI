import Cocoa
import ImageIO

struct AndroidDevice {
    let serial: String
    let name: String
    var supportsResourceTuning: Bool { serial.range(of: #"^emulator-[0-9]+$"#, options: .regularExpression) != nil }
    var supportsFolding: Bool {
        guard supportsResourceTuning, !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return false }
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let directories = [environment["ANDROID_AVD_HOME"].map { URL(fileURLWithPath: $0) },
                           home.appendingPathComponent(".android/avd"),
                           DeviceTools.managedAndroidRoot.appendingPathComponent("avd")].compactMap { $0 }
        for directory in directories {
            let config = directory.appendingPathComponent("\(name).avd/config.ini")
            if let contents = try? String(contentsOf: config, encoding: .utf8) {
                return contents.range(of: #"(?m)^hw\.sensor\.hinge\s*=\s*yes\s*$"#, options: .regularExpression) != nil
            }
        }
        return false
    }

    enum ResourceAction: String {
        case measure, slim = "on", restore = "off"
    }

    private static let preservedSettings = "--skip=animations,bluetooth,bglimit,sync,location,setup"

    func shutdown() throws {
        guard supportsResourceTuning else { throw DeviceTools.failure(L("关机操作仅适用于 Android 模拟器。")) }
        let runtime = CaptureRuntime()
        if let python = runtime.installedPython, let script = try? runtime.script("capture_service.py") {
            _ = try DeviceTools.run(python.path, ["-B", script.path, "--shutdown-android", serial])
        } else {
            let output = try DeviceTools.run("adb", ["-s", serial, "emu", "kill"])
            let response = String(decoding: output, as: UTF8.self)
            if response.split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix("KO:") }) {
                throw DeviceTools.failure(response)
            }
        }
    }

    func resources(_ action: ResourceAction) throws -> Data {
        guard supportsResourceTuning else { throw DeviceTools.failure(L("avdslim 仅支持 Android 模拟器。")) }
        try Self.requireAVDSlim(writes: action != .measure)
        return try runResourceAction(action)
    }

    private func runResourceAction(_ action: ResourceAction) throws -> Data {
        let args = [action.rawValue, serial] + (action == .slim ? [Self.preservedSettings] : [])
        return try DeviceTools.run("avdslim", args)
    }

    private static func requireAVDSlim(writes: Bool) throws {
        guard (try? DeviceTools.process("avdslim", [])) != nil else {
            throw DeviceTools.failure(L("缺少 avdslim。请在 DeviceLoomAI 项目目录运行 ./scripts/setup.sh，或选择「普通启动」。"))
        }
        if writes {
            let output = String(decoding: try DeviceTools.run("avdslim", ["version"]), as: UTF8.self)
            let version = output.split { !$0.isASCII || (!$0.isNumber && $0 != ".") }
                .compactMap { token -> [Int]? in
                    let components = token.split(separator: ".", omittingEmptySubsequences: false)
                    let values = components.compactMap { Int($0) }
                    return components.count == 3 && values.count == 3 ? values : nil
                }.first
            guard let version, !version.lexicographicallyPrecedes([1, 0, 18]) else {
                throw DeviceTools.failure(L("精简和恢复需要 avdslim 1.0.18 或更新版本，以恢复精简前的设置。"))
            }
        }
    }

    static func installedAVDs() throws -> [String] {
        let data = try DeviceTools.run("emulator", ["-list-avds"])
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map(String.init).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func bootAVD(_ name: String, slim: Bool = true) throws {
        let launchLease = try DeviceTools.Lease("android-avd:" + name)
        try withExtendedLifetime(launchLease) {
            _ = try DeviceTools.process("adb", [])
            guard try runningAVD(named: name) == nil else {
                throw DeviceTools.failure(L("\(name) 已经启动。可从设备卡片管理内存与服务。"))
            }
            if slim {
                // avdslim interprets numeric targets as AVD indices.
                guard !name.hasPrefix("-"), Int(name) == nil else {
                    throw DeviceTools.failure(L("avdslim 会将此 AVD 名称解析为参数或序号。请从「普通启动」选择该设备。"))
                }
                try requireAVDSlim(writes: true)
                _ = try DeviceTools.run("avdslim", ["start", name, "--headless", "--cold", "--no-slim",
                                                    "--", "-no-snapshot-save"])
                // Apply guest changes after acquiring the lease for the new ADB serial.
                let device = try waitForAVD(named: name)
                let lease = try DeviceTools.Lease("android:" + device.serial)
                _ = try withExtendedLifetime(lease) { try device.runResourceAction(.slim) }
            } else {
                try bootStockAVD(name)
            }
        }
    }

    private static func runningAVD(named name: String) throws -> AndroidDevice? {
        try connected().first { $0.supportsResourceTuning && $0.name == name }
    }

    static func waitForAVD(named name: String, startupError: () -> Error? = { nil }) throws -> AndroidDevice {
        let deadline = ProcessInfo.processInfo.systemUptime + 180
        repeat {
            if let error = startupError() { throw error }
            if let device = try? runningAVD(named: name),
               let booted = try? DeviceTools.run("adb", ["-s", device.serial, "shell", "getprop", "sys.boot_completed"]),
               String(decoding: booted, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                return device
            }
            Thread.sleep(forTimeInterval: 1)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw DeviceTools.failure(L("\(name) 未在 3 分钟内完成启动。"))
    }

    @discardableResult
    static func bootStockAVD(_ name: String, executable: String = "emulator", options: [String] = [],
                             environment: [String: String] = [:]) throws -> AndroidDevice {
        let task = try DeviceTools.process(executable, ["-avd", name, "-no-window"] + options, environment: environment)
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: log, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: log) }
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = output
        try task.run()
        do {
            return try waitForAVD(named: name) {
                guard !task.isRunning else { return nil }
                let contents = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                let tail = contents.split(whereSeparator: \.isNewline).suffix(12).joined(separator: "\n")
                return DeviceTools.failure(tail.isEmpty ? L("\(name) 启动时退出了。") : tail)
            }
        } catch {
            if !environment.isEmpty && task.isRunning { task.terminate() }
            throw error
        }
    }

    static func connected() throws -> [AndroidDevice] {
        guard (try? DeviceTools.process("adb", [])) != nil else { return [] }
        let data = try DeviceTools.run("adb", ["devices", "-l"])
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[1] == "device" else { return nil }
            let serial = String(fields[0])
            guard serial.utf8.count <= 181, serial.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.:\[\]%-]*$"#,
                options: .regularExpression) != nil else { return nil }
            let model = fields.first { $0.hasPrefix("model:") }.map { $0.dropFirst(6).replacingOccurrences(of: "_", with: " ") }
            if serial.hasPrefix("emulator-") {
                let reply = try? DeviceTools.run("adb", ["-s", serial, "emu", "avd", "name"])
                if let reply, let first = String(decoding: reply, as: UTF8.self).split(whereSeparator: \.isNewline).first,
                   !first.isEmpty, first != "OK", !first.hasPrefix("KO:") {
                    return AndroidDevice(serial: serial, name: String(first))
                }
            }
            return AndroidDevice(serial: serial, name: model ?? serial)
        }
    }

    func capturePNG(displayID: String? = nil) throws -> Data {
        let command = ["-s", serial, "exec-out", "screencap", "-p"]
        var data = try DeviceTools.run("adb", command + (displayID.map { ["-d", $0] } ?? []))
        // On multi-display Android, exec-out can prepend a warning and choose the inactive panel.
        if data.starts(with: "[Warning] Multiple displays".utf8), let active = try viewport()?.displayID {
            data = try DeviceTools.run("adb", command + ["-d", active])
        }
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw DeviceTools.failure(L("无法读取 Android 屏幕。"))
        }
        return data
    }

    func capture(displayID: String? = nil) throws -> CGImage {
        let data = try capturePNG(displayID: displayID)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw DeviceTools.failure(L("无法读取 Android 屏幕。"))
        }
        return image
    }

    func displayCornerFraction(shortSide: CGFloat) throws -> CGFloat {
        guard shortSide > 0 else { return 0 }
        let output = try DeviceTools.run("adb", ["-s", serial, "shell", "dumpsys", "window", "displays"])
        var primaryDisplay = false
        for row in String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = row.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Display: mDisplayId=") {
                primaryDisplay = line.dropFirst("Display: mDisplayId=".count).prefix(while: \.isNumber) == "0"
            }
            guard primaryDisplay, line.contains("mRoundedCorners=RoundedCorners{") else { continue }
            let corners = line.components(separatedBy: "radius=").dropFirst().compactMap { field in
                Int(field.prefix(while: \.isNumber))
            }
            // Keep the glass inside the guest's smallest corner when top and bottom differ.
            if corners.count == 4, let smallest = corners.min() { return min(0.25, CGFloat(smallest) / shortSide) }
        }
        return 0
    }

    struct Viewport: Equatable {
        let size: CGSize
        let rotation: Int?
        let matchesPhysicalDisplay: Bool
        let displayID: String?

        var isCover: Bool {
            min(size.width, size.height) < max(size.width, size.height) * 0.60
        }

        // Android measures rotation from the panel's native orientation, which can be landscape.
        var naturallyLandscape: Bool? {
            guard let rotation else { return nil }
            return (size.width > size.height) != (rotation % 2 != 0)
        }
    }

    func viewport() throws -> Viewport? {
        // This runs periodically for each visible tile. Only bring panel
        // geometry across ADB, not every input channel and event history.
        let output = try DeviceTools.run("adb", ["-s", serial, "shell", "dumpsys input | sed -n '/Viewport INTERNAL/p'"])
        for line in String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline)
            where line.contains("Viewport INTERNAL") && line.contains("displayId=0") && !line.contains("isActive=[0]") {
            func frame(_ name: String) -> [Int] {
                guard let marker = line.range(of: name + "=["),
                      let end = line[marker.upperBound...].firstIndex(of: "]") else { return [] }
                return line[marker.upperBound..<end].split(separator: ",").compactMap {
                    Int($0.trimmingCharacters(in: .whitespaces))
                }
            }
            let coordinates = frame("logicalFrame")
            guard coordinates.count == 4, coordinates[2] > coordinates[0], coordinates[3] > coordinates[1] else { continue }
            let rotation = line.range(of: "orientation=").flatMap { match in
                Int(line[match.upperBound...].prefix(while: \.isNumber))
            }
            let size = CGSize(width: coordinates[2] - coordinates[0], height: coordinates[3] - coordinates[1])
            let displayID = line.range(of: "uniqueId=local:").flatMap { match -> String? in
                let digits = line[match.upperBound...].prefix(while: \.isNumber)
                return digits.isEmpty ? nil : String(digits)
            }
            return Viewport(size: size, rotation: rotation,
                            matchesPhysicalDisplay: coordinates[0] == 0 && coordinates[1] == 0 &&
                                coordinates == frame("physicalFrame"), displayID: displayID)
        }
        return nil
    }

    func gesture(from start: CGPoint, to end: CGPoint, dragged: Bool, duration: Double, pixels: CGSize) throws {
        func point(_ p: CGPoint) -> [String] {
            [String(Int(min(pixels.width - 1, max(0, pixels.width * p.x)))),
             String(Int(min(pixels.height - 1, max(0, pixels.height * p.y))))]
        }
        let args: [String]
        if dragged || duration >= 0.30 {
            args = ["swipe"] + point(start) + point(end) + [String(Int(duration * 1000))]
        } else { args = ["tap"] + point(start) }
        _ = try DeviceTools.run("adb", ["-s", serial, "shell", "input"] + args)
    }

    func keyboard(_ args: [String]) throws {
        let escaped = args.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        _ = try DeviceTools.run("adb", ["-s", serial, "shell", "input"] + escaped)
    }
}
