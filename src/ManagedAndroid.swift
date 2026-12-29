import CryptoKit
import Foundation

enum ManagedAndroid {
    enum LaunchMode: String, CaseIterable {
        case lowMemory = "low-memory", balanced, performance, minimal

        var title: String {
            switch self {
            case .lowMemory: return L("低内存 · 1.5 GB")
            case .minimal: return L("极省内存 · 1.25 GB（实验）")
            case .balanced: return L("均衡 · 2 GB")
            case .performance: return L("完整性能 · 4 GB")
            }
        }

        var detail: String {
            switch self {
            case .lowMemory: return L("降低渲染分辨率并等比调整屏幕密度。关闭音频、相机和开机动画。原分辨率测试请选择均衡或完整性能。")
            case .minimal: return L("仅用于轻量界面测试。降低分辨率，关闭音频和相机。大型应用可能启动缓慢或被回收。")
            case .balanced: return L("适合日常开发。保留音频和模拟摄像头。")
            case .performance: return L("适合视频和多任务测试。保留音频和模拟摄像头。")
            }
        }

        var compact: Bool { self == .lowMemory || self == .minimal }

        // High-resolution API 36 devices otherwise raise even an explicit 2048 MB to 4096 MB.
        var options: [String] {
            switch self {
            case .lowMemory, .minimal:
                return ["-memory", self == .minimal ? "1280" : "1536", "-lowram", "-no-audio",
                        "-camera-back", "none", "-camera-front", "none", "-no-boot-anim"]
            case .balanced:
                return ["-memory", "2048", "-lowram", "-camera-back", "emulated", "-camera-front", "emulated"]
            case .performance:
                return ["-memory", "4096", "-camera-back", "emulated", "-camera-front", "emulated"]
            }
        }
    }

    enum Profile: String, CaseIterable {
        case phone, tablet, fold

        var title: String {
            switch self {
            case .phone: return L("内置 Android 16")
            case .tablet: return L("内置 Pixel Tablet")
            case .fold: return L("内置 Pixel 9 Pro Fold")
            }
        }

        var icon: String {
            switch self {
            case .phone: return "iphone"
            case .tablet: return "ipad.landscape"
            case .fold: return "rectangle.split.2x1"
            }
        }

        // Keep the original phone ID so upgrades reuse its existing data partition.
        var avdName: String {
            let variant = self == .phone ? "" : rawValue + "_"
            return "DeviceLoomAI_Android_16_" + variant + ManagedAndroid.rootID
        }

        // The emulator writes one argument per line. Only label launches we recognize,
        // including when the workbench reconnects to an already running device.
        private var launchArguments: [String] {
            let file = ManagedAndroid.avds.appendingPathComponent("\(avdName).avd/emu-launch-params.txt")
            guard let params = try? String(contentsOf: file, encoding: .utf8) else { return [] }
            return params.split(whereSeparator: \.isNewline).map(String.init)
        }

        var lastLaunchMode: LaunchMode? {
            let args = launchArguments
            return LaunchMode.allCases.first { args.suffix($0.options.count).elementsEqual($0.options) }
        }

        var lastLaunchMemoryMB: Int? {
            // Some emulator builds silently raise a small RAM request.
            let file = ManagedAndroid.avds.appendingPathComponent("\(avdName).avd/hardware-qemu.ini")
            if let ini = try? String(contentsOf: file, encoding: .utf8) {
                for line in ini.split(whereSeparator: \.isNewline) where line.hasPrefix("hw.ramSize") {
                    let parts = line.split(separator: "=", maxSplits: 1)
                    if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "hw.ramSize" {
                        return Int(parts[1].trimmingCharacters(in: .whitespaces))
                    }
                }
            }
            let args = launchArguments
            guard let i = args.lastIndex(of: "-memory"), i + 1 < args.count else { return nil }
            return Int(args[i + 1])
        }

        static func matching(_ name: String) -> Self? {
            // Recognize devices launched from another workspace, but only reuse an exact AVD name.
            let prefix = "DeviceLoomAI_Android_16_"
            guard name.hasPrefix(prefix) else { return nil }
            let suffix = name.dropFirst(prefix.count)
            guard suffix.count >= 8, suffix.suffix(8).allSatisfy({ $0.isHexDigit }) else { return nil }
            switch suffix.dropLast(8) {
            case "": return .phone
            case "tablet_": return .tablet
            case "fold_": return .fold
            default: return nil
            }
        }

        // Hardware properties from the SDK's Pixel Tablet and Pixel 9 Pro Fold profiles.
        // Scale both physical pixels and density to preserve the app's layout in dp.
        // Keep the Fold's cover display and hinge in the same pixel coordinate space.
        func hardware(compact: Bool) -> String {
            switch self {
            case .phone:
                return """
                hw.lcd.width=\(compact ? 720 : 1080)
                hw.lcd.height=\(compact ? 1600 : 2400)
                hw.lcd.density=\(compact ? 280 : 420)
                """
            case .tablet:
                return """
                hw.device.name=pixel_tablet
                hw.device.manufacturer=Google
                hw.lcd.width=\(compact ? 1920 : 2560)
                hw.lcd.height=\(compact ? 1200 : 1600)
                hw.lcd.density=\(compact ? 240 : 320)
                hw.sensor.hinge=no
                hw.sensors.orientation=yes
                vm.heapSize=192M
                """
            case .fold:
                return """
                hw.device.name=pixel_9_pro_fold
                hw.device.manufacturer=Google
                hw.lcd.width=\(compact ? 1384 : 2076)
                hw.lcd.height=\(compact ? 1434 : 2152)
                hw.lcd.density=\(compact ? 260 : 390)
                hw.displayRegion.0.1.width=\(compact ? 720 : 1080)
                hw.displayRegion.0.1.height=\(compact ? 1616 : 2424)
                hw.displayRegion.0.1.xOffset=0
                hw.displayRegion.0.1.yOffset=0
                hw.sensors.orientation=yes
                hw.sensor.hinge=yes
                hw.sensor.hinge.count=1
                hw.sensor.hinge.type=1
                hw.sensor.hinge.sub_type=1
                hw.sensor.hinge.areas=\(compact ? 692 : 1038)-0-0-\(compact ? 1434 : 2152)
                hw.sensor.hinge.defaults=180
                hw.sensor.hinge.ranges=0-180
                hw.sensor.hinge.resizable.config=1
                hw.sensor.hinge.fold_to_displayRegion.0.1_at_posture=1
                hw.sensor.hinge_angles_posture_definitions=0-30, 30-150, 150-180
                hw.sensor.posture_list=1, 2, 3
                vm.heapSize=288M
                """
            }
        }
    }

    struct Request {
        let profile: Profile
        let mode: LaunchMode
        let setup: Bool

        init?(url: URL) {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme == "deviceloomai", parts.host == "android",
                  parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
                  ["/setup", "/show"].contains(parts.path) else { return nil }
            setup = parts.path == "/setup"
            var fields: [String: String] = [:]
            for item in parts.queryItems ?? [] {
                guard item.name == "profile" || (setup && item.name == "mode"),
                      let value = item.value, fields[item.name] == nil else { return nil }
                fields[item.name] = value
            }
            guard let profile = Profile(rawValue: fields["profile"] ?? Profile.phone.rawValue),
                  let mode = LaunchMode(rawValue: fields["mode"] ?? LaunchMode.lowMemory.rawValue) else { return nil }
            self.profile = profile
            self.mode = mode
        }
    }

    static let terms = URL(string: "https://developer.android.com/studio/terms")!
    private static let files = FileManager.default
    private static var root: URL { DeviceTools.managedAndroidRoot }
    private static var sdk: URL { root.appendingPathComponent("sdk", isDirectory: true) }
    private static var avds: URL { root.appendingPathComponent("avd", isDirectory: true) }
    private static var approval: URL { root.appendingPathComponent("android-sdk-terms-approved") }

    // Use the host CPU even if an Intel build of DeviceLoomAI is running under Rosetta.
    private static let appleSilicon: Bool = {
        var supported: Int32 = 0
        var size = MemoryLayout.size(ofValue: supported)
        return sysctlbyname("hw.optional.arm64", &supported, &size, nil, 0) == 0 && supported == 1
    }()

    private static var abi: String { appleSilicon ? "arm64-v8a" : "x86_64" }
    private static var imagePath: String { "system-images/android-36/google_apis/\(abi)" }

    private struct Archive {
        let archive: String
        let directory: String
        let destination: String
        let marker: String
        let bytes: Int64
        let checksum: String
        let status: String

        var url: String { "https://dl.google.com/android/repository/" + archive }
        var name: String { URL(fileURLWithPath: archive).lastPathComponent }
    }

    // Pinned to the stable Google SDK repository and Google APIs system-image manifests.
    private static let archives: [Archive] = {
        [Archive(archive: "platform-tools_r37.0.3-darwin.zip", directory: "platform-tools", destination: "platform-tools",
                 marker: "adb", bytes: 16_597_626, checksum: "d48920e2650321710b4d15d3acd9e277d59cd55b", status: L("正在下载 Android 调试工具…")),
         Archive(archive: appleSilicon ? "emulator-darwin_aarch64-16970787.zip" : "emulator-darwin_x64-16970787.zip",
                 directory: "emulator", destination: "emulator", marker: "emulator",
                 bytes: appleSilicon ? 420_629_851 : 487_638_528,
                 checksum: appleSilicon ? "3ec739595d44092e835f006d806dd380bc8d6dd7" : "8845fc2dd60325425e3013dd0ed2c50e0beb68c0",
                 status: L("正在下载 Android 模拟器…")),
         Archive(archive: "sys-img/google_apis/\(abi)-36_r07.zip", directory: abi, destination: imagePath, marker: "system.img",
                 bytes: appleSilicon ? 1_872_691_175 : 1_895_447_397,
                 checksum: appleSilicon ? "5a99183b6d924da606260e45fd41a3eb8eca6eb7" : "c6bf44bdcd885bb902b4ba752d111a073ad7a817",
                 status: L("正在下载 Android 16 系统镜像（约 1.9 GB）…"))]
    }()

    private static var rootID: String {
        let digest = SHA256.hash(data: Data(root.standardizedFileURL.path.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private static var installedSDK: URL? {
        DeviceTools.androidSDKRoots.first { candidate in
            archives.allSatisfy { isInstalled($0, in: candidate) }
        }
    }

    static var needsDownload: Bool { installedSDK == nil }
    static var needsApproval: Bool { needsDownload && !files.fileExists(atPath: approval.path) }

    static func approveDownload() throws {
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: approval, options: .atomic)
    }

    static func start(_ profile: Profile = .phone, mode: LaunchMode = .lowMemory,
                      report: @escaping (String) -> Void = { _ in }) throws -> AndroidDevice {
        let avdName = profile.avdName
        let lease = try DeviceTools.Lease("start", directory: root, wait: true)
        return try withExtendedLifetime(lease) {
            if try AndroidDevice.connected().contains(where: { $0.name == avdName }) {
                return try AndroidDevice.waitForAVD(named: avdName)
            }
            let engine = try installedSDK ?? downloadSDK(report: report)
            let config = try prepareAVD(profile)
            let executable = engine.appendingPathComponent("emulator/emulator").path
            let environment = ["ANDROID_HOME": engine.path, "ANDROID_SDK_ROOT": engine.path, "ANDROID_AVD_HOME": avds.path]
            report(L("正在启动 \(profile.title)…") + " · " + mode.title)
            // Apply the budget only to this cold boot. Keep the data partition and
            // leave persistent guest service changes to the explicit avdslim action.
            func boot(_ options: [String]) throws -> AndroidDevice {
                try AndroidDevice.bootStockAVD(avdName, executable: executable,
                    options: ["-accel", "on", "-gpu", "host", "-no-snapshot"] + options,
                    environment: environment)
            }
            guard mode.compact else { return try boot(mode.options) }

            // The emulator reads display geometry at startup. Use the same disk and
            // AVD identity, and leave custom profiles and unrelated settings alone.
            let native = try String(contentsOf: config, encoding: .utf8)
            let compact = native.replacingOccurrences(of: profile.hardware(compact: false),
                                                      with: profile.hardware(compact: true))
            if compact != native { try compact.write(to: config, atomically: true, encoding: .utf8) }
            defer {
                if compact != native, (try? String(contentsOf: config, encoding: .utf8)) == compact {
                    try? native.write(to: config, atomically: true, encoding: .utf8)
                }
            }
            do {
                return try boot(mode.options)
            } catch where mode == .minimal {
                // Only retry a rejected RAM budget. A locked AVD or another
                // startup failure must not trigger a second emulator process.
                let rejection = #"(?i)(invalid|minimum|unsupported|out of range)[^\n]*(\bram\b|memory size|-memory)|(?:ram size|memory size|-memory)[^\n]*(minimum|too (?:low|small)|at least|out of range|must be|between)"#
                guard error.localizedDescription.range(of: rejection, options: .regularExpression) != nil else { throw error }
                report(L("当前模拟器需要更大内存，正在使用 1.5 GB 重试…"))
                return try boot(LaunchMode.lowMemory.options)
            }
        }
    }

    private static func downloadSDK(report: @escaping (String) -> Void) throws -> URL {
        guard !needsApproval else { throw DeviceTools.failure(L("请在 DeviceLoomAI 中确认 Android SDK 许可后下载。")) }
        try files.createDirectory(at: sdk, withIntermediateDirectories: true)
        for archive in archives where !isInstalled(archive, in: sdk) {
            try install(archive, report: report)
        }
        return sdk
    }

    private static func isInstalled(_ archive: Archive, in sdk: URL) -> Bool {
        let file = sdk.appendingPathComponent(archive.destination).appendingPathComponent(archive.marker)
        return archive.marker == "system.img" ? files.fileExists(atPath: file.path) : files.isExecutableFile(atPath: file.path)
    }

    private static func install(_ archive: Archive, report: @escaping (String) -> Void) throws {
        let zip = root.appendingPathComponent(archive.name + ".download")
        let cachedSize = (try? zip.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        if cachedSize > archive.bytes { try files.removeItem(at: zip) }
        if cachedSize != archive.bytes {
            try download(archive, to: zip, report: report)
        }
        report(L("正在校验并安装 Android 组件…"))
        let checksum = String(decoding: try DeviceTools.run("/usr/bin/shasum", ["-a", "1", zip.path]), as: UTF8.self)
        guard checksum.split(whereSeparator: \.isWhitespace).first == Substring(archive.checksum) else {
            try files.removeItem(at: zip)
            throw DeviceTools.failure(L("Android 下载文件与 Google 发布的校验值不符，请重试。"))
        }
        let staging = root.appendingPathComponent("unpack-" + UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: staging) }
        _ = try DeviceTools.run("/usr/bin/ditto", ["-x", "-k", zip.path, staging.path])
        let payload = staging.appendingPathComponent(archive.directory, isDirectory: true)
        let destination = sdk.appendingPathComponent(archive.destination, isDirectory: true)
        let marker = payload.appendingPathComponent(archive.marker).path
        let appearsComplete = archive.marker == "system.img" ? files.fileExists(atPath: marker) : files.isExecutableFile(atPath: marker)
        guard appearsComplete else {
            throw DeviceTools.failure(L("Android 下载包中缺少 \(archive.marker)。"))
        }
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: destination.path) { _ = try files.replaceItemAt(destination, withItemAt: payload) }
        else { try files.moveItem(at: payload, to: destination) }
        try? files.removeItem(at: zip)
    }

    private static func download(_ archive: Archive, to zip: URL, report: @escaping (String) -> Void) throws {
        report(archive.status)
        let progress = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        progress.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        progress.setEventHandler {
            guard let size = (try? files.attributesOfItem(atPath: zip.path)[.size]) as? NSNumber else { return }
            let percent = min(100, size.int64Value * 100 / archive.bytes)
            report("\(archive.status) \(percent)%")
        }
        progress.resume()
        defer { progress.cancel() }
        _ = try DeviceTools.run("/usr/bin/curl", ["--fail", "--silent", "--show-error", "--location", "--proto", "=https",
                                                "--proto-redir", "=https", "--retry", "2", "--connect-timeout", "15",
                                                "--speed-limit", "1024", "--speed-time", "60", "--continue-at", "-",
                                                "--output", zip.path, archive.url])
    }

    private static func prepareAVD(_ profile: Profile) throws -> URL {
        let avdName = profile.avdName
        let deviceFolder = avds.appendingPathComponent(avdName + ".avd", isDirectory: true)
        try files.createDirectory(at: deviceFolder, withIntermediateDirectories: true)
        let config = deviceFolder.appendingPathComponent("config.ini")
        if !files.fileExists(atPath: config.path) {
            let values = """
            avd.ini.encoding=UTF-8
            AvdId=\(avdName)
            avd.ini.displayname=DeviceLoomAI Android 16 \(profile.rawValue)
            abi.type=\(abi)
            hw.cpu.arch=\(appleSilicon ? "arm64" : "x86_64")
            hw.cpu.ncore=4
            hw.ramSize=2048
            hw.gpu.enabled=yes
            hw.gpu.mode=host
            hw.keyboard=yes
            hw.mainKeys=no
            \(profile.hardware(compact: false))
            hw.initialOrientation=Portrait
            disk.dataPartition.size=6G
            fastboot.forceFastBoot=yes
            fastboot.forceColdBoot=no
            PlayStore.enabled=no
            image.sysdir.1=\(imagePath)/
            tag.id=google_apis
            tag.display=Google APIs
            target=android-36

            """
            try Data(values.utf8).write(to: config, options: .atomic)
        } else {
            // Repair an interrupted launch before switching back to native pixels.
            let previous = try String(contentsOf: config, encoding: .utf8)
            let native = previous.replacingOccurrences(of: profile.hardware(compact: true),
                                                       with: profile.hardware(compact: false))
            if previous != native { try native.write(to: config, atomically: true, encoding: .utf8) }
        }
        let registration = "avd.ini.encoding=UTF-8\npath=\(deviceFolder.path)\ntarget=android-36\n"
        try Data(registration.utf8).write(to: avds.appendingPathComponent(avdName + ".ini"), options: .atomic)
        return config
    }
}
