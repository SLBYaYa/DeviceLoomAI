import CryptoKit
import Foundation

enum ManagedAndroid {
    static let title = L("内置 Android 16")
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

    static var avdName: String {
        let digest = SHA256.hash(data: Data(root.standardizedFileURL.path.utf8))
        return "DeviceLoomAI_Android_16_" + digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private static var deviceFolder: URL { avds.appendingPathComponent(avdName + ".avd", isDirectory: true) }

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

    static func start(report: @escaping (String) -> Void = { _ in }) throws -> AndroidDevice {
        let lease = try DeviceTools.Lease("start", directory: root, wait: true)
        return try withExtendedLifetime(lease) {
            if try AndroidDevice.connected().contains(where: { $0.name == avdName }) {
                return try AndroidDevice.waitForAVD(named: avdName)
            }
            let engine = try installedSDK ?? downloadSDK(report: report)
            try prepareAVD()
            let executable = engine.appendingPathComponent("emulator/emulator").path
            let environment = ["ANDROID_HOME": engine.path, "ANDROID_SDK_ROOT": engine.path, "ANDROID_AVD_HOME": avds.path]
            report(L("正在启动 Android 16…"))
            // Start from the persistent disks so an incompatible Quick Boot snapshot cannot crash the emulator.
            return try AndroidDevice.bootStockAVD(avdName, executable: executable,
                                                  options: ["-accel", "on", "-gpu", "host", "-no-snapshot"],
                                                  environment: environment)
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

    private static func prepareAVD() throws {
        try files.createDirectory(at: deviceFolder, withIntermediateDirectories: true)
        let config = deviceFolder.appendingPathComponent("config.ini")
        if !files.fileExists(atPath: config.path) {
            let values = """
            avd.ini.encoding=UTF-8
            AvdId=\(avdName)
            avd.ini.displayname=DeviceLoomAI Android 16
            abi.type=\(abi)
            hw.cpu.arch=\(appleSilicon ? "arm64" : "x86_64")
            hw.cpu.ncore=4
            hw.ramSize=2048
            hw.gpu.enabled=yes
            hw.gpu.mode=host
            hw.keyboard=yes
            hw.mainKeys=no
            hw.lcd.width=1080
            hw.lcd.height=2400
            hw.lcd.density=420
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
        }
        let registration = "avd.ini.encoding=UTF-8\npath=\(deviceFolder.path)\ntarget=android-36\n"
        try Data(registration.utf8).write(to: avds.appendingPathComponent(avdName + ".ini"), options: .atomic)
    }
}
