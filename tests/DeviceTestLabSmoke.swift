import AppKit

@main struct DeviceTestLabSmoke {
    static func check(_ value: Bool, _ message: String) throws {
        if !value { throw DeviceTools.failure(message) }
    }

    @MainActor static func offline() throws {
        _ = NSApplication.shared
        let gesture = LabGesture(from: CGPoint(x: 0.2, y: 0.75), to: CGPoint(x: 0.7, y: 0.12), duration: 0.4, dragged: true)
        for turns in 0...3 {
            let mapped = gesture.rotated(by: turns).rotated(by: -turns)
            try check(abs(mapped.from.x - gesture.from.x) < 0.001 && abs(mapped.to.y - gesture.to.y) < 0.001, "rotation")
        }
        let steps = try LabStep.parse("点击 Settings\nwait 0.5\nexpect General\nswipe up\nhome\ninspect")
        try check(steps.count == 6 && steps[0] == .tap("Settings"), "parse")
        for bad in ["", "wait inf", "wait -1", "wait 50", "tap", "type 123", "open url", "swipe sideways", "inspect\nunknown"] {
            try check((try? LabStep.parse(bad)) == nil, "invalid step " + bad)
        }
        let zh = try LabStep.localPlan("先合上，再半开，然后展开")
        try check(zh == "closed\ninspect\nhalf-open\ninspect\nopen\ninspect", "Chinese plan")
        try check(try LabStep.localPlan("fold, half open, unfold") == zh, "English plan")
        try check((try? LabStep.localPlan("swipe up, do something else")) == nil, "partial offline plan")
        let variants = LabStep.screens(foldable: true, postures: true, rotate: true)
        try check(variants.filter { $0 == .inspect }.count == 6 && variants.contains(.geometry("half-open")), "six variants")
        try check(LabStep.screens(foldable: false, postures: true, rotate: false) == [.inspect], "ordinary phone")
        let cover = AndroidDevice.Viewport(size: CGSize(width: 1080, height: 2424), rotation: 0,
                                           matchesPhysicalDisplay: true, displayID: "cover")
        let inner = AndroidDevice.Viewport(size: CGSize(width: 2152, height: 2076), rotation: 1,
                                           matchesPhysicalDisplay: true, displayID: "inner")
        let opening = SimTile.AndroidTransition(turns: nil, cover: false, started: 0)
        let closing = SimTile.AndroidTransition(turns: nil, cover: true, started: 0)
        let rotating = SimTile.AndroidTransition(turns: 1, cover: nil, started: 0)
        try check(!opening.accepts(nil) && !opening.accepts(cover) && opening.accepts(inner), "stale cover during unfold")
        try check(!closing.accepts(inner) && closing.accepts(cover), "stale inner screen during fold")
        try check(!rotating.accepts(cover) && rotating.accepts(inner), "stale rotation")
        let boxes = [ScreenInspector.TextBox(text: "Test…", rect: CGRect(x: 0, y: 0.1, width: 0.3, height: 0.1)),
                     ScreenInspector.TextBox(text: "Test…", rect: CGRect(x: 0.05, y: 0.1, width: 0.3, height: 0.1))]
        try check(ScreenInspector.review(boxes).count == 4, "edge, two truncations, overlap")
        let ctx = CGContext(data: nil, width: 1000, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 1000, height: 600))
        let blank = try ScreenInspector.inspect(ctx.makeImage()!)
        try check(!blank.findings.isEmpty, "blank frame")
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("Settings" as NSString).draw(at: CGPoint(x: 250, y: 350), withAttributes: [.font: NSFont.systemFont(ofSize: 70), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let text = try ScreenInspector.inspect(ctx.makeImage()!)
        try check(try text.locate("Settings", exact: true) != nil, "Vision text recognition")
        let ambiguous = ScreenInspector.Frame(image: blank.image, boxes: boxes, findings: [])
        try check((try? ambiguous.locate("Test…", exact: true)) == nil, "do not tap ambiguous matches")
        let folder = try LabReport.directory(under: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let row = LabRecord(iteration: 1, step: 1, action: "expect <script>", started: Date(), screenshot: "test.jpg",
                            findings: ScreenInspector.review(boxes), failure: "<test & fail>")
        let result = LabResult(id: "sim", name: "<script>", records: [row])
        let report = LabReport(mode: "Test", started: Date(), results: [result])
        try text.save(to: folder.appendingPathComponent("test.jpg"))
        let html = try String(contentsOf: report.save(in: folder), encoding: .utf8)
        try check(!html.contains("<script>") && html.contains("&lt;script&gt;") && html.contains("test.jpg"), "escape report")
        let duo = SimTile(device: nil, name: "Duo", udid: "Duo", index: 1, foldable: true)
        let phone = SimTile(device: nil, name: "Phone", udid: "Phone", index: 2)
        func hingeBar(_ tile: SimTile) -> FoldPostureBar? {
            tile.subviews.compactMap { $0 as? NSStackView }.first?.arrangedSubviews
                .compactMap { $0 as? FoldPostureBar }.first
        }
        let android = AndroidDevice(serial: "test-fold", name: ManagedAndroid.Profile.fold.avdName)
        let fold = SimTile(device: nil, name: "Pixel 9 Pro Fold", udid: android.serial, index: 3, android: android)
        try check(hingeBar(phone) == nil, "ordinary phone must not show fold controls")
        for tile in [duo, fold] {
            guard let bar = hingeBar(tile) else { throw DeviceTools.failure("Missing hinge controls") }
            let icons = bar.subviews.compactMap { $0 as? WorkbenchButton }
            try check(icons.count == 3 && icons.allSatisfy { $0.title.isEmpty && $0.image?.size == WorkbenchChrome.iconBox },
                      "expected three posture icons")
            try check(icons.compactMap(\.toolTip) == LabHinge.titles && icons.compactMap { $0.accessibilityLabel() } == LabHinge.titles,
                      "posture labels")
            tile.allowsReordering = true
            tile.showPerformance("CPU 9% · 180 MiB")
            for width in [158, 280, 460, 900, 158] {
                tile.frame = NSRect(x: 0, y: 0, width: width, height: 710)
                tile.layoutSubtreeIfNeeded()
                let frame = tile.convert(bar.bounds, from: bar)
                try check(tile.bounds.contains(frame) && !bar.isHidden && icons.allSatisfy {
                    bar.bounds.contains($0.frame) && $0.frame.width >= 24
                }, "hinge control outside card \(frame) width \(width)")
            }
            var actions: [String] = []
            let original = bar.onSelect
            bar.onSelect = { actions.append($0) }
            for button in icons { button.performClick(nil) }
            bar.onSelect = original
            try check(actions == LabHinge.keys, "wrong action order")
            tile.updateFoldPose("half-open", angle: 130)
            try check(icons[1].isAccent, "wrong posture")
            try check(tile.beginGeometryAction(posture: "open") && icons.allSatisfy { !$0.isEnabled } &&
                      icons[2].isAccent && !tile.beginGeometryAction(), "pending posture or double action")
            tile.endGeometryAction()
            try check(icons.allSatisfy(\.isEnabled) && icons[1].isAccent && !icons[2].isAccent, "failed change must roll back")
            try check(tile.beginGeometryAction(posture: "closed"), "could not change again")
            tile.updateFoldPose("closed", angle: 0)
            tile.endGeometryAction()
            try check(icons[0].isAccent && !icons[1].isAccent, "confirmed posture")
        }
        let lab = DeviceTestLab()
        lab.update([duo, phone])
        lab.selected = ["Duo", "Phone"]
        lab.source = "Duo"
        lab.startSync()
        try check(lab.syncing && duo.onLabInput != nil && phone.onLabInput == nil && !lab.keyboard, "only master may send")
        lab.update([phone])
        try check(!lab.syncing && duo.onLabInput == nil, "disconnect disarms sync")
        print("Verified planning, coordinate mapping, OCR, findings, local reports and sync disconnect.")
    }

    @MainActor static func live(_ id: String, serial: String, folder: URL) async throws {
        guard SGLoadFrameworks(), let records = SGFetchBooted() as? [[String: Any]],
              let record = records.first(where: { $0["udid"] as? String == id }),
              let name = record["name"] as? String, name.hasPrefix("SimGrid Fold QA "),
              record["foldable"] as? Bool == true, let device = record["dev"],
              let android = try AndroidDevice.connected().first(where: { $0.serial == serial }),
              android.name == ManagedAndroid.Profile.fold.avdName,
              ProcessInfo.processInfo.environment["DEVICELOOM_ANDROID_ROOT"]?.contains("/build/qa041/") == true
        else { throw DeviceTools.failure("Use the isolated QA Duo and QA fold emulator") }
        let duo = SimTile(device: device as AnyObject, name: name, udid: id, index: 1, foldable: true)
        let fold = SimTile(device: nil, name: android.name, udid: serial, index: 2, android: android)
        let tiles = [duo, fold]
        let lab = DeviceTestLab()
        lab.update(tiles)
        lab.show()
        let ticker = Task {
            while !Task.isCancelled {
                tiles.forEach { $0.tick() }
                try await Task.sleep(for: .milliseconds(110))
            }
        }
        defer { ticker.cancel() }
        try await Task.sleep(for: .seconds(2))
        lab.source = id
        lab.startSync()
        try check(lab.syncing, "sync armed")
        duo.invokeDeviceShortcut("home")
        for _ in 0..<80 where lab.status[fold.inventoryKey] != L("已同步") { try await Task.sleep(for: .milliseconds(100)) }
        try check(lab.status[fold.inventoryKey] == L("已同步"), "sync home: " + lab.message)
        lab.stopSync()
        _ = try DeviceTools.run("adb", ["-s", serial, "shell", "am", "start", "-a", "android.settings.SETTINGS"])
        try await Task.sleep(for: .seconds(1))
        let initial = try tiles.map { try LabHinge.read($0.labDevice) }
        lab.start(root: folder)
        while lab.running { try await Task.sleep(for: .milliseconds(200)) }
        try check(lab.report != nil && lab.failed.isEmpty, "inspection " + lab.message)
        try check(try tiles.map { try LabHinge.read($0.labDevice) } == initial, "restore pose")
        let shots = try FileManager.default.contentsOfDirectory(at: lab.report!.deletingLastPathComponent(), includingPropertiesForKeys: nil).filter { $0.pathExtension == "jpg" }
        try check(shots.count == 6, "missing screenshots")
        for url in shots {
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
            let frame = try ScreenInspector.inspect(CGImageSourceCreateImageAtIndex(source, 0, nil)!)
            try check(!frame.isUniform, "blank evidence " + url.lastPathComponent)
        }
        print("Inspected three postures on both devices and restored \(initial)")
        lab.mode = .auto
        lab.script = "half-open\nwait 10"
        lab.start(root: folder)
        func bothWaiting() -> Bool {
            tiles.allSatisfy { lab.status[$0.inventoryKey]?.hasPrefix("2/2") == true }
        }
        for _ in 0..<120 where lab.running && !bothWaiting() {
            try await Task.sleep(for: .milliseconds(150))
        }
        let reachedWait = bothWaiting()
        lab.cancel()
        while lab.running { try await Task.sleep(for: .milliseconds(180)) }
        try check(reachedWait, "both devices must reach half open before cancellation")
        try check(try tiles.map { try LabHinge.read($0.labDevice) } == initial, "restore after cancellation")
        print("Verified cancel and restore")
        lab.selected = [fold.inventoryKey]
        lab.mode = .inspector
        lab.postures = false
        lab.rotate = true
        lab.start(root: folder)
        while lab.running { try await Task.sleep(for: .milliseconds(200)) }
        try check(lab.report != nil && lab.failed.isEmpty, "Android rotation " + lab.message)
        lab.selected = Set(tiles.map(\.inventoryKey))
        lab.mode = .auto
        lab.script = "inspect\nswipe up\nwait 1\nexpect labMissingText61904"
        lab.start(root: folder)
        while lab.running { try await Task.sleep(for: .milliseconds(200)) }
        try check(lab.failed.count == 2 && lab.report != nil, "missing text evidence")
        let html = try String(contentsOf: lab.report!, encoding: .utf8)
        let expectedFailure = L("未找到屏幕文本") + " · labMissingText61904"
        try check(html.components(separatedBy: expectedFailure).count == 5, "both failed assertions need a step and screenshot")
        try check(html.contains("labMissingText61904") && html.contains("performance-0.html") && html.contains("performance-1.html"), "evidence and performance")
        lab.script = "home\nwait 0.8\ninspect"
        lab.start(root: folder)
        while lab.running { try await Task.sleep(for: .milliseconds(200)) }
        try check(lab.failed.isEmpty && lab.report != nil, "smoke " + lab.message)
        print("Verified multi-device execution and failure reporting")
    }

    static func main() async {
        do {
            try offline()
            let args = CommandLine.arguments
            if args.count == 4 { try await live(args[1], serial: args[2], folder: URL(fileURLWithPath: args[3])) }
        } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    }
}
