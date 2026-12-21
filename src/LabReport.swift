import Foundation

struct LabRecord: Encodable {
    let iteration: Int
    let step: Int
    let action: String
    let started: Date
    var seconds: Double = 0
    var screenshot: String?
    var resolution: String?
    var findings: [ScreenInspector.Finding] = []
    var failure: String?
}

struct LabResult: Encodable {
    let id: String
    let name: String
    var records: [LabRecord] = []
    var cancelled = false
    var error: String?
    var performanceError: String?
    var performance: PerformanceReport?
    var failed: Bool { error != nil || records.contains { $0.failure != nil } }
    var issues: Int { records.reduce(0) { $0 + $1.findings.count } }
    var status: String {
        if cancelled { return L("已取消") }
        if failed { return L("失败") }
        return issues > 0 ? L("\(issues) 项待核对") : L("已完成")
    }
}

struct LabReport: Encodable {
    let mode: String
    let started: Date
    let results: [LabResult]

    static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SimGrid/Test Reports")
    }

    static func directory(under base: URL = root) throws -> URL {
        let date = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = base.appendingPathComponent(date + "-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    func save(in folder: URL) throws -> URL {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: folder.appendingPathComponent("run.json"), options: .atomic)
        for (i, result) in results.enumerated() {
            if let report = result.performance {
                try report.html().write(to: folder.appendingPathComponent("performance-\(i).html"), atomically: true, encoding: .utf8)
            }
        }
        let url = folder.appendingPathComponent("report.html")
        try html().write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func html() -> String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        func peak(_ values: [Double]) -> String { values.max().map { String(format: "%.1f", $0) } ?? "—" }
        let total = results.reduce(0) { $0 + $1.issues }
        var output = """
        <!doctype html><meta charset="UTF-8"><meta name="viewport" content="width=device-width">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src 'self' file:; style-src 'unsafe-inline'">
        <title>DeviceLoomAI · \(escape(mode))</title>
        <style>
        :root{color-scheme:light dark}body{font:14px/1.55 system-ui;margin:4vh auto;padding:0 4vw;max-width:1140px}
        section{border-top:1px solid #8886;margin:28px 0}h1,h2{letter-spacing:-.03em;margin:14px 0 4px}
        small{opacity:.75}a{color:light-dark(#1555b7,#90c4ff)}strong{color:light-dark(#ac2940,#ff92a4)}
        .shots{display:grid;grid-template-columns:repeat(auto-fill,minmax(235px,1fr));gap:16px}
        article{border-radius:14px;background:#8495ab15;padding:12px;overflow-wrap:anywhere}
        .shot{position:relative;display:block;margin:8px auto;width:fit-content}
        img{display:block;max-width:100%;max-height:460px;border-radius:6px}
        i{position:absolute;outline:2px solid #f07020;background:#ff990030}p{white-space:pre-wrap;overflow-wrap:anywhere}
        li{padding:3px 0}summary{cursor:pointer;padding:12px 0;font-weight:600}
        </style>
        <small>DeviceLoomAI &nbsp; / &nbsp; \(started.formatted())</small>
        <h1>\(escape(mode))</h1>
        <p>\(L("设备")) \(results.count) · \(L("失败")) \(results.filter(\.failed).count) · \(L("\(total) 项待核对"))</p>
        <small>\(L("橙框标出疑似布局问题，请对照截图核实。"))</small>
        """
        for (index, result) in results.enumerated() {
            output += "<section><h2>\(escape(result.name)) · \(result.status)</h2><small>\(escape(result.id))</small>"
            if let error = result.error { output += "<p><strong>\(escape(error))</strong></p>" }
            if let error = result.performanceError { output += "<p>\(escape(error))</p>" }
            if let perf = result.performance?.devices.first {
                output += """
                <p>\(escape(perf.application)) · \(L("\(perf.samples.count) 个样本")) · \(L("峰值")) CPU \(peak(perf.samples.compactMap(\.cpuPercent)))% / RSS \(peak(perf.samples.map(\.rssMiB))) MiB
                <a href="performance-\(index).html">\(L("性能分析")) ↗</a></p>
                """
                for finding in perf.findings.prefix(4) {
                    output += "<p>\(escape(finding.title)) · \(escape(finding.evidence))</p>"
                }
            }
            output += "<details \(result.failed ? "open" : "")><summary>\(L("步骤记录")) · \(result.records.count)</summary><ol>"
            for row in result.records {
                output += "<li>\(row.iteration).\(row.step) · \(escape(row.action)) <small>\(row.started.formatted(date: .omitted, time: .standard)) · \(String(format: "%.2f", row.seconds)) s</small>"
                if let error = row.failure { output += " <strong>\(escape(error))</strong>" }
                output += "</li>"
            }
            output += "</ol></details><div class='shots'>"
            for row in result.records {
                guard let path = row.screenshot else { continue }
                output += """
                <article><b>\(row.iteration).\(row.step) · \(escape(row.action))</b><br><small>\(escape(row.resolution ?? ""))</small>
                <a class="shot" href="\(escape(path))"><img loading="lazy" src="\(escape(path))" alt="">
                """
                for finding in row.findings {
                    let r = finding.rect
                    output += "<i style='left:\(r.minX * 100)%;top:\(r.minY * 100)%;width:\(r.width * 100)%;height:\(r.height * 100)%'></i>"
                }
                output += "</a>"
                if let error = row.failure { output += "<strong>\(escape(error))</strong>" }
                output += Set(row.findings.map(\.title)).sorted().map(escape).joined(separator: " · ") + "</article>"
            }
            output += "</div></section>"
        }
        return output
    }
}
