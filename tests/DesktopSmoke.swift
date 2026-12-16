import AppKit
import AVFoundation

// This driver only mutates an explicitly named SimGrid QA simulator.
@main struct DesktopSmoke {
    static func check(_ test: @autoclosure () -> Bool, _ message: String) throws {
        if !test() { throw DeviceTools.failure(message) }
    }

    static func menuItem(_ key: String, in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.representedObject as? String == key { return item }
            if let match = menuItem(key, in: item.submenu) { return match }
        }
        return nil
    }

    @MainActor static func wait(_ seconds: Double, for condition: () throws -> Bool) async throws {
        let limit = Date().addingTimeInterval(seconds)
        repeat {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(180))
        } while Date() < limit
        throw DeviceTools.failure("Timed out waiting for the device action")
    }

    @MainActor static func main() async throws {
        let app = NSApplication.shared
        guard CommandLine.arguments.count == 3 else { throw DeviceTools.failure("Usage: DesktopSmoke QA_UDID OUTPUT_DIRECTORY") }
        let id = CommandLine.arguments[1]
        let directory = URL(fileURLWithPath: CommandLine.arguments[2])
        guard SGLoadFrameworks(), let records = SGFetchBooted() as? [[String: Any]],
              let record = records.first(where: { $0["udid"] as? String == id }),
              let name = record["name"] as? String, name.hasPrefix("SimGrid Desktop Actions QA"),
              let device = record["dev"] else { throw DeviceTools.failure("A booted SimGrid Desktop Actions QA test simulator is required") }
        let workspace = Workspace(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        func walk(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(walk) }
        try check(walk(workspace).contains { ($0 as? NSButton)?.title == L("运行台") }, "Missing run dashboard")
        let bootMenu = NSMenu()
        bootMenu.addItem(withTitle: "启动设备", action: nil, keyEquivalent: "")
        try await wait(20) {
            workspace.menuNeedsUpdate(bootMenu)
            return bootMenu.items.contains { $0.title == L("创建 iOS 模拟器…") && ($0.submenu?.items.count ?? 0) > 0 }
        }
        print("Workspace exposes the dashboard and installed simulator runtimes")
        let tile = SimTile(device: device as AnyObject, name: name, udid: id, index: 1)
        let readAppearance = { try String(decoding: DeviceTools.run("xcrun", ["simctl", "ui", id, "appearance"]), as: UTF8.self) }
        func select(_ key: String) throws {
            guard let item = menuItem(key, in: tile.menu), let action = item.action,
                  app.sendAction(action, to: item.target, from: item) else { throw DeviceTools.failure("Missing menu action: " + key) }
        }
        _ = try DeviceTools.run("xcrun", ["simctl", "ui", id, "appearance", "light"])
        try select("dark")
        try await wait(12) { try readAppearance().contains("dark") }
        try select("light")
        try await wait(12) { try readAppearance().contains("light") }
        print("Appearance commands changed the target runtime")

        if let source = ProcessInfo.processInfo.environment["SIMGRID_TEST_BREAKPOINT"] {
            let debugMenu = DeviceMenu(tile: tile)
            debugMenu.startBreakpoint(bundle: "local.simgrid.desktopbreakpoint", source: URL(fileURLWithPath: source), line: 8)
            try await wait(60) {
                app.windows.compactMap { $0.contentView as? NSScrollView }.compactMap { $0.documentView as? NSTextView }
                    .contains { $0.string.contains("stop reason = breakpoint") && $0.string.contains("detached") }
            }
            print("Source breakpoint captured a backtrace and detached")
        }
        try select("tree")
        try await wait(20) {
            app.windows.compactMap { $0.contentView as? NSScrollView }
                .compactMap { $0.documentView as? NSTextView }.contains { $0.string.contains("App:") }
        }
        if ProcessInfo.processInfo.environment["SIMGRID_TEST_BIOMETRICS"] == "1" {
            try select("biometricSuccess")
            try await wait(20) {
            app.windows.compactMap { $0.contentView as? NSScrollView }
                .compactMap { $0.documentView as? NSTextView }.contains { $0.string.contains("biometric") }
            }
        }
        try select("logs")
        _ = try DeviceTools.run("xcrun", ["simctl", "launch", id, "com.apple.Preferences"])
        try await wait(20) {
            app.windows.contains { $0.title.hasSuffix(" · 日志") &&
                ((($0.contentView as? NSScrollView)?.documentView as? NSTextView)?.string.count ?? 0) > 50 }
        }
        DeviceReport.closeAll()
        print("UI inspection and live logs populated their report windows")

        let destination = directory.appendingPathComponent("test-recording.mp4")
        var finished: Result<URL, Error>?
        _ = try DeviceRecording(id: id, android: false, destination: destination) { finished = $0 }
        try await Task.sleep(for: .seconds(3))
        try select("dark")
        try await wait(12) { try readAppearance().contains("dark") }
        DeviceRecording.stop(id)
        try await wait(20) { finished != nil }
        guard let url = try finished?.get() else { throw DeviceTools.failure("No recording on completion") }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        try check(duration.seconds > 0 && !tracks.isEmpty, "Invalid video output")
        print("Playable MP4: \(duration.seconds)s, \(tracks.count) video track(s)")

        if ProcessInfo.processInfo.environment["SIMGRID_TEST_MOCK_ANDROID"] == "1" {
            let android = try AndroidDevice.connected()
            try check(android.count == 1 && android[0].name == "Test Phone", "adb discovery incorrectly included an offline or unauthorized device")
            let captured = try android[0].capture()
            try check(captured.width > 0, "Missing mocked Android frame")
            let target = SimTile(device: nil, name: android[0].name, udid: android[0].serial, index: 2, android: android[0])
            try check(menuItem("back", in: target.menu) != nil && menuItem("slim", in: target.menu) == nil, "Wrong Android actions")
            try android[0].gesture(from: CGPoint(x: 0.5, y: 0.25), to: CGPoint(x: 0.5, y: 0.25), dragged: false,
                                    duration: 0.075, pixels: CGSize(width: 400, height: 800))
            print("Android fixture: discovery, preview, platform menu and tap")
        }
    }
}
