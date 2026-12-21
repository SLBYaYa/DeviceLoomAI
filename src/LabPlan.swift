import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

enum LabStep: Equatable {
    case inspect
    case tap(String)
    case expect(String)
    case swipe(String)
    case home
    case geometry(String)
    case wait(Double)

    var needsFailureFrame: Bool {
        if case .geometry = self { return false }
        return true
    }

    var label: String {
        switch self {
        case .inspect: return L("检查画面")
        case .home: return L("回到主屏幕")
        case .tap(let text): return L("点击") + " · " + text
        case .expect(let text): return L("检查文本") + " · " + text
        case .swipe(let direction): return L("滑动") + " · " + direction
        case .wait(let seconds): return L("等待") + " · \(seconds) s"
        case .geometry(let key):
            let i = LabHinge.index(key)
            return i >= 0 ? LabHinge.titles[i] : (key == "portrait" ? L("设备竖屏") : L("设备向左横屏"))
        }
    }

    static func parse(_ script: String) throws -> [Self] {
        let lines = script.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard (1...40).contains(lines.count) else { throw DeviceTools.failure(L("请输入 1 至 40 步操作")) }
        return try lines.enumerated().map { index, line in
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            let value = parts.count == 2 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            let error = DeviceTools.failure(L("请检查第 \(index + 1) 步"))
            guard value.count <= 120 else { throw error }
            if !value.isEmpty {
                switch parts[0].lowercased() {
                case "tap", "点击": return .tap(value)
                case "expect", "检查文本": return .expect(value)
                case "swipe", "滑动":
                    let directions = ["上": "up", "下": "down", "左": "left", "右": "right"]
                    let direction = directions[value] ?? value.lowercased()
                    guard ["up", "down", "left", "right"].contains(direction) else { throw error }
                    return .swipe(direction)
                case "wait", "等待":
                    guard let seconds = Double(value), (0.1...30).contains(seconds) else { throw error }
                    return .wait(seconds)
                default: throw error
                }
            }
            switch line.lowercased() {
            case "inspect", "检查画面": return .inspect
            case "home", "回到主屏幕": return .home
            case "portrait", "竖屏": return .geometry("portrait")
            case "landscape", "横屏": return .geometry("landscapeLeft")
            case "closed", "合上", "折叠": return .geometry("closed")
            case "half-open", "半开": return .geometry("half-open")
            case "open", "展开": return .geometry("open")
            default: throw error
            }
        }
    }

    static func screens(foldable: Bool, postures: Bool, rotate: Bool) -> [Self] {
        let variants: [Self] = rotate
            ? [.geometry("portrait"), .inspect, .geometry("landscapeLeft"), .inspect] : [.inspect]
        guard foldable && postures else { return variants }
        return LabHinge.keys.flatMap { [.geometry($0)] + variants }
    }

    // Translate a small, explicit vocabulary offline. Reject the entire plan on an unknown clause.
    static func localPlan(_ request: String) throws -> String {
        let aliases = ["上滑": "swipe up", "下滑": "swipe down", "左滑": "swipe left", "右滑": "swipe right",
                       "回到桌面": "home", "横屏": "landscape", "竖屏": "portrait", "合上": "closed",
                       "折叠": "closed", "半开": "half-open", "展开": "open", "检查画面": "inspect",
                       "fold": "closed", "unfold": "open", "half open": "half-open"]
        let phrases = request.components(separatedBy: CharacterSet(charactersIn: "，,。；;\n、"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var commands: [String] = []
        for phrase in phrases {
            var text = phrase.replacingOccurrences(of: #"^(然后|接着|先|再|then\s+)"#, with: "",
                                                    options: [.regularExpression, .caseInsensitive])
            if let prefix = ["点击", "检查文本", "等待"].first(where: { text.hasPrefix($0) }) {
                var value = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if prefix == "等待", value.hasSuffix("秒") { value.removeLast() }
                text = prefix + " " + value
            }
            let line = aliases[text.lowercased()] ?? text
            let step = try parse(line)[0]
            if step == .inspect && commands.last == "inspect" { continue }
            commands.append(line)
            switch step {
            case .geometry, .swipe: commands.append("inspect")
            default: break
            }
        }
        let script = commands.joined(separator: "\n")
        _ = try parse(script)
        return script
    }

    static func plan(_ request: String) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26, *), case .available = SystemLanguageModel.default.availability {
            let model = LanguageModelSession(instructions: """
                Convert a mobile UI test request into plain lines, no markup. Only these commands are valid:
                inspect, home, landscape, portrait, closed, half-open, open, swipe up/down/left/right,
                wait <seconds 0.1–30>, tap <exact visible text>, expect <visible text>.
                Preserve the language of labels, no quotes. Output one iteration. Never invent a target.
                Output UNSUPPORTED if the user requests anything else.
                """)
            let content = try await model.respond(to: request).content
            _ = try parse(content)
            return content
        }
        #endif
        return try localPlan(request)
    }

    static var canPlan: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26, *), case .available = SystemLanguageModel.default.availability { return true }
        #endif
        return false
    }
}
