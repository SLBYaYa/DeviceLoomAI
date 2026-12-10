import Cocoa

@main struct IssueAnnotationSmoke {
    @MainActor static func main() throws {
        let image = CGContext(data: nil, width: 160, height: 260, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        image.setFillColor(CGColor(gray: 1, alpha: 1))
        image.fill(CGRect(x: 0, y: 0, width: 160, height: 260))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let draft = IssueAnnotation(frame: image.makeImage()!, point: CGPoint(x: 0.88, y: 0.92))
        do {
            _ = try draft.save(note: "  ", device: "iphone:test", name: "QA", root: root)
            fatalError("Empty note was saved")
        } catch {}
        let id = try draft.save(note: "按钮被截断", device: "iphone:test", name: "QA", root: root)
        let folder = root.appendingPathComponent(id)
        let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf:
            folder.appendingPathComponent("issue.json"))) as! [String: Any]
        precondition(metadata["note"] as? String == "按钮被截断")
        precondition(metadata["y"] as? Double == 0.92)
        let png = NSBitmapImageRep(data: try Data(contentsOf: folder.appendingPathComponent("annotated.png")))!
        precondition(png.pixelsWide == 160 && png.pixelsHigh == 260)
        let marker = png.colorAt(x: 140, y: 238)!.usingColorSpace(.deviceRGB)!
        precondition(marker.redComponent < 0.4 && marker.blueComponent > 0.6)
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        precondition(entries == [id])
        print("Issue annotation PNG contains its marker at the selected point")
        if ProcessInfo.processInfo.environment["SIMGRID_TEST_ISSUE_DIRECTORY"] != nil {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let frozen = image.makeImage()!
            var outcome: Result<Void, Error>?
            DispatchQueue.main.async {
                Task { @MainActor in
                    do {
                        try await testDesktop(frozen)
                        outcome = .success(())
                    } catch {
                        outcome = .failure(error)
                    }
                    app.stop(nil)
                    if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                                      timestamp: 0, windowNumber: 0, context: nil, subtype: 0,
                                                      data1: 0, data2: 0) {
                        app.postEvent(event, atStart: true)
                    }
                }
            }
            app.run()
            guard let outcome else { throw DeviceTools.failure("AppKit test ended early") }
            try outcome.get()
        }
    }

    @MainActor private static func testDesktop(_ frame: CGImage) async throws {
        let app = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 275, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        func views(_ parent: NSView) -> [NSView] { [parent] + parent.subviews.flatMap(views) }
        func editorViews() -> [NSView] { app.windows.compactMap(\.contentView).flatMap(views) }
        func test(_ name: String, _ phone: WiredIPhone? = nil, save: Bool) async throws {
            let tile = SimTile(device: nil, name: name, udid: phone?.udid ?? UUID().uuidString,
                               index: 1, wiredIPhone: phone)
            tile.surfW = CGFloat(frame.width)
            tile.surfH = CGFloat(frame.height)
            tile.displayView.layer?.contents = frame
            window.contentView = tile
            window.orderFront(nil)
            tile.layoutSubtreeIfNeeded()
            let devicePoint = CGPoint(x: tile.displayView.bounds.midX, y: tile.displayView.bounds.midY)
            let event = NSEvent.mouseEvent(with: .leftMouseDown, location: tile.displayView.convert(devicePoint, to: nil),
                                           modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            tile.toggleIssueAnnotation()
            tile.mouseDown(with: event)
            guard let field = try await waitFor({ editorViews().compactMap { $0 as? NSTextField }
                .first { $0.placeholderString == "描述这里的问题…" && $0.window?.isVisible == true } }) else {
                throw DeviceTools.failure("Annotation bubble did not open")
            }
            let buttons = field.window?.contentView.map(views)?.compactMap { $0 as? NSButton } ?? []
            if save {
                field.stringValue = name + " 的测试标注"
                field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
                guard let check = buttons.first(where: { $0.toolTip == "确认标注" }),
                      check.isEnabled else { throw DeviceTools.failure("Confirmation button did not enable") }
                check.performClick(nil)
            } else {
                guard let button = buttons.first(where: { $0.title == "取消" }) else {
                    throw DeviceTools.failure("Cancel button is missing")
                }
                button.performClick(nil)
            }
            guard try await waitFor({ tile.isAnnotatingIssue ? nil : true }) != nil else {
                throw DeviceTools.failure("Annotation mode did not end for " + name)
            }
        }
        try await test("模拟器", save: true)
        try await test("取消测试", save: false)
        try await test("USB iPhone", WiredIPhone(udid: "00008110-001C24580280401E", name: "USB iPhone"), save: true)
        IssueInbox.shared.show()
        guard let table = try await waitFor({
            editorViews().compactMap { $0 as? NSTableView }.first { $0.numberOfRows == 2 }
        }) else { throw DeviceTools.failure("Shared inbox did not load both devices") }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        precondition(editorViews().compactMap { $0 as? NSImageView }.contains {
            $0.accessibilityLabel() == "带气泡的截图" && $0.image != nil
        })
        print("Simulator and USB cards saved confirmed bubbles to one inbox; cancellation recorded nothing")
    }

    @MainActor private static func waitFor<T>(_ check: () -> T?) async throws -> T? {
        for _ in 0..<50 {
            if let value = check() { return value }
            try await Task.sleep(for: .milliseconds(40))
        }
        return nil
    }
}
