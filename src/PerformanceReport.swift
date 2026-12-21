import Foundation

struct PerformanceReport: Encodable {
    struct Device: Encodable {
        let deviceID: String
        let name: String
        let platform: String
        let application: String
        let samples: [PerformanceSample]
        let events: [PerformanceEvent]
        let findings: [PerformanceFinding]
        let measurements: [PerformanceSignal]
        let resources: [PerformanceMetric]
        let startup: [PerformanceMetric]
        let media: [PerformanceMetric]
        let deviceTraffic: PerformanceNetwork.Summary
        let networkMetrics: [PerformanceMetric]
        let assessment: String?
        let assessedAt: Date?

        func chart(_ title: String, color: String, metric: (PerformanceSample) -> Double?) -> String {
            let series = samples.compactMap(metric)
            guard let first = samples.first, let last = samples.last,
                  let minValue = series.min(), let maxValue = series.max() else { return "" }
            let span = max(last.time.timeIntervalSince(first.time), 1)
            let low = max(0, minValue - maxValue * 0.02)
            let range = max(1, maxValue - low)
            var path = ""
            var previous: PerformanceSample?
            for sample in samples {
                guard let value = metric(sample) else { previous = nil; continue }
                let x = sample.time.timeIntervalSince(first.time) / span * 800
                let y = 50 - 46 * (value - low) / range
                let connected = previous.map { sample.time.timeIntervalSince($0.time) < 2.6 && sample.cpuPercent != nil } ?? false
                path += (connected ? "L" : "M") + String(format: "%.1f %.1f ", x, y)
                previous = sample
            }
            let limits = String(format: "%.1f – %.1f", minValue, maxValue)
            return """
                <div><b style="color:\(color)">\(title)</b> &nbsp; \(limits)
                <svg width="100%" viewBox="0 0 800 54" role="img" aria-label="\(title)">
                <path d="M0 51H800" stroke="#d6e1eb"/>
                <path d="\(path)" fill="none" stroke="\(color)" stroke-width="2" stroke-linejoin="round"/>
                </svg></div>
                """
        }
    }

    let version = 2
    let created = Date()
    let devices: [Device]

    init(_ tracks: [PerformanceTrack]) {
        devices = tracks.compactMap { track in
            guard let app = track.app, !track.samples.isEmpty else { return nil }
            return Device(deviceID: track.id, name: track.device.name, platform: track.device.kind.rawValue,
                          application: app.id, samples: track.samples, events: track.events,
                          findings: track.diagnostics.allFindings, measurements: track.diagnostics.signals,
                          resources: track.deviceMetrics, startup: track.launchMetrics, media: track.mediaMetrics,
                          deviceTraffic: track.diagnostics.network.summary, networkMetrics: track.networkMetrics,
                          assessment: track.diagnostics.assessment, assessedAt: track.diagnostics.assessedAt)
        }
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    // No external scripts, fonts, or device content. Reports can be opened offline.
    func html() -> String {
        func escape(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        func number(_ value: Double?) -> String {
            value.map { String(format: "%.1f", $0) } ?? "—"
        }
        func stamp(_ date: Date) -> String {
            date.formatted(date: .omitted, time: .standard)
        }
        var result = """
            <!doctype html><meta charset="utf-8"><title>DeviceLoomAI · Performance</title>
            <style>body{font:14px -apple-system,system-ui;max-width:960px;margin:38px auto;padding:0 20px;color:#142638}
            section{margin:24px 0;padding:12px 24px;border:1px solid #ccd6e0;border-radius:14px;overflow:auto}
            h1,h2{margin-bottom:4px}p{color:#456}table{width:100%;text-align:right;font-variant-numeric:tabular-nums}
            th,td{padding:6px;border-bottom:1px solid #e3e7ec}summary{cursor:pointer}details{padding:12px 0}</style>
            <h1>DeviceLoomAI · \(L("性能报告"))</h1>\(created.formatted())
            <p>\(L("CPU 以单核为 100%。内存为主进程常驻内存。HWUI 仅统计新绘制的界面帧。"))</p>
            """
        for device in devices {
            result += """
                <section><h2>\(escape(device.name))</h2>\(escape(device.application)) · \(escape(device.deviceID))
                <p>\(stamp(device.samples[0].time)) – \(stamp(device.samples[device.samples.count - 1].time))</p>
                \(device.chart("CPU %", color: "#1c6ddd") { $0.cpuPercent })
                \(device.chart("RSS MiB", color: "#007a76") { $0.rssMiB })
                \(device.chart("HWUI FPS", color: "#b85605") { $0.hwuiFPS })
                """
            if let assessment = device.assessment, let date = device.assessedAt {
                result += "<h3>\(L("诊断")) · \(stamp(date))</h3><div style='white-space:pre-wrap'>\(escape(assessment))</div>"
            }
            for f in device.findings {
                result += "<p><b>\(stamp(f.time)) · \(escape(f.title))</b> · \(escape(f.evidence))<br>\(escape(f.suggestion))</p>"
            }
            for (name, rows) in [(L("资源与绘制"), device.resources), (L("最近启动"), device.startup),
                                 (L("应用事件"), device.media), (L("设备抓包"), device.networkMetrics)] where !rows.isEmpty {
                result += "<h3>" + escape(name) + "</h3>"
                result += rows.map { "<b>" + escape($0.name) + "</b> " + escape($0.value) }.joined(separator: " &nbsp; · &nbsp; ")
            }
            if !device.networkMetrics.isEmpty {
                result += "<p>\(L("包含整台设备的请求。仅统计已知正文大小，最多保留 600 条。"))</p>"
            }
            if !device.measurements.isEmpty {
                result += "<details><summary>\(L("事件记录"))</summary>"
                for s in device.measurements {
                    result += "<p>\(stamp(s.time)) · \(escape(s.source)) · \(escape(s.label)) \(escape(s.formatted))</p>"
                }
                result += "</details>"
            }
            for event in device.events { result += "<p>\(stamp(event.time)) · \(escape(event.text))</p>" }
            result += """
                <details><summary>\(L("\(device.samples.count) 个样本"))</summary>
                <table><thead><tr><th>\(L("时间"))</th><th>PID</th><th>CPU %</th><th>RSS MiB</th><th>\(L("线程"))</th>
                <th>Read KiB/s</th><th>Write KiB/s</th><th>GPU tail P95 ms</th><th>HWUI FPS</th><th>P95 ms</th><th>\(L("超时帧"))</th></tr></thead><tbody>
                """
            for s in device.samples {
                result += """
                    <tr><td>\(stamp(s.time))</td><td>\(s.pid)</td><td>\(number(s.cpuPercent))</td>
                    <td>\(number(s.rssMiB))</td><td>\(s.threads.map(String.init) ?? "—")</td>
                    <td>\(number(s.readKiBPerSec))</td><td>\(number(s.writeKiBPerSec))</td><td>\(number(s.gpuTailP95MS))</td>
                    <td>\(number(s.hwuiFPS))</td><td>\(number(s.p95FrameMS))</td>
                    <td>\(s.missedDeadlines.map(String.init) ?? "—")</td></tr>
                    """
            }
            result += "</tbody></table></details></section>"
        }
        return result
    }
}
