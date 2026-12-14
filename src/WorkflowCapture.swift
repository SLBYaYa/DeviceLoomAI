import Foundation

/// Captures semantic workflow steps from the desktop, independently of screen recording.
final class WorkflowCapture {
    private struct Snapshot: Decodable {
        struct Screen: Decodable { let width, height: Double }
        struct Entry: Decodable {
            struct Frame: Decodable { let x, y, width, height: Double }
            let uniqueId: String?
            let role: String?
            let frame: Frame?
        }
        let screen: Screen
        let entries: [Entry]
    }
    private struct Reply: Decodable { let data: Snapshot }
    private var snapshot: Snapshot?
    private var snapshotTime: TimeInterval = 0
    private var steps: [[String: Any]] = []
    private var inputs: [String: String] = [:]
    private(set) var active = false
    private(set) var revision = 0
    var hasSteps: Bool { !steps.isEmpty }

    func start() {
        active = true
        revision += 1
        snapshot = nil
        steps.removeAll()
        inputs.removeAll()
    }

    func acceptSnapshot(_ data: Data, revision: Int) {
        guard active, revision == self.revision else { return }
        snapshot = (try? JSONDecoder().decode(Reply.self, from: data))?.data
        snapshotTime = ProcessInfo.processInfo.systemUptime
    }

    func stopEmpty() {
        guard !hasSteps else { return }
        active = false
        revision += 1
        snapshot = nil
    }

    func touch(from start: CGPoint, to end: CGPoint, duration: TimeInterval, dragged: Bool) {
        guard active, steps.count < 1000 else { return }
        let milliseconds = Int((min(5, max(0.05, duration)) * 1000).rounded())
        if dragged {
            append(["action": "swipe", "from_coords": coords(start), "to_coords": coords(end), "duration_ms": milliseconds])
            return
        }
        var step: [String: Any] = ["action": duration >= 0.30 ? "long_press" : "tap"]
        if let identifier = identifier(at: start) {
            step["predicate"] = ["id": identifier]
        } else {
            step["coords"] = coords(start)
        }
        if duration >= 0.30 { step["duration_ms"] = milliseconds }
        append(step)
    }

    func button(_ key: String, replacesHome: Bool = false) {
        guard active else { return }
        if key == "recents" {
            if replacesHome && steps.last?["key"] as? String == "home" { steps.removeLast() }
            append(["action": "button", "button": key])
            return
        }
        guard ["home", "back"].contains(key) else { return }
        append(["action": "press_key", "key": key])
    }

    func pasteParameter() {
        guard active, steps.count < 1000 else { return }
        let name = "recorded_input_\(inputs.count + 1)"
        inputs[name] = ""
        append(["action": "paste", "text": "${" + name + "}"])
    }

    func assertText(_ text: String) {
        guard !text.isEmpty else { return }
        append(["action": "assert_exists", "predicate": ["text": text], "timeout_ms": 3000])
    }

    func save(to url: URL) throws {
        var document: [String: Any] = ["version": "1", "steps": steps]
        if !inputs.isEmpty { document["params"] = inputs }
        let data = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data([10])).write(to: url, options: .atomic)
        active = false
        revision += 1
        snapshot = nil
    }

    private func append(_ step: [String: Any]) {
        guard active, steps.count < 1000 else { return }
        steps.append(step)
        snapshot = nil
        revision += 1
    }

    private func coords(_ point: CGPoint) -> [String: Double] {
        ["x_percent": min(1, max(0, point.x)) * 100, "y_percent": min(1, max(0, point.y)) * 100]
    }

    private func identifier(at point: CGPoint) -> String? {
        guard let snapshot, snapshot.screen.width > 0, snapshot.screen.height > 0,
              ProcessInfo.processInfo.systemUptime - snapshotTime <= 2 else { return nil }
        let x = point.x * snapshot.screen.width
        let y = point.y * snapshot.screen.height
        let hits = snapshot.entries.filter { entry in
            guard let frame = entry.frame, let role = entry.role else { return false }
            return ["button", "link", "switch", "textfield", "cell", "tab"].contains(role.lowercased())
                && frame.width > 0 && frame.height > 0
                && x >= frame.x && x < frame.x + frame.width && y >= frame.y && y < frame.y + frame.height
        }
        let ids = Set(hits.compactMap(\.uniqueId).filter { !$0.isEmpty })
        guard ids.count == 1, let id = ids.first,
              snapshot.entries.lazy.filter({ $0.uniqueId == id }).count == 1 else { return nil }
        return id
    }
}
