import AppKit
import Foundation

@main struct FoldSmoke {
    struct Result: Decodable {
        let activePanel: SimTile.Panel
        let angleDegrees: Double
    }

    @MainActor static func test() async throws {
        guard CommandLine.arguments.count == 3 else { throw DeviceTools.failure("Usage: FoldSmoke QA_DEVICE PROJECT_ROOT") }
        let id = CommandLine.arguments[1]
        let root = URL(fileURLWithPath: CommandLine.arguments[2])
        _ = NSApplication.shared
        guard SGLoadFrameworks(), let records = SGFetchBooted() as? [[String: Any]],
              let record = records.first(where: { $0["udid"] as? String == id }),
              let name = record["name"] as? String, name.hasPrefix("SimGrid Fold QA "),
              record["foldable"] as? Bool == true, let device = record["dev"] else {
            throw DeviceTools.failure("Use an explicitly named booted SimGrid Fold QA iPhone Duo")
        }
        guard let events = ProcessInfo.processInfo.environment["SIMGRID_FOLD_EVENT_LOG"] else { throw DeviceTools.failure("Provide SIMGRID_FOLD_EVENT_LOG for the Safari pointer fixture") }
        func eventCount() -> Int { (try? String(contentsOfFile: events, encoding: .utf8).split(separator: "\n").count) ?? 0 }
        let tile = SimTile(device: device as AnyObject, name: name, udid: id, index: 1, foldable: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tile
        for pose in ["closed", "half-open", "open"] {
            let output = try DeviceTools.run("python3", [root.appendingPathComponent("agent/fold_device.py").path, "--device", id, pose])
            let result = try JSONDecoder().decode(Result.self, from: output)
            let environment = ProcessInfo.processInfo.environment
            if let bundle = environment["SIMGRID_FOLD_FIXTURE_BUNDLE"] {
                _ = try DeviceTools.run("xcrun", ["simctl", "launch", "--terminate-running-process", id, bundle])
            } else if let url = environment["SIMGRID_FOLD_FIXTURE_URL"] {
                _ = try DeviceTools.run("xcrun", ["simctl", "openurl", id, url])
            }
            tile.showPanel(result.activePanel)
            let deadline = Date().addingTimeInterval(10)
            repeat {
                tile.tick()
                try await Task.sleep(for: .milliseconds(55))
            } while (tile.surfW != CGFloat(result.activePanel.nativeSize[0]) || tile.surfH != CGFloat(result.activePanel.nativeSize[1]) || !tile.readyForTouch) && Date() < deadline
            guard tile.surfW == CGFloat(result.activePanel.nativeSize[0]), tile.surfH == CGFloat(result.activePanel.nativeSize[1]),
                  tile.readyForTouch, tile.displayedScreenContents != nil else { throw DeviceTools.failure("Wrong card framebuffer for " + pose) }
            guard tile.cardPreview.span == (pose == "closed" ? 1 : 2) else {
                throw DeviceTools.failure("Wrong device grid width for " + pose)
            }
            tile.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(700))
            let bounds = tile.displayView.bounds
            let point = tile.displayView.convert(NSPoint(x: bounds.width * 0.33, y: bounds.height * 0.40), to: nil)
            let before = eventCount()
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1) else { throw DeviceTools.failure("Missing mouse event") }
                if type == .leftMouseDown { tile.mouseDown(with: event) } else { tile.mouseUp(with: event) }
                try await Task.sleep(for: .milliseconds(100))
            }
            let eventDeadline = Date().addingTimeInterval(4)
            while eventCount() == before, Date() < eventDeadline { try await Task.sleep(for: .milliseconds(100)) }
            guard eventCount() > before else { throw DeviceTools.failure("No pointer event at active panel for " + pose) }
            let dragEnd = tile.displayView.convert(NSPoint(x: bounds.width * 0.55, y: bounds.height * 0.46), to: nil)
            let beforeDrag = eventCount()
            for (type, location) in [(NSEvent.EventType.leftMouseDown, point), (.leftMouseDragged, dragEnd), (.leftMouseUp, dragEnd)] {
                let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 2, clickCount: 1, pressure: 1)!
                switch type {
                case .leftMouseDown: tile.mouseDown(with: event)
                case .leftMouseDragged: tile.mouseDragged(with: event)
                default: tile.mouseUp(with: event)
                }
                try await Task.sleep(for: .milliseconds(110))
            }
            let dragDeadline = Date().addingTimeInterval(3)
            while eventCount() < beforeDrag + 2, Date() < dragDeadline { try await Task.sleep(for: .milliseconds(70)) }
            guard eventCount() >= beforeDrag + 2 else { throw DeviceTools.failure("No drag on the active panel for " + pose) }
            print("\(pose) \(Int(result.angleDegrees.rounded()))° : \(Int(tile.surfW)) × \(Int(tile.surfH)), \(result.activePanel.currentOrientation ?? "?")")
        }
    }
    static func main() async {
        do { try await test() }
        catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    }
}
