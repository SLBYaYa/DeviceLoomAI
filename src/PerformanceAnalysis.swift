import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

enum PerformanceAnalysis {
    // No device names, bundle IDs, URLs, log text or app-supplied strings enter the model.
    static func facts(_ track: PerformanceTrack) -> String {
        let samples = track.samples
        let d = track.diagnostics
        let n = d.network.summary
        func peak(_ values: [Double]) -> String {
            values.max().map { String(format: "%.1f", $0) } ?? "?"
        }
        let issues = d.allFindings.map { $0.code + " " + $0.evidence }.joined(separator: "\n")
        let metrics = Dictionary(grouping: d.signals, by: \.kind).map { kind, rows in
            "\(kind.rawValue) count=\(rows.count) max=\(peak(rows.map(\.value)))"
        }.sorted().joined(separator: "\n")
        return """
            \(track.device.kind.rawValue), \(samples.count) samples. CPU peak \(peak(samples.compactMap(\.cpuPercent)))% (100% per core). \
            RSS peak \(peak(samples.map(\.rssMiB))) MiB. Longest observed HWUI frame \(peak(samples.compactMap(\.longestFrameMS))) ms.
            Proxy (all device apps, attribution unknown): \(n.requests) requests, \(n.failures) failures, \(n.slow) slow.
            \(issues)
            \(metrics)
            """
    }

    static func prompt(_ track: PerformanceTrack) -> String {
        let request = AppLanguage.current == .chinese
            ? "请根据以下性能样本，按优先级列出观察结果、证据和复测步骤。设备流量无法归因到单个应用，内存增长不足以证明泄漏。"
            : "Prioritize observations, evidence and verification steps for this trace. Device traffic has no app attribution. Memory growth alone cannot prove a leak."
        return request + "\n\n" + facts(track)
    }

    static func fallback(_ track: PerformanceTrack) -> String {
        let findings = track.diagnostics.allFindings
        let rss = Int(track.samples.map(\.rssMiB).max() ?? 0)
        var lines = [L("本机 AI 暂不可用，以下为规则分析。"), L("\(track.samples.count) 个样本") + " · RSS ↑ \(rss) MiB"]
        if findings.isEmpty { lines.append(L("暂未触发诊断规则。建议重复同一操作，再观察内存与 CPU 是否回落。")) }
        for f in findings.prefix(3) { lines.append(f.title + " · " + f.evidence + "\n" + f.suggestion) }
        return lines.joined(separator: "\n\n")
    }

    static func generate(_ track: PerformanceTrack) async -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26, *), case .available = SystemLanguageModel.default.availability {
            let language = AppLanguage.current == .chinese ? "Simplified Chinese" : "English"
            let session = LanguageModelSession(instructions: """
                You are a mobile performance engineer. Reply in \(language) in 3 short plain-text bullet points. \
                Quote concrete observations, state uncertainty and suggest a verification step. \
                No causal claims. RSS growth alone cannot prove a leak. Device proxy data cannot be attributed to this app. \
                Missing data is unknown. Never invent measurements.
                """)
            if let response = try? await session.respond(to: facts(track)), !response.content.isEmpty {
                return L("本机 AI 分析") + "\n\n" + response.content
            }
        }
        #endif
        return fallback(track)
    }
}
