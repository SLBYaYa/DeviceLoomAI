import Foundation

struct PerformanceFinding: Identifiable, Encodable {
    let code: String
    let time: Date
    let title: String
    let evidence: String
    let suggestion: String
    var id: String { code }
}

struct PerformanceSignal: Identifiable, Encodable {
    enum Kind: String, Codable {
        case crash, anr, hang, cold, warm, hot, activity, processLaunch, firstScreen, interactive
        case videoFirstFrame, stall, cacheHit, cacheMiss, preloadKiB, abandonedKiB, releaseDelay
        case imagePixels, oversizedThumbnail, pageExit, requestAfterExit, frame, background, foreground
    }
    let time: Date
    let kind: Kind
    let value: Double
    let source: String
    var sequence: UInt64?
    var id: String { "\(source)-\(kind.rawValue)-\(time.timeIntervalSince1970)-\(value)-\(sequence ?? 0)" }

    var label: String {
        switch kind {
        case .crash: return L("进程崩溃")
        case .anr: return "ANR"
        case .hang: return L("主线程停顿")
        case .cold: return L("冷启动")
        case .warm: return L("温启动")
        case .hot: return L("热启动")
        case .activity: return L("Activity 首帧")
        case .processLaunch: return L("启动命令耗时")
        case .firstScreen: return L("首屏可见")
        case .interactive: return L("可交互")
        case .videoFirstFrame: return L("视频首帧")
        case .stall: return L("播放卡顿")
        case .cacheHit: return L("命中缓存")
        case .cacheMiss: return L("未命中缓存")
        case .preloadKiB: return L("预加载")
        case .abandonedKiB: return L("放弃下载")
        case .releaseDelay: return L("播放器释放")
        case .imagePixels: return L("解码像素")
        case .oversizedThumbnail: return L("缩略图像素倍数")
        case .pageExit: return L("退出页面")
        case .requestAfterExit: return L("离页后仍在请求")
        case .frame: return L("应用帧间隔")
        case .background: return L("进入后台")
        case .foreground: return L("返回前台")
        }
    }

    var formatted: String {
        switch kind {
        case .preloadKiB, .abandonedKiB: return String(format: "%.1f KiB", value)
        case .imagePixels: return String(format: "%.2f MP", value / 1e6)
        case .oversizedThumbnail: return String(format: "%.1f×", value)
        case .cacheHit, .cacheMiss, .crash, .anr, .pageExit, .background, .foreground: return ""
        default: return String(format: "%.1f ms", value)
        }
    }

    // The optional Debug stream is an allow list. Never retain arbitrary app strings or URLs.
    static func debugLines(_ text: String, since: Date, now: Date) -> [Self] {
        text.split(whereSeparator: \.isNewline).suffix(256).compactMap { line in
            guard line.utf8.count <= 512, let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let name = row["event"] as? String, let kind = Kind(rawValue: name),
                  let ts = row["time"] as? Double, ts.isFinite, ts >= since.timeIntervalSince1970,
                  ts <= now.timeIntervalSince1970 + 2, let value = row["value"] as? Double,
                  (0...1e10).contains(value), ![.crash, .anr, .processLaunch, .activity].contains(kind) else { return nil }
            return Self(time: Date(timeIntervalSince1970: ts), kind: kind, value: value, source: "Debug", sequence: row["seq"] as? UInt64)
        }
    }
}

struct PerformanceDiagnostics {
    var since = Date()
    var lastInput = Date.distantPast
    var findings: [PerformanceFinding] = []
    var signals: [PerformanceSignal] = []
    var network = PerformanceNetwork()
    var container: URL?
    var storageMiB: Double?
    var batteryC: Double?
    var batteryMW: Double?
    var backgroundSince: Date?
    var lastStorageCheck = Date.distantPast
    var nextCheck = Date.distantPast
    var checkedUntil = Date.distantPast
    var markerFloors: [(time: Date, rss: Double)] = []
    var assessment: String?
    var assessedAt: Date?
    var analyzing = false
    var launching = false
    var launchError: String?

    mutating func note(_ code: String, _ time: Date, _ title: String, _ evidence: String, _ suggestion: String) {
        if let i = findings.firstIndex(where: { $0.code == code }) {
            if findings[i].time >= time { return }
            findings.remove(at: i)
        }
        findings.append(.init(code: code, time: time, title: title, evidence: evidence, suggestion: suggestion))
    }

    mutating func compareMarker(_ samples: [PerformanceSample], now: Date) {
        guard samples.count >= 5, let first = samples.suffix(5).first, now.timeIntervalSince(first.time) < 7,
              samples.suffix(5).allSatisfy({ $0.cpuPercent != nil }),
              now.timeIntervalSince(markerFloors.last?.time ?? .distantPast) >= 5 else { return }
        let median = samples.suffix(5).map(\.rssMiB).sorted()[2]
        markerFloors = Array((markerFloors + [(now, median)]).suffix(3))
        let rss = markerFloors.map(\.rss)
        if rss.count == 3, rss[1] > rss[0], rss[2] > rss[1], rss[2] - rss[0] >= 32 {
            note("markers", now, L("连续标记时内存增长"), "\(Int(rss[0])) → \(Int(rss[1])) → \(Int(rss[2])) MiB",
                 L("重复进出同一页面，检查返回后内存能否回落。缓存增长也可能触发此提示。"))
        }
    }

    mutating func inspect(_ samples: [PerformanceSample]) {
        guard let last = samples.last else { return }
        let now = last.time
        if let ms = last.longestFrameMS, ms >= 100 || (last.missedDeadlines ?? 0) >= 3 {
            note("hwui", now, L("界面绘制卡顿"), L("最长帧 \(Int(ms)) ms，超时 \(last.missedDeadlines.map(String.init) ?? "—") 帧"),
                 L("回看该时刻的主线程工作和图片解码。"))
        }
        // A missing CPU baseline marks a new segment (pause, process restart or failed read).
        var window: [PerformanceSample] = []
        for s in samples.suffix(55).reversed() {
            if let newer = window.last, newer.time.timeIntervalSince(s.time) > 2.5 { break }
            window.append(s)
            if s.cpuPercent == nil { break }
        }
        let recent = window.prefix { now.timeIntervalSince($0.time) <= 16 }
        if let oldest = recent.last, now.timeIntervalSince(oldest.time) >= 14,
           recent.allSatisfy({ $0.cpuPercent != nil }) {
            let minCPU = recent.compactMap(\.cpuPercent).min() ?? 0
            if let bg = backgroundSince, bg <= oldest.time, minCPU >= 10 {
                note("background", now, L("后台 CPU 持续偏高"), L("持续至少 14 秒，最低 \(Int(minCPU))%"),
                     L("检查后台轮询、定时器和播放任务。"))
            } else if lastInput <= oldest.time && minCPU >= 20 {
                note("idle", now, L("无工作台输入时 CPU 偏高"), L("持续至少 14 秒，最低 \(Int(minCPU))%"),
                     L("先排除自动播放和外部操作，再检查刷新循环。"))
            }
        }
        guard window.count >= 45, now.timeIntervalSince(window[44].time) >= 38 else { return }
        // Compare floors, so transient peaks alone cannot trigger a growth finding.
        let groups = [30, 15, 0].map { window[$0..<($0 + 15)] }
        let rss = groups.compactMap { $0.map(\.rssMiB).min() }
        if rss[1] - rss[0] >= 8, rss[2] - rss[1] >= 8, rss[2] - rss[0] >= 32 {
            note("rss", now, L("内存基线持续上升"), "\(Int(rss[0])) → \(Int(rss[1])) → \(Int(rss[2])) MiB",
                 L("重复进出同一页面，检查返回后内存能否回落。缓存增长也可能触发此提示。"))
        }
        let threads = groups.compactMap { $0.compactMap(\.threads).min() }
        if threads.count == 3, threads[1] > threads[0], threads[2] > threads[1], threads[2] - threads[0] >= 8 {
            note("threads", now, L("线程数持续增长"), "\(threads[0]) → \(threads[1]) → \(threads[2])",
                 L("检查线程池、任务取消和资源释放。"))
        }
    }

    mutating func ingest(_ batch: [PerformanceSignal]) {
        var seen = Set(signals.map(\.id))
        for signal in batch.sorted(by: { $0.time < $1.time }) where seen.insert(signal.id).inserted {
            signals.append(signal)
            let t = signal.time
            switch signal.kind {
            case .crash, .anr, .hang:
                note(signal.kind.rawValue, t, signal.label, signal.source + " " + signal.formatted,
                     L("按时间对照系统诊断日志和最后一次操作。"))
            case .background: backgroundSince = t
            case .foreground: backgroundSince = nil
            case .frame where signal.value >= 100:
                note("frame", t, signal.label, signal.formatted, L("回看该时刻的主线程工作和图片解码。"))
            case .videoFirstFrame where signal.value >= 1000, .stall where signal.value >= 250,
                 .releaseDelay where signal.value >= 2000, .abandonedKiB where signal.value >= 512,
                 .preloadKiB where signal.value >= 8192, .requestAfterExit where signal.value >= 1000:
                note(signal.kind.rawValue, t, signal.label, signal.formatted, L("核对预加载量、请求取消和播放器生命周期。"))
            case .oversizedThumbnail where signal.value >= 4, .imagePixels where signal.value >= 12e6:
                note(signal.kind.rawValue, t, signal.label, signal.formatted, L("按显示尺寸请求缩略图，并在解码前降采样。"))
            case .cold, .warm, .hot, .firstScreen, .interactive, .activity:
                if signal.value >= 2000 {
                    note(signal.kind.rawValue, t, signal.label, signal.formatted, L("检查首屏前的同步初始化与网络等待。"))
                }
            default: break
            }
        }
        signals.sort { $0.time < $1.time }
        if signals.count > 600 { signals.removeFirst(signals.count - 600) }
    }

    var allFindings: [PerformanceFinding] { (findings + network.findings).sorted { $0.time > $1.time } }
}

struct PerformanceMetric: Encodable, Identifiable {
    let name: String
    let value: String
    var id: String { name }

    init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }
}

extension PerformanceTrack {
    var deviceMetrics: [PerformanceMetric] {
        let d = diagnostics
        let last = samples.last
        var rows: [PerformanceMetric] = []
        func metric(_ name: String, _ value: Double?, _ unit: String) {
            if let value { rows.append(.init(name, String(format: "%.1f ", value) + unit)) }
        }
        if let threads = last?.threads { rows.append(.init(L("线程"), "\(threads)")) }
        metric(L("磁盘读取"), last?.readKiBPerSec, "KiB/s")
        metric(L("磁盘写入"), last?.writeKiBPerSec, "KiB/s")
        metric(L("应用目录"), d.storageMiB, "MiB")
        metric(L("电池温度"), d.batteryC, "°C")
        metric(L("电池瞬时功率"), d.batteryMW, "mW")
        metric(L("GPU 完成等待 P95"), last?.gpuTailP95MS, "ms")
        if let ms = samples.compactMap(\.longestFrameMS).max() {
            metric(L("最长界面帧"), ms, "ms")
            if samples.contains(where: { $0.missedDeadlines != nil }) {
                rows.append(.init(L("累计超时帧"), String(samples.compactMap(\.missedDeadlines).reduce(0,+))))
            }
        }
        if let first = d.markerFloors.first, let last = d.markerFloors.last, last.time > first.time {
            rows.append(.init(L("标记间 RSS 变化"), String(format: "%+.1f MiB", last.rss - first.rss)))
        }
        if d.backgroundSince != nil { rows.append(.init(L("应用状态"), L("后台"))) }
        return rows
    }

    var networkMetrics: [PerformanceMetric] {
        let n = diagnostics.network.summary
        guard n.requests > 0 else { return [] }
        func mib(_ bytes: Int?) -> String { bytes.map { String(format: "%.2f MiB", Double($0) / 1048576) } ?? "—" }
        var rows = [PerformanceMetric(L("已捕获请求"), "\(n.requests)"),
                    .init(L("慢请求"), "\(n.slow)"), .init(L("失败"), "\(n.failures)"),
                    .init(L("请求体合计"), mib(n.upload)), .init(L("响应体合计"), mib(n.download)),
                    .init(L("图片 / 视频"), "\(n.images) / \(n.videos)")]
        if n.largestImage > 0 { rows.append(.init(L("最大图片"), mib(n.largestImage))) }
        return rows
    }

    var mediaMetrics: [PerformanceMetric] {
        let signals = diagnostics.signals
        func values(_ kind: PerformanceSignal.Kind) -> [Double] { signals.filter { $0.kind == kind }.map(\.value) }
        let hits = values(.cacheHit).count
        let count = hits + values(.cacheMiss).count
        var rows: [PerformanceMetric] = []
        if count > 0 {
            rows.append(.init(L("缓存命中率"), String(format: "%.1f%% (%d/%d)", Double(hits) / Double(count) * 100, hits, count)))
        }
        let stalls = values(.stall)
        if !stalls.isEmpty { rows.append(.init(L("播放卡顿"), "\(stalls.count) · \(Int(stalls.reduce(0,+))) ms")) }
        let kinds: [PerformanceSignal.Kind] = [.firstScreen, .interactive, .videoFirstFrame, .preloadKiB,
                                               .abandonedKiB, .releaseDelay, .imagePixels, .oversizedThumbnail, .frame]
        for kind in kinds {
            if let last = signals.last(where: { $0.kind == kind }) { rows.append(.init(last.label, last.formatted)) }
        }
        if let start = signals.last(where: { $0.kind == .videoFirstFrame }) {
            let end = signals.first { $0.time > start.time && [.releaseDelay, .pageExit].contains($0.kind) }?.time ?? .distantFuture
            if let peak = samples.filter({ $0.time >= start.time && $0.time <= end }).map(\.rssMiB).max() {
                rows.append(.init(L("视频首帧后 RSS 峰值"), "\(Int(peak)) MiB"))
            }
        }
        return rows
    }

    var launchMetrics: [PerformanceMetric] {
        guard var signal = diagnostics.signals.last(where: { [.cold, .warm, .hot, .processLaunch, .activity].contains($0.kind) }) else { return [] }
        if signal.kind == .activity, let classified = diagnostics.signals.last(where: {
            [.cold, .warm, .hot].contains($0.kind) && abs($0.time.timeIntervalSince(signal.time)) < 1
        }) { signal = classified }
        let start = signal.time.addingTimeInterval(-signal.value / 1000)
        let end = start.addingTimeInterval(10)
        let window = samples.filter { $0.time >= start && $0.time <= end }
        var rows = [PerformanceMetric(signal.label, signal.formatted)]
        if let peak = window.map(\.rssMiB).max() { rows.append(.init(L("RSS 峰值"), "\(Int(peak)) MiB")) }
        if let peak = window.compactMap(\.cpuPercent).max() { rows.append(.init(L("CPU 峰值"), "\(Int(peak))%")) }
        let requests = diagnostics.network.entries.filter { $0.time >= start && $0.time <= end }
        if !requests.isEmpty { rows.append(.init(L("设备请求"), "\(requests.count)")) }
        return rows
    }
}
