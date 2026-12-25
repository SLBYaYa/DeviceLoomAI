import AppKit
import Foundation

@main struct AndroidCardSmoke {
    private final class Scroll: NSEvent {
        var point = NSPoint.zero
        override var type: NSEvent.EventType { .scrollWheel }
        override var locationInWindow: NSPoint { point }
        var scrollPhase: NSEvent.Phase = .changed
        var delta: CGFloat = -8
        override var phase: NSEvent.Phase { scrollPhase }
        override var momentumPhase: NSEvent.Phase { [] }
        override var hasPreciseScrollingDeltas: Bool { true }
        override var scrollingDeltaX: CGFloat { 0 }
        override var scrollingDeltaY: CGFloat { delta }
        override var modifierFlags: NSEvent.ModifierFlags { [] }
        override var timestamp: TimeInterval { ProcessInfo.processInfo.systemUptime }
    }

    static func runADB(_ serial: String, _ args: [String]) throws -> String {
        String(decoding: try DeviceTools.run("adb", ["-s", serial] + args), as: UTF8.self)
    }
    static func settingsTree(_ serial: String) throws -> XMLDocument {
        let path = "/data/local/tmp/simgrid-card-" + UUID().uuidString + ".xml"
        for _ in 0..<3 {
            _ = try runADB(serial, ["shell", "uiautomator", "dump", "--compressed", path])
            if let data = try? DeviceTools.run("adb", ["-s", serial, "exec-out", "cat", path]),
               !data.isEmpty, let tree = try? XMLDocument(data: data) { return tree }
        }
        throw DeviceTools.failure("Android settings accessibility tree did not become ready")
    }
    static func buttonCenter(_ tree: XMLDocument) throws -> CGPoint {
        guard let element = try tree.nodes(forXPath: "//node[starts-with(@text,'Network')]").first as? XMLElement,
              let bounds = element.attribute(forName: "bounds")?.stringValue else { throw DeviceTools.failure("Missing Settings row") }
        let values = bounds.split { !$0.isNumber }.compactMap { Double($0) }
        guard values.count == 4 else { throw DeviceTools.failure("Invalid Settings bounds") }
        return CGPoint(x: (values[0] + values[2]) / 2, y: (values[1] + values[3]) / 2)
    }

    @MainActor static func run() async throws {
        guard CommandLine.arguments.count == 4 else { throw DeviceTools.failure("Usage: AndroidCardSmoke SERIAL QA_AVD OUTPUT_DIRECTORY") }
        let serial = CommandLine.arguments[1], name = CommandLine.arguments[2]
        let output = URL(fileURLWithPath: CommandLine.arguments[3])
        guard name.hasPrefix("SimGrid_Card_QA_"), serial.hasPrefix("emulator-"),
              try runADB(serial, ["emu", "avd", "name"]).components(separatedBy: .newlines).first == name,
              let android = try AndroidDevice.connected().first(where: { $0.serial == serial }) else {
            throw DeviceTools.failure("Select the named, isolated Android card QA emulator")
        }
        _ = NSApplication.shared
        let corner = try android.displayCornerFraction(shortSide: 1080)
        let tile = SimTile(device: nil, name: "Pixel 7", udid: serial, index: 1, android: android)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tile
        for (rotation, width, height) in [(0,1080,2400), (1,2400,1080), (3,2400,1080)] {
            _ = try runADB(serial, ["shell", "wm", "user-rotation", "lock", String(rotation)])
            tile.refreshAndroidOrientation(expect: rotation)
            _ = try runADB(serial, ["shell", "am", "force-stop", "com.android.settings"])
            _ = try runADB(serial, ["shell", "am", "start", "-a", "android.settings.SETTINGS"])
            try await Task.sleep(for: .seconds(1))
            let center = try buttonCenter(settingsTree(serial))
            let deadline = Date().addingTimeInterval(24)
            repeat {
                tile.tick()
                try await Task.sleep(for: .milliseconds(100))
                tile.layoutSubtreeIfNeeded()
            } while (tile.surfW != CGFloat(width) || tile.surfH != CGFloat(height) ||
                        tile.bezel.quarterTurns != rotation) && Date() < deadline
            tile.layoutSubtreeIfNeeded()
            let rect = tile.displayView.bounds
            guard Int(tile.surfW) == width && Int(tile.surfH) == height,
                  abs(rect.width / rect.height - Double(width) / Double(height)) < 0.001,
                  tile.bezel.deviceStyle == .android,
                  tile.bezel.quarterTurns == rotation,
                  abs(tile.bezel.glassCorner / min(rect.width, rect.height) - corner) < 0.001,
                  tile.displayView.layer?.contents != nil else { throw DeviceTools.failure("Incorrect live Android geometry") }
            let source = try android.capture()
            let png = NSBitmapImageRep(cgImage: source).representation(using: .png, properties: [:])!
            try png.write(to: output.appendingPathComponent("android-\(rotation)-frame.png"))
            guard let bitmap = tile.bezel.bitmapImageRepForCachingDisplay(in: tile.bezel.bounds) else { throw DeviceTools.failure("Missing bitmap") }
            tile.bezel.cacheDisplay(in: tile.bezel.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent("android-\(rotation)-shell.png"))
            let point = tile.displayView.convert(NSPoint(x: rect.width * center.x / Double(width),
                                                        y: rect.height * (1 - center.y / Double(height))), to: nil)
            guard let marker = tile.displayView.layer?.sublayers?.first(where: { $0.name == "contact" }) else {
                throw DeviceTools.failure("Missing pointer feedback layer")
            }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { tile.mouseDown(with: event) } else { tile.mouseUp(with: event) }
                precondition(marker.isHidden == (type == .leftMouseUp))
                try await Task.sleep(for: .milliseconds(75))
            }
            let navigationDeadline = Date().addingTimeInterval(16)
            var opened = false
            repeat {
                try await Task.sleep(for: .milliseconds(400))
                let tree = try settingsTree(serial)
                opened = !(try tree.nodes(forXPath: "//node[@text='Internet' or @text='Airplane mode']")).isEmpty
            } while !opened && Date() < navigationDeadline
            guard opened else { throw DeviceTools.failure("The pointer did not open Network settings") }
            print("Android \(width) × \(height), preview \(rect.size), Settings row tap delivered at \(center)")
            if rotation == 0 {
                _ = try runADB(serial, ["shell", "input", "keyevent", "BACK"])
                try await Task.sleep(for: .milliseconds(500))
                let before = try buttonCenter(settingsTree(serial))
                let scroll = Scroll()
                scroll.point = tile.displayView.convert(CGPoint(x: rect.midX, y: rect.height * 0.25), to: nil)
                scroll.delta = -0.5
                for phase in [NSEvent.Phase.began, .changed, .ended] {
                    scroll.scrollPhase = phase
                    tile.scrollWheel(with: scroll)
                    precondition(!tile.hasLocalInput && marker.isHidden)
                }
                scroll.scrollPhase = .changed
                scroll.delta = -8
                for _ in 0..<22 {
                    tile.scrollWheel(with: scroll)
                    precondition(marker.isHidden && tile.hasLocalInput)
                    try await Task.sleep(for: .milliseconds(16))
                }
                try await Task.sleep(for: .milliseconds(500))
                let after = try settingsTree(serial)
                guard !tile.hasLocalInput, marker.isHidden,
                      !(try after.nodes(forXPath: "//node[@package='com.android.settings' and @scrollable='true']")).isEmpty,
                      (try? buttonCenter(after)) != before else {
                    throw DeviceTools.failure("Wheel did not scroll Settings cleanly")
                }
            }
        }
    }
    static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    }
}
