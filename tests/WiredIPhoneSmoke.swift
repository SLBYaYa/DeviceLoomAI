import AppKit

@main struct WiredIPhoneSmoke {
    @MainActor static func wait(for condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { throw DeviceTools.failure("Timed out waiting for the wired phone card") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @MainActor static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fixture = directory.appendingPathComponent("inventory.json")
        let id = "00008110-001C24580280401E"
        let devices = try WiredIPhone.connected()
        guard devices.map(\.udid) == [id] else { throw DeviceTools.failure("Only the paired wired iPhone should be listed") }
        typealias Source = WiredIPhonePreview.SourceIdentity
        let phone = devices[0]
        let exact = Source(id: "00008110001c24580280401e", name: "Older screen source")
        let named = Source(id: "AVFoundation UUID", name: "Wired QA")
        let other = Source(id: "Another UUID", name: "Wired QA")
        guard WiredIPhonePreview.sourceIndex(for: phone, in: [named, exact]) == 1,
              WiredIPhonePreview.sourceIndex(for: phone, in: [named]) == 0,
              WiredIPhonePreview.sourceIndex(for: phone, in: [named, other]) == nil,
              WiredIPhonePreview.sourceIndex(for: .init(udid: id, name: phone.name), in: [named]) == nil else {
            throw DeviceTools.failure("A preview must bind to the exact UID or a unique wired device name")
        }
        let observed = try WiredIPhone.connected(usbSerials: ["00008110001C245802804020"])
        guard Set(observed.map(\.udid)) == Set([id, "00008110-001C245802804020"]) else {
            throw DeviceTools.failure("A physically attached iPhone should appear before the CoreDevice tunnel connects")
        }
        guard observed.allSatisfy({ WiredIPhonePreview.sourceIndex(for: $0, in: [named]) == nil }) else {
            throw DeviceTools.failure("A duplicate name in the wired inventory must disable name-based capture")
        }

        _ = NSApplication.shared
        guard SGLoadFrameworks() else { throw DeviceTools.failure("Could not load CoreSimulator") }
        let workspace = Workspace(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
        let window = NSWindow(contentRect: workspace.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = workspace
        func tiles(in view: NSView) -> [SimTile] {
            if let tile = view as? SimTile { return [tile] }
            return view.subviews.flatMap { tiles(in: $0) }
        }
        try await wait { tiles(in: workspace).contains { $0.inventoryKey == "iphone:" + id } }
        guard let tile = tiles(in: workspace).first(where: { $0.inventoryKey == "iphone:" + id }) else {
            throw DeviceTools.failure("The wired iPhone card was not created")
        }
        tile.tick()
        try await wait { tile.surfW == 1 && tile.surfH == 1 && tile.displayView.layer?.contents != nil }
        let commands = try String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8)
        guard commands.contains("device capture screenshot --device " + id) else {
            throw DeviceTools.failure("Screenshot must target the selected iPhone UDID")
        }
        guard tile.menu?.items.contains(where: { $0.representedObject as? String == "screenshot" }) == true,
              tile.menu?.items.contains(where: { $0.representedObject as? String == "home" }) == false else {
            throw DeviceTools.failure("Unexpected physical-device actions")
        }
        try Data(#"{"result":{"devices":[]}}"#.utf8).write(to: fixture)
        workspace.refreshDevices()
        try await wait { !tiles(in: workspace).contains { $0.inventoryKey == "iphone:" + id } }
        print("Wired iPhone appeared, rendered a targeted PNG, and disappeared after disconnect.")
    }
}
