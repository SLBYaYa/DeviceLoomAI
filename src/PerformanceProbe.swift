import Foundation

// Slower sources run separately from the one-second process sampler.
struct PerformanceProbe {
    var signals: [PerformanceSignal] = []
    var entries: [PerformanceNetwork.Entry] = []
    var storageMiB: Double?
    var batteryC: Double?
    var batteryMW: Double?
    var background: Bool?
    var container: URL?

    static func collect(_ track: PerformanceTrack, since: Date, storage: Bool) -> Self {
        var result = Self()
        guard let app = track.app else { return result }
        let device = track.device
        result.entries = PerformanceNetwork.read(device: device.id, after: track.diagnostics.network.cursor, since: since)
        let now = Date()
        // Short overlap catches records that arrive slightly after their timestamp.
        let eventStart = max(since, track.diagnostics.checkedUntil.addingTimeInterval(-8))
        switch device.kind {
        case .iphone: break
        case .android:
            guard PerformanceSampler.validPackage(app.id) else { return result }
            let script = """
                dumpsys activity activities | grep -m1 -E 'topResumedActivity|mResumedActivity'
                if [ "$(getprop ro.kernel.qemu)" != 1 ] && [ "$(getprop ro.boot.qemu)" != 1 ]; then
                  dumpsys battery | grep -E 'temperature:|voltage:'
                  echo current: $(cat /sys/class/power_supply/battery/current_now 2>/dev/null)
                fi
                echo logs
                logcat -b events -v epoch -d -t 1500 am_anr:I am_crash:I wm_activity_launch_time:I '*:S' 2>/dev/null | grep -F '\(app.id)'
                echo debug
                run-as \(app.id) tail -c 32768 files/DeviceLoomPerf.jsonl 2>/dev/null || true
                """
            if let text = try? PerformanceSampler.shell(device, script) {
                result.parseAndroid(text, app: app.id, since: eventStart, now: Date())
            }
            if storage, let text = try? PerformanceSampler.shell(device, "run-as \(app.id) du -sk . 2>/dev/null") {
                result.storageMiB = storageSize(text)
            }
        case .simulator:
            result.signals = crashReports(app: app, pids: Set(track.samples.map(\.pid)), since: eventStart, now: now)
            result.container = track.diagnostics.container
            if storage || (result.container == nil && track.diagnostics.lastStorageCheck == .distantPast) {
                if let path = try? DeviceTools.run("xcrun", ["simctl", "get_app_container", device.target, app.id, "data"], timeout: 4) {
                    let dir = String(decoding: path, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if dir.hasPrefix("/") && dir.contains("/Containers/Data/Application/") {
                        result.container = URL(fileURLWithPath: dir, isDirectory: true)
                    }
                }
            }
            if let url = result.container {
                let file = url.appendingPathComponent("Documents/DeviceLoomPerf.jsonl")
                if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                   file.resolvingSymlinksInPath().path.hasPrefix(url.resolvingSymlinksInPath().path + "/"),
                   let handle = try? FileHandle(forReadingFrom: file) {
                    defer { try? handle.close() }
                    if let end = try? handle.seekToEnd() {
                        try? handle.seek(toOffset: end > 32768 ? end - 32768 : 0)
                        if let data = try? handle.read(upToCount: 32768) {
                            result.signals += PerformanceSignal.debugLines(String(decoding: data, as: UTF8.self), since: eventStart, now: now)
                        }
                    }
                }
                if storage, let data = try? DeviceTools.run("/usr/bin/du", ["-sk", url.path], timeout: 5) {
                    result.storageMiB = storageSize(String(decoding: data, as: UTF8.self))
                }
            }
        }
        return result
    }

    static func storageSize(_ text: String) -> Double? {
        guard let value = text.split(whereSeparator: \.isWhitespace).first.flatMap({ UInt64($0) }) else { return nil }
        return Double(value) / 1024
    }

    mutating func parseAndroid(_ text: String, app: String, since: Date, now: Date) {
        let parts = text.components(separatedBy: "\ndebug\n")
        let rows = parts[0].split(whereSeparator: \.isNewline)
        var voltage: Double?
        var current: Double?
        for row in rows {
            let words = row.split(whereSeparator: \.isWhitespace)
            if row.contains("ResumedActivity"), let top = words.first(where: { $0.contains("/") }) {
                background = top.prefix { $0 != "/" } != app
            }
            if words.count == 2, let number = Double(words[1]), number.isFinite {
                if words[0] == "temperature:" { batteryC = number / 10 }
                if words[0] == "voltage:" { voltage = number }
                if words[0] == "current:" { current = number }
            }
            guard let stamp = words.first.flatMap({ Double($0) }), stamp >= since.timeIntervalSince1970,
                  stamp <= now.timeIntervalSince1970 + 2, let open = row.firstIndex(of: "[") else { continue }
            let fields = row[open...].dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 3 else { continue }
            let time = Date(timeIntervalSince1970: stamp)
            if fields[2] == app, row.contains("am_crash:") || row.contains("am_anr:") {
                signals.append(.init(time: time, kind: row.contains("am_crash:") ? .crash : .anr, value: 0, source: "Android"))
            } else if row.contains("wm_activity_launch_time:"), fields[2].hasPrefix(app + "/"),
                      fields.count >= 4, let ms = Double(fields[3]), (0...600000).contains(ms) {
                signals.append(.init(time: time, kind: .activity, value: ms, source: "Android"))
            }
        }
        if let voltage, let current, (1...20000).contains(voltage), abs(current) < 50e6 {
            batteryMW = abs(current * voltage) / 1e6
        }
        if parts.count == 2 { signals += PerformanceSignal.debugLines(parts[1], since: since, now: now) }
    }

    static func crashReports(app: PerformanceApp, pids: Set<Int32>, since: Date, now: Date,
                             folder: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")) -> [PerformanceSignal] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return items.compactMap { file in
            guard file.pathExtension == "ips", let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  date >= since, date <= now, let input = try? FileHandle(forReadingFrom: file) else { return nil }
            defer { try? input.close() }
            guard let data = try? input.read(upToCount: 16384), let end = data.firstIndex(of: 10),
                  let header = try? JSONSerialization.jsonObject(with: data.prefix(upTo: end)) as? [String: Any],
                  header["bundleID"] as? String == app.id, header["bug_type"] as? String == "309" else { return nil }
            let body = String(decoding: data[end...], as: UTF8.self)
            guard let match = body.firstMatch(of: #/"pid"\s*:\s*(\d+)/#), let pid = Int32(match.1), pids.contains(pid) else { return nil }
            return PerformanceSignal(time: date, kind: .crash, value: 0, source: "iOS · IPS")
        }
    }

    // Always user initiated. Never terminate an existing process or clear its data.
    static func launch(_ device: PerformanceDevice, app: PerformanceApp) throws -> PerformanceSignal {
        if device.kind == .android, PerformanceSampler.validPackage(app.id) {
            let command = "am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p \(app.id)"
            let data = try DeviceTools.run("adb", ["-s", device.target, "shell", command], timeout: 30)
            if let measurement = launchTime(String(decoding: data, as: UTF8.self)) { return measurement }
        } else if device.kind == .simulator {
            let start = ProcessInfo.processInfo.systemUptime
            _ = try DeviceTools.run("xcrun", ["simctl", "launch", device.target, app.id], timeout: 20)
            return .init(time: Date(), kind: .processLaunch, value: (ProcessInfo.processInfo.systemUptime - start) * 1000, source: "simctl")
        }
        throw DeviceTools.failure(L("未取得启动耗时。请先在设备上退出应用，再重试。"))
    }

    static func launchTime(_ output: String) -> PerformanceSignal? {
        func field(_ name: String) -> String? {
            output.split(whereSeparator: \.isNewline).first { $0.hasPrefix(name + ":") }
                .map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
        }
        guard field("Status") == "ok", let ms = Double(field("TotalTime") ?? ""), (1...600000).contains(ms) else { return nil }
        let kind: PerformanceSignal.Kind
        switch field("LaunchState") {
        case "COLD": kind = .cold
        case "WARM": kind = .warm
        case "HOT": kind = .hot
        default: kind = .activity
        }
        return .init(time: Date(), kind: kind, value: ms, source: "am start -W")
    }
}
