import AppKit
import CoreMedia
import CoreVideo
import ImageIO

@main struct WiredIPhoneSmoke {
    static func checkFrameOrientation() throws {
        var buffer: CVPixelBuffer?
        var format: CMVideoFormatDescription?
        var sample: CMSampleBuffer?
        var time = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        guard CVPixelBufferCreate(nil, 8, 16, kCVPixelFormatType_32BGRA, nil, &buffer) == 0, let buffer,
              CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format) == 0,
              let format, CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
                  formatDescription: format, sampleTiming: &time, sampleBufferOut: &sample) == 0, let sample else {
            throw DeviceTools.failure("Cannot create USB preview sample")
        }
        func turns() -> Int { WiredIPhonePreview.Frame(buffer, sample: sample).turns }
        guard turns() == 0 else { throw DeviceTools.failure("Untagged video should use its native orientation") }
        CVBufferSetAttachment(buffer, kCGImagePropertyOrientation, 6 as NSNumber, .shouldPropagate)
        guard turns() == 1 else { throw DeviceTools.failure("Missing pixel buffer orientation") }
        for (tag, expected) in [(8, 3), (3, 2), (1, 0)] {
            CMSetAttachment(sample, key: kCGImagePropertyOrientation, value: tag as NSNumber, attachmentMode: kCMAttachmentMode_ShouldPropagate)
            guard turns() == expected else { throw DeviceTools.failure("Sample orientation must override the pixel buffer") }
        }
    }

    @MainActor static func wait(for condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { throw DeviceTools.failure("Timed out waiting for the wired phone card") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @MainActor static func main() async throws {
        try checkFrameOrientation()
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fixture = directory.appendingPathComponent("inventory.json")
        let id = "00008110-001C24580280401E"
        let secondID = "00008110-001C245802804021"
        let firstKey = "iphone:" + id
        let secondKey = "iphone:" + secondID
        let preferenceDomain = "run.local.deviceloom.wired-\(UUID())"
        let preferences = UserDefaults(suiteName: preferenceDomain)!
        defer { preferences.removePersistentDomain(forName: preferenceDomain) }
        preferences.set([firstKey, secondKey], forKey: "workspace.deviceOrder")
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
        let workspace = Workspace(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), preferences: preferences)
        let window = NSWindow(contentRect: workspace.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = workspace
        func tiles(in view: NSView) -> [SimTile] {
            if let tile = view as? SimTile { return [tile] }
            return view.subviews.flatMap { tiles(in: $0) }
        }
        try await wait { tiles(in: workspace).contains { $0.inventoryKey == firstKey } }
        guard let tile = tiles(in: workspace).first(where: { $0.inventoryKey == firstKey }) else {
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
        func button(_ identifier: String, in view: NSView) -> NSButton? {
            if let candidate = view as? NSButton, candidate.accessibilityIdentifier() == identifier { return candidate }
            return view.subviews.lazy.compactMap { button(identifier, in: $0) }.first
        }
        guard let eye = button("devicePreviewVisibility", in: tile) else { throw DeviceTools.failure("Missing preview toggle") }
        workspace.layoutSubtreeIfNeeded()
        tile.layoutSubtreeIfNeeded()
        let originalFrame = tile.frame
        let originalBezel = tile.bezel.frame
        let originalEye = tile.convert(eye.bounds, from: eye)
        eye.performClick(nil)
        workspace.layoutSubtreeIfNeeded()
        guard tile.isPreviewHidden, !tile.bezel.isHidden, tile.displayView.layer?.contents == nil,
              eye.title.isEmpty, eye.imagePosition == .imageOnly, eye.toolTip == L("恢复画面"),
              tile.frame == originalFrame, tile.bezel.frame == originalBezel,
              tile.convert(eye.bounds, from: eye) == originalEye else {
            throw DeviceTools.failure("Pausing must black out the screen and leave the card and eye button in place. Frames \([originalFrame, originalBezel, originalEye]) became \([tile.frame, tile.bezel.frame, tile.convert(eye.bounds, from: eye)]). Paused \(tile.isPreviewHidden), bezel hidden \(tile.bezel.isHidden), eye title '\(eye.title)', image position \(eye.imagePosition.rawValue), tooltip \(eye.toolTip ?? "")")
        }
        let beforeTick = try Data(contentsOf: directory.appendingPathComponent("calls"))
        tile.tick()
        try await Task.sleep(for: .milliseconds(120))
        let afterTick = try Data(contentsOf: directory.appendingPathComponent("calls"))
        guard beforeTick == afterTick, tile.displayView.layer?.contents == nil else {
            throw DeviceTools.failure("A hidden iPhone card still requested a preview frame")
        }
        eye.performClick(nil)
        tile.tick()
        try await wait { !tile.isPreviewHidden && !tile.bezel.isHidden && tile.displayView.layer?.contents != nil }

        let simulator = SimTile(device: nil, name: "Shortcut QA", udid: UUID().uuidString, index: 1)
        simulator.frame = NSRect(x: 0, y: 0, width: 302, height: 660)
        simulator.layoutSubtreeIfNeeded()
        let mediaActions = simulator.menu?.items.compactMap { $0.representedObject as? String } ?? []
        guard mediaActions.contains("record"), mediaActions.contains("screenshot"),
              button("deviceRecording", in: simulator) == nil, button("deviceScreenshot", in: simulator) == nil else {
            throw DeviceTools.failure("Recording and screenshot actions must stay in the simulator menu")
        }
        for card in [tile, simulator] {
            guard let preview = button("devicePreviewVisibility", in: card),
                  let annotate = button("deviceAnnotateIssue", in: card),
                  let menu = button("deviceCardActions", in: card),
                  preview.frame.maxX <= annotate.frame.minX, annotate.frame.maxX <= menu.frame.minX else {
                throw DeviceTools.failure("The annotation shortcut must sit between preview and menu")
            }
        }

        func writeInventory(_ ids: [String]) throws {
            let rows = ids.map { udid in
                ["hardwareProperties": ["platform": "iOS", "reality": "physical", "udid": udid],
                 "connectionProperties": ["transportType": "wired", "tunnelState": "connected", "pairingState": "paired"],
                 "deviceProperties": ["name": udid == id ? "Wired QA A" : "Wired QA B"]]
            }
            try JSONSerialization.data(withJSONObject: ["result": ["devices": rows]]).write(to: fixture)
        }
        try writeInventory([id, secondID])
        workspace.refreshDevices()
        try await wait { tiles(in: workspace).contains { $0.inventoryKey == secondKey } }
        workspace.layoutSubtreeIfNeeded()
        guard let first = tiles(in: workspace).first(where: { $0.inventoryKey == firstKey }),
              let second = tiles(in: workspace).first(where: { $0.inventoryKey == secondKey }),
              let grid = first.superview as? DeviceGridView,
              grid.drop(first, at: CGPoint(x: second.frame.maxX - 3, y: second.frame.midY + 3)),
              first.indexLabel.stringValue == "2", second.indexLabel.stringValue == "1",
              preferences.stringArray(forKey: "workspace.deviceOrder")?.prefix(2) == [secondKey, firstKey] else {
            throw DeviceTools.failure("Dragging a card after its neighbour must persist the new order")
        }
        guard let firstEye = button("devicePreviewVisibility", in: first) else { throw DeviceTools.failure("Missing preview toggle") }
        firstEye.performClick(nil)
        try writeInventory([secondID])
        workspace.refreshDevices()
        try await wait { !tiles(in: workspace).contains { $0.inventoryKey == firstKey } }
        try writeInventory([id, secondID])
        workspace.refreshDevices()
        try await wait {
            tiles(in: workspace).contains { $0.inventoryKey == firstKey && $0.isPreviewHidden && $0.indexLabel.stringValue == "2" }
        }
        try Data(#"{"result":{"devices":[]}}"#.utf8).write(to: fixture)
        workspace.refreshDevices()
        try await wait { !tiles(in: workspace).contains { $0.inventoryKey == "iphone:" + id } }
        print("Preview hide stops capture, the eye restores it, and annotation is available in both toolbars.")
        print("Card drops update the order, and the card reconnects with its saved position and preview state.")
    }
}
