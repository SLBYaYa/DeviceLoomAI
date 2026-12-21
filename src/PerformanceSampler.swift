import Foundation
import Darwin

struct PerformanceDevice: Identifiable, Equatable {
    enum Kind: String { case simulator, android, iphone }
    let id: String
    let name: String
    let kind: Kind
    let target: String
}

struct PerformanceApp: Identifiable, Equatable {
    let id: String
    let pid: Int32
    let name: String
    var system = false

    var title: String { name == id ? id : "\(name) · \(id)" }
}

// CPU is a delta of cumulative process time. One fully occupied core is 100% on both platforms.
struct PerformanceReading {
    let pid: Int32
    let birth: UInt64
    let systemSeconds: Double
    let cpuSeconds: Double
    let rssMiB: Double
    let threads: Int?
    var readBytes: UInt64?
    var writtenBytes: UInt64?
    var frames: [Int64: Frame] = [:]

    struct Frame {
        let ms: Double
        let late: Bool?
        var gpuTailMS: Double?
    }
}

struct PerformanceSample: Encodable {
    let time: Date
    let pid: Int32
    let cpuPercent: Double?
    let rssMiB: Double
    let threads: Int?
    var hwuiFPS: Double?
    var p95FrameMS: Double?
    var missedDeadlines: Int?
    var frameCount: Int?
    var longestFrameMS: Double?
    var gpuTailP95MS: Double?
    var readKiBPerSec: Double?
    var writeKiBPerSec: Double?

    init(_ reading: PerformanceReading, previous: PerformanceReading?, time: Date) {
        self.time = time
        pid = reading.pid
        rssMiB = reading.rssMiB
        threads = reading.threads
        guard let previous, previous.pid == pid, previous.birth == reading.birth,
              reading.systemSeconds > previous.systemSeconds,
              reading.cpuSeconds >= previous.cpuSeconds else {
            cpuPercent = nil
            return
        }
        let seconds = reading.systemSeconds - previous.systemSeconds
        guard seconds < 2.5 else {
            cpuPercent = nil
            return
        }
        cpuPercent = (reading.cpuSeconds - previous.cpuSeconds) / seconds * 100
        func rate(_ before: UInt64?, _ after: UInt64?) -> Double? {
            guard let before, let after, after >= before else { return nil }
            return Double(after - before) / 1024 / seconds
        }
        readKiBPerSec = rate(previous.readBytes, reading.readBytes)
        writeKiBPerSec = rate(previous.writtenBytes, reading.writtenBytes)
        let frames = reading.frames.compactMap { stamp, frame in
            Double(stamp) >= previous.systemSeconds * 1e9 && previous.frames[stamp] == nil ? frame : nil
        }
        guard !frames.isEmpty else { return }
        frameCount = frames.count
        hwuiFPS = Double(frames.count) / seconds
        p95FrameMS = frames.map(\.ms).sorted()[Int(ceil(Double(frames.count) * 0.95)) - 1]
        longestFrameMS = frames.map(\.ms).max()
        let tails = frames.compactMap(\.gpuTailMS).sorted()
        if !tails.isEmpty { gpuTailP95MS = tails[Int(ceil(Double(tails.count) * 0.95)) - 1] }
        let deadlines = frames.compactMap(\.late)
        if !deadlines.isEmpty { missedDeadlines = deadlines.filter { $0 }.count }
    }
}

enum PerformanceSampler {
    static func applications(_ device: PerformanceDevice) throws -> [PerformanceApp] {
        switch device.kind {
        case .iphone: return []
        case .simulator:
            let rows = try DeviceTools.run("xcrun", ["simctl", "spawn", device.target, "launchctl", "list"], timeout: 5)
            let names = (try? DeviceTools.simulatorApps(device.target, timeout: 5)) ?? [:]
            return simulatorApps(String(decoding: rows, as: UTF8.self), names)
        case .android:
            let script = """
                dumpsys activity activities | grep -E 'topResumedActivity|mResumedActivity'
                pm list packages
                pm list packages -s | sed 's/^package:/system:/'
                ps -A -o PID,NAME
                """
            return androidApps(try shell(device, script))
        }
    }

    static func simulatorApps(_ text: String, _ names: [String: [String: Any]]) -> [PerformanceApp] {
        var apps: [String: PerformanceApp] = [:]
        for row in text.split(whereSeparator: \.isNewline) {
            let parts = row.split(whereSeparator: \.isWhitespace)
            guard parts.count == 3, let pid = Int32(parts[0]), pid > 0 else { continue }
            let id: String
            if parts[2].hasPrefix("UIKitApplication:") {
                id = String(parts[2].dropFirst("UIKitApplication:".count).prefix { $0 != "[" })
            } else if parts[2] == "com.apple.SpringBoard" { id = "com.apple.springboard" }
            else { continue }
            let details = names[id]
            let name = (details?["CFBundleDisplayName"] ?? details?["CFBundleName"]) as? String ?? id
            apps[id] = PerformanceApp(id: id, pid: pid, name: name, system: id.hasPrefix("com.apple."))
        }
        return apps.values.sorted {
            if $0.system != $1.system { return !$0.system }
            return $0.pid > $1.pid
        }
    }

    static func validPackage(_ id: String) -> Bool {
        id.range(of: #"\A[A-Za-z][A-Za-z0-9_.]*\z"#, options: .regularExpression) != nil
    }

    static func androidApps(_ text: String) -> [PerformanceApp] {
        var front: String?
        var packages = Set<String>()
        var system = Set<String>()
        var apps: [String: PerformanceApp] = [:]
        for row in text.split(whereSeparator: \.isNewline) {
            if row.hasPrefix("system:") {
                system.insert(String(row.dropFirst(7)))
                continue
            }
            if row.hasPrefix("package:") {
                packages.insert(String(row.dropFirst(8)))
                continue
            }
            let parts = row.split(whereSeparator: \.isWhitespace)
            if front == nil, row.contains("ResumedActivity"), let activity = parts.first(where: { $0.contains("/") }) {
                front = String(activity.prefix { $0 != "/" })
            }
            guard parts.count == 2, let pid = Int32(parts[0]), pid > 0 else { continue }
            let id = String(parts[1])
            guard (packages.contains(id) || id == front), validPackage(id) else { continue }
            apps[id] = PerformanceApp(id: id, pid: pid, name: id, system: system.contains(id) && id != front)
        }
        return apps.values.sorted {
            if ($0.id == front) != ($1.id == front) { return $0.id == front }
            return $0.id < $1.id
        }
    }

    static func shell(_ device: PerformanceDevice, _ script: String) throws -> String {
        let output = try DeviceTools.run("adb", ["-s", device.target, "shell", script], timeout: 5)
        return String(decoding: output, as: UTF8.self)
    }

    private static let tickSeconds: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom) / 1e9
    }()

    static func read(_ device: PerformanceDevice, _ app: PerformanceApp) throws -> PerformanceReading? {
        switch device.kind {
        case .iphone: return nil
        case .simulator:
            var usage = rusage_info_v2()
            let status = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(app.pid, RUSAGE_INFO_V2, $0)
                }
            }
            guard status == 0 else { return nil }
            var task = proc_taskinfo()
            let size = Int32(MemoryLayout.size(ofValue: task))
            let count = proc_pidinfo(app.pid, PROC_PIDTASKINFO, 0, &task, size)
            return PerformanceReading(pid: app.pid, birth: usage.ri_proc_start_abstime,
                systemSeconds: ProcessInfo.processInfo.systemUptime,
                cpuSeconds: Double(usage.ri_user_time + usage.ri_system_time) * tickSeconds,
                rssMiB: Double(usage.ri_resident_size) / 1048576,
                threads: count == size ? Int(task.pti_threadnum) : nil,
                readBytes: usage.ri_diskio_bytesread, writtenBytes: usage.ri_diskio_byteswritten)
        case .android:
            guard validPackage(app.id) else { throw DeviceTools.failure(L("无效的应用标识")) }
            // Use a single read-only ADB round trip, including on devices with 16 KiB pages.
            let script = """
                pid=$(pidof -s \(app.id)) || exit 0
                getconf CLK_TCK
                getconf PAGESIZE
                cat /proc/uptime
                cat /proc/$pid/stat || exit 1
                cat /proc/$pid/io 2>/dev/null || run-as \(app.id) cat /proc/$pid/io 2>/dev/null || true
                dumpsys gfxinfo \(app.id) framestats || true
                """
            let text = try shell(device, script)
            if text.isEmpty { return nil }
            guard let reading = androidReading(text) else { throw DeviceTools.failure(L("无法读取应用性能数据")) }
            return reading
        }
    }

    static func androidReading(_ text: String) -> PerformanceReading? {
        let rows = text.split(whereSeparator: \.isNewline)
        guard rows.count >= 4, let hz = Double(rows[0]), (1...100000).contains(hz),
              let page = Double(rows[1]), (1024...65536).contains(page),
              let up = rows[2].split(separator: " ").first, let uptime = Double(up), uptime.isFinite,
              let pidText = rows[3].split(separator: " ").first, let pid = Int32(pidText), pid > 0,
              let end = rows[3].lastIndex(of: ")") else { return nil }
        // Fields following the parenthesized command name start at Linux stat field 3.
        let stat = rows[3][end...].dropFirst().split(separator: " ")
        guard stat.count >= 22, let user = UInt64(stat[11]), let system = UInt64(stat[12]),
              let birth = UInt64(stat[19]), let pages = UInt64(stat[21]) else { return nil }
        var reading = PerformanceReading(pid: pid, birth: birth, systemSeconds: uptime,
            cpuSeconds: (Double(user) + Double(system)) / hz, rssMiB: Double(pages) * page / 1048576,
            threads: Int(stat[17]))
        var columns: [Substring: Int] = [:]
        for row in rows.dropFirst(4) {
            if row.hasPrefix("read_bytes:") { reading.readBytes = row.split(separator: " ").last.flatMap { UInt64($0) } }
            if row.hasPrefix("write_bytes:") { reading.writtenBytes = row.split(separator: " ").last.flatMap { UInt64($0) } }
            if row.hasPrefix("Flags,") {
                columns = Dictionary(row.split(separator: ",", omittingEmptySubsequences: false).enumerated().map {
                    ($0.element, $0.offset)
                }, uniquingKeysWith: { first, _ in first })
                continue
            }
            guard row.hasPrefix("0,"), !columns.isEmpty else { continue }
            let values = row.split(separator: ",", omittingEmptySubsequences: false)
            func value(_ name: Substring) -> Int64? {
                guard let index = columns[name], index < values.count else { return nil }
                return Int64(values[index])
            }
            guard let start = value("IntendedVsync"), let finish = value("FrameCompleted"),
                  start > 0, finish >= start, Double(finish) <= (uptime + 1) * 1e9 else { continue }
            let deadline = value("FrameDeadline").flatMap { $0 > start && $0 < Int64.max ? $0 : nil }
            // A dialog and its parent may render on the same vsync. Count that refresh only once.
            let ms = Double(finish - start) / 1e6
            if let existing = reading.frames[start], existing.ms >= ms { continue }
            var tail: Double?
            if let swap = value("SwapBuffers"), let gpu = value("GpuCompleted"),
               swap >= start, gpu >= swap, gpu <= finish { tail = Double(gpu - swap) / 1e6 }
            reading.frames[start] = .init(ms: ms, late: deadline.map { finish > $0 }, gpuTailMS: tail)
        }
        return reading
    }
}
