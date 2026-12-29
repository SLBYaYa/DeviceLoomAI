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
        let id = try draft.save(note: "按钮被截断", device: "iphone:test", name: "QA", root: root).id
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
            let preview = CGContext(data: nil, width: 1206, height: 2622, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            preview.setFillColor(CGColor(gray: 0.92, alpha: 1))
            preview.fill(CGRect(x: 0, y: 0, width: 1206, height: 2622))
            let frozen = preview.makeImage()!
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
        func menuItems(_ menu: NSMenu?) -> [NSMenuItem] {
            menu?.items.flatMap { [$0] + menuItems($0.submenu) } ?? []
        }
        func editorViews() -> [NSView] { app.windows.compactMap(\.contentView).flatMap(views) }
        func capture(_ view: NSView, as name: String) throws {
            guard let directory = ProcessInfo.processInfo.environment["SIMGRID_TEST_ISSUE_PREVIEWS"],
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let destination = URL(fileURLWithPath: directory).appendingPathComponent(name + ".png")
            try bitmap.representation(using: .png, properties: [:])?.write(to: destination)
        }
        func test(_ name: String, _ phone: WiredIPhone? = nil, save: Bool,
                  size: CGSize, corner: CGPoint, theme: NSAppearance.Name) async throws {
            let tile = SimTile(device: nil, name: name, udid: phone?.udid ?? UUID().uuidString,
                               index: 1, wiredIPhone: phone)
            tile.surfW = CGFloat(frame.width)
            tile.surfH = CGFloat(frame.height)
            tile.displayView.layer?.contents = frame
            window.appearance = NSAppearance(named: theme)
            window.setContentSize(size)
            window.contentView = tile
            window.makeKeyAndOrderFront(nil)
            tile.layoutSubtreeIfNeeded()
            let entries = menuItems(tile.menu)
            guard entries.contains(where: { $0.representedObject as? String == "hotRefresh" }) == (phone == nil) else {
                throw DeviceTools.failure("Native refresh must be in the iOS simulator menu")
            }
            let devicePoint = CGPoint(x: tile.displayView.bounds.width * corner.x, y: tile.displayView.bounds.height * corner.y)
            let event = NSEvent.mouseEvent(with: .leftMouseDown, location: tile.displayView.convert(devicePoint, to: nil),
                                           modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            let dock = views(tile).compactMap { $0 as? WorkbenchButton }
            guard let annotate = dock.first(where: { $0.accessibilityIdentifier() == "deviceAnnotateIssue" }),
                  let menuButton = dock.first(where: { $0.accessibilityIdentifier() == "deviceCardActions" }),
                  !annotate.isHidden, annotate.image === WorkbenchChrome.icon("ellipsis.bubble"),
                  annotate.accessibilityLabel() == L("标注问题") else {
                throw DeviceTools.failure("Missing annotation shortcut")
            }
            if save {
                annotate.performClick(nil)
            } else {
                guard let mark = entries.first(where: { $0.representedObject as? String == "annotateIssue" }),
                      let action = mark.action, app.sendAction(action, to: mark.target, from: mark) else {
                    throw DeviceTools.failure("The Agent menu could not activate annotation")
                }
            }
            guard tile.isAnnotatingIssue, annotate.isAccent, annotate.showsAccentBackground,
                  annotate.accessibilityLabel() == L("退出标注模式"), !menuButton.isAccent else {
                throw DeviceTools.failure("Annotation must highlight its own shortcut")
            }
            tile.mouseDown(with: event)
            guard let field = try await waitFor({ editorViews().compactMap { $0 as? NSTextView }
                .first { $0.accessibilityLabel() == L("问题说明") && $0.window?.isVisible == true } }) else {
                throw DeviceTools.failure("Annotation bubble did not open")
            }
            guard field.window === window,
                  tile.bounds.contains(tile.convert(field.bounds, from: field)) else {
                throw DeviceTools.failure("The annotation editor extends outside the device card")
            }
            let buttons = field.window?.contentView.map(views)?.compactMap { $0 as? NSButton } ?? []
            if save {
                guard let check = buttons.first(where: { $0.toolTip == L("确认标注") }),
                      !check.isEnabled else { throw DeviceTools.failure("Empty annotation can be saved") }
                field.string = String(repeating: "测", count: 121)
                field.didChangeText()
                guard !check.isEnabled else { throw DeviceTools.failure("Overlong annotation can be saved") }
                field.string = name + " 的测试标注\n保存后可在问题清单查看。"
                field.didChangeText()
                guard check.isEnabled else { throw DeviceTools.failure("Confirmation button did not enable") }
                if theme == .aqua { try capture(tile, as: "annotation-light") }
                else { try capture(tile, as: "annotation-dark") }
                check.performClick(nil)
            } else {
                guard let button = buttons.first(where: { $0.title == L("取消") }) else {
                    throw DeviceTools.failure("Cancel button is missing")
                }
                button.performClick(nil)
            }
            guard try await waitFor({ tile.isAnnotatingIssue ? nil : true }) != nil,
                  !annotate.isAccent, !annotate.showsAccentBackground,
                  annotate.accessibilityLabel() == L("标注问题") else {
                throw DeviceTools.failure("Annotation mode did not end for " + name)
            }
            if save {
                func hasReceipt(_ layer: CALayer) -> Bool {
                    if let text = (layer as? CATextLayer)?.string as? String, text.contains(phone == nil ? "#1" : "#2") {
                        return true
                    }
                    return layer.sublayers?.contains(where: hasReceipt) == true
                }
                guard let layer = tile.layer, hasReceipt(layer) else {
                    throw DeviceTools.failure("Missing saved issue number on the device")
                }
            }
        }
        try await test("模拟器", save: true, size: CGSize(width: 290, height: 490),
                       corner: CGPoint(x: 0.92, y: 0.53), theme: .aqua)
        try await test("取消测试", save: false, size: CGSize(width: 170, height: 295),
                       corner: CGPoint(x: 0.06, y: 0.92), theme: .darkAqua)
        try await test("USB iPhone", WiredIPhone(udid: "00008110-001C24580280401E", name: "USB iPhone"),
                       save: true, size: CGSize(width: 220, height: 450),
                       corner: CGPoint(x: 0.08, y: 0.08), theme: .darkAqua)
        let workspace = Workspace(frame: NSRect(x: 0, y: 0, width: 1400, height: 550),
                                  preferences: .standard, supportsIOS: false)
        window.contentView = workspace
        let buttons = views(workspace).compactMap { $0 as? WorkbenchButton }
        guard let dashboard = buttons.first(where: { $0.title == L("运行台") }),
              let issues = buttons.first(where: { $0.title == L("问题列表") }),
              let group = dashboard.superview as? NSStackView, issues.superview === group,
              group.arrangedSubviews.last === issues, group.arrangedSubviews.dropLast().last === dashboard,
              issues.image != nil, issues.accessibilityLabel() == L("问题列表") else {
            throw DeviceTools.failure("The issue list must follow Dashboard in the main toolbar group")
        }
        let fullWidth: CGFloat = AppLanguage.current == .english ? 1280 : 1100
        for width: CGFloat in [1400, 1000, 680, fullWidth - 1, fullWidth, 1400] {
            window.setContentSize(NSSize(width: width, height: 550))
            window.center()
            workspace.layoutSubtreeIfNeeded()
            let rect = workspace.convert(issues.bounds, from: issues)
            guard workspace.bounds.contains(rect), rect.width >= 34,
                  issues.imagePosition == (width >= fullWidth ? .imageLeading : .imageOnly),
                  issues.frame.minX >= dashboard.frame.maxX else {
                throw DeviceTools.failure("Clipped or misplaced issue list at width \(width)")
            }
            guard let mainTools = group.superview, let toolbar = mainTools.superview as? NSStackView,
                  toolbar.arrangedSubviews.dropLast().allSatisfy({ $0.isHidden || $0.frame.maxX <= toolbar.bounds.maxX }) else {
                throw DeviceTools.failure("The toolbar overflows at \(width)")
            }
            try capture(mainTools, as: "toolbar-\(Int(width))")
        }
        issues.performClick(nil)
        guard let table = try await waitFor({
            editorViews().compactMap { $0 as? NSTableView }.first { $0.numberOfRows == 2 }
        }) else { throw DeviceTools.failure("Shared inbox did not load both devices") }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        guard let preview = editorViews().compactMap({ $0 as? NSImageView }).first(where: {
            $0.accessibilityLabel() == L("带气泡的截图") && $0.image != nil
        }), let inbox = table.window, let content = inbox.contentView else {
            throw DeviceTools.failure("The inbox image could not be loaded")
        }
        inbox.setContentSize(NSSize(width: 700, height: 380))
        content.layoutSubtreeIfNeeded()
        let rendered = content.convert(preview.bounds, from: preview)
        guard content.bounds.contains(rendered), rendered.width >= 100, rendered.height >= 180 else {
            throw DeviceTools.failure("The loaded preview is clipped: frame \(rendered), window \(content.bounds)")
        }
        guard let thumbnail = views(content).compactMap({ $0 as? NSButton }).first(where: {
            $0.accessibilityLabel() == L("预览标注截图")
        }) else { throw DeviceTools.failure("The screenshot thumbnail has no preview action") }
        thumbnail.performClick(nil)
        guard app.windows.contains(where: { $0.isVisible && $0.title.hasPrefix("#") && $0.title.hasSuffix(L("标注截图")) }) else {
            throw DeviceTools.failure("The thumbnail did not open the full-size preview")
        }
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
