import AppKit
import IOSurface

@main struct DeviceCanvasLayoutSmoke {
    static func checkOrientation() throws {
        let tile = SimTile(device: nil, name: "Rotation QA", udid: UUID().uuidString, index: 1)
        let id = UUID().uuidString
        func panel(_ orientation: String) -> SimTile.Panel {
            SimTile.Panel(nativeSize: [2007, 2853], displayId: 3, primary: false,
                          currentOrientation: orientation, backlightState: "activeOn", uniqueId: id)
        }
        tile.refreshSimulatorOrientation(panel("rot90"))
        tile.togglePreviewRotation()
        tile.showPanel(panel("rot90"))
        guard tile.labTurns == 2 else { throw DeviceTools.failure("Stable panel lost its manual preview rotation") }
        tile.showPanel(panel("rot270"))
        guard tile.labTurns == 3, !tile.hasPreviewRotation else {
            throw DeviceTools.failure("Opposite landscape must reset preview rotation even at the same size")
        }
        tile.togglePreviewRotation()
        tile.refreshSimulatorOrientation(nil)
        tile.showPanel(panel("unknown"))
        guard tile.labTurns == 3 else { throw DeviceTools.failure("Missing orientation changed the last lit panel") }
        tile.refreshSimulatorOrientation(panel("rot270"))
        tile.showPanel(panel("rot90"))
        guard tile.labTurns == 1 else { throw DeviceTools.failure("Delayed sensor response left the screen inverted") }

        // iPadOS 17.2 and 26.5 report an orientation and size, but no display UUID.
        let ipad = SimTile(device: nil, name: "Tablet QA", udid: UUID().uuidString, index: 2, isPad: true)
        ipad.surfW = 1668
        ipad.surfH = 2388
        for (rotation, expected) in [("rot270", 3), ("rot0", 0), ("rot90", 1), ("rot180", 2)] {
            let snapshot = Data("""
            {"displays":[{"nativeSize":[1668,2388],"displayId":1,"primary":true,
                          "backlightState":"unknown","currentOrientation":"\(rotation)"}]}
            """.utf8)
            guard let screen = try SimTile.activePanel(in: snapshot, foldable: false),
                  try SimTile.activePanel(in: snapshot, foldable: true) == nil else {
                throw DeviceTools.failure("An unlit or unknown Duo panel must not be selected")
            }
            let point = CGPoint(x: 0.25, y: 0.75)
            guard let preview = screen.screen(foldable: false), preview.turns == expected,
                  preview.native(point.x, point.y) == LabGesture.rotate(point, by: -expected),
                  screen.screen(foldable: true) == nil else {
                throw DeviceTools.failure("Shared and local touch coordinates disagree on \(rotation)")
            }
            ipad.refreshSimulatorOrientation(screen)
            guard ipad.labTurns == expected, ipad.activeDisplayID == 1,
                  ipad.isDeviceLandscape == (expected % 2 != 0) else {
                throw DeviceTools.failure("A single iPad display without a UUID ignored \(rotation)")
            }
        }
        ipad.showPanel(SimTile.Panel(nativeSize: [0, 0], displayId: 1, primary: true,
                                     currentOrientation: "rot0", backlightState: "unknown", uniqueId: nil))
        guard ipad.labTurns == 2 else { throw DeviceTools.failure("Invalid screen size changed the rotation") }

        let switching = Data("""
        {"displays":[
          {"nativeSize":[1398,2034],"displayId":1,"primary":true,"currentOrientation":"rot0","backlightState":"activeOn"},
          {"nativeSize":[2007,2853],"displayId":3,"primary":false,"currentOrientation":"rot270","backlightState":"activeDimmed"}
        ]}
        """.utf8)
        guard try SimTile.activePanel(in: switching, foldable: true) == nil,
              try SimTile.activePanel(in: switching, foldable: true, pose: "closed")?.displayId == 1,
              try SimTile.activePanel(in: switching, foldable: true, pose: "open")?.displayId == 3 else {
            throw DeviceTools.failure("Do not guess which panel to rotate while both displays are lit")
        }
    }

    static func checkTabletCorners() throws {
        // Use a custom device name and the 11-inch iPad Pro framebuffer proportions.
        let tile = SimTile(device: nil, name: "Layout QA", udid: UUID().uuidString, index: 1)
        guard let screen = IOSurface(properties: [.width: 834, .height: 1210, .bytesPerElement: 4]) else {
            throw DeviceTools.failure("Cannot create tablet framebuffer")
        }
        tile.setSurfaceAspect(screen)
        for turns in 0..<4 {
            tile.showDeviceOrientation(turns: turns)
            for width: CGFloat in [260, 830, 1100] {
                tile.frame.size = CGSize(width: width, height: 760)
                tile.layoutSubtreeIfNeeded()
                let glass = tile.displayView.bounds
                let unit = min(glass.width, glass.height) / 834
                let expected = turns.isMultiple(of: 2) ? 834.0 / 1210 : 1210.0 / 834
                guard tile.bezel.deviceStyle == .ipad, tile.cardPreview.span == 2,
                      abs(glass.width / glass.height - expected) < 0.001 else {
                    throw DeviceTools.failure("The tablet must keep two columns and the native screen ratio")
                }
                let frame = tile.bezel.bounds
                let power = [CGPoint(x: frame.width * 0.87, y: frame.maxY - 1),
                             CGPoint(x: frame.maxX - 1, y: frame.height * 0.13),
                             CGPoint(x: frame.width * 0.13, y: 1),
                             CGPoint(x: 1, y: frame.height * 0.87)]
                guard tile.bezel.control(at: power[turns]) == .power else {
                    throw DeviceTools.failure("Tablet power key did not rotate with the bezel")
                }
                // The clock and battery sit near the top. The first app controls
                // can be even closer to the sides. Test every corner after rotation.
                for (x, y) in [(16, 8), (8, 32)] {
                    for dx in [CGFloat(x) * unit, glass.width - CGFloat(x) * unit] {
                        for dy in [CGFloat(y) * unit, glass.height - CGFloat(y) * unit] {
                            guard tile.bezel.containsGlass(CGPoint(x: dx, y: dy)) else {
                                throw DeviceTools.failure("iPad bezel clipped a status or toolbar control at turn \(turns), width \(width)")
                            }
                        }
                    }
                }
            }
        }
    }

    static func main() throws {
        _ = NSApplication.shared
        try checkOrientation()
        try checkTabletCorners()
        let previews = zip([0.46, 0.46, 0.69, 0.56] as [CGFloat],
                           [BezelView.DeviceStyle.iphone, .iphone, .duoCover, .android]).map {
            DeviceCanvasLayout.Preview(aspect: $0.0, style: $0.1)
        }
        let spacious = CGSize(width: 1340, height: 780)
        let inspectorOpen = CGSize(width: 620, height: 580)
        for viewport in [spacious, inspectorOpen] {
            let layout = DeviceCanvasLayout.arrange(in: viewport, previews: previews, zoom: nil)
            let visible = CGRect(origin: .zero, size: viewport)
            guard layout.frames.count == previews.count, layout.frames.allSatisfy(visible.contains) else {
                throw DeviceTools.failure("Fit All must keep the four previews in view at \(viewport)")
            }
        }

        let compact = DeviceCanvasLayout.arrange(in: spacious, previews: previews, zoom: 0.65)
        let large = DeviceCanvasLayout.arrange(in: spacious, previews: previews, zoom: 1.4)
        guard compact.cardWidth < large.cardWidth, large.height > compact.height else {
            throw DeviceTools.failure("Zoom must resize previews and reflow the canvas")
        }

        var mixedPreviews = previews
        mixedPreviews[2] = DeviceCanvasLayout.Preview(aspect: 1.4, style: .duoInner)
        let mixed = DeviceCanvasLayout.arrange(in: inspectorOpen, previews: mixedPreviews, zoom: nil)
        guard mixed.frames.allSatisfy(CGRect(origin: .zero, size: inspectorOpen).contains) else {
            throw DeviceTools.failure("Fit All must respect different device shapes")
        }
        typealias Preview = DeviceCanvasLayout.Preview
        let phone = previews[0]
        let cover = Preview(aspect: 1080.0 / 2424, style: .android)
        let inner = Preview(aspect: 2076.0 / 2152, style: .android)
        let duoInner = Preview(aspect: 1.4, style: .duoInner)
        let tablet = Preview(aspect: 1.6, style: .android)
        let pad = SimTile(device: nil, name: "Large QA", udid: UUID().uuidString, index: 3, isPad: true).cardPreview
        guard pad.style == .ipad, pad.span == 2 else {
            throw DeviceTools.failure("A renamed iPad must have its own frame before its first video frame")
        }
        let rotatedPhone = Preview(aspect: 2.12, style: .iphone, turns: 1)
        guard [phone, cover, previews[2], rotatedPhone].allSatisfy({ $0.span == 1 }),
              [inner, duoInner, tablet, pad, Preview(aspect: 1 / 1.6, style: .android, turns: 1)]
                .allSatisfy({ $0.span == 2 }) else {
            throw DeviceTools.failure("Only tablets and unfolded screens should take two columns")
        }
        let threeAcross = CGSize(width: 1380, height: 850)
        let lineup = [phone, phone, phone, cover, tablet]
        let gallery = DeviceCanvasLayout.arrange(in: threeAcross, previews: lineup, zoom: 1.4)
        let single = gallery.cardWidth
        let gap = DeviceCanvasLayout.gap
        guard gallery.columns == 3, gallery.frames[3].width == single,
              gallery.frames[4].width == 2 * single + gap,
              gallery.frames[3].minY == gallery.frames[4].minY,
              gallery.frames[0].minX == gallery.frames[3].minX,
              gallery.frames[2].maxX == gallery.frames[4].maxX else {
            throw DeviceTools.failure("A folded phone and a tablet must fill the same row as three phones")
        }
        let wideDevices = [phone, inner, duoInner, tablet, pad, cover]
        for width in [295.0, 460, 780, 1380, 1920] {
            let viewport = CGSize(width: width, height: 920)
            for zoom in [nil, 0.7, 1.25, 1.8] as [CGFloat?] {
                let result = DeviceCanvasLayout.arrange(in: viewport, previews: wideDevices, zoom: zoom)
                for (index, frame) in result.frames.enumerated() {
                    let expected = min(width - 2 * gap, wideDevices[index].span == 2 ? 2 * result.cardWidth + gap : result.cardWidth)
                    guard frame.width == expected, frame.minX >= 0, frame.maxX <= width,
                          result.frames.prefix(index).allSatisfy({ !$0.intersects(frame) }),
                          zoom != nil || frame.maxY <= viewport.height else {
                        throw DeviceTools.failure("A mixed-width preview clipped or overlapped at width \(width)")
                    }
                }
            }
        }
        let portraitTablet = AndroidDevice.Viewport(size: CGSize(width: 1600, height: 2560), rotation: 1,
                                              matchesPhysicalDisplay: true, displayID: nil)
        guard portraitTablet.naturallyLandscape == true else {
            throw DeviceTools.failure("Rotated Pixel Tablet lost its landscape-native orientation")
        }
        let tile = SimTile(device: nil, name: "Layout Test", udid: UUID().uuidString, index: 1)
        tile.frame = NSRect(x: 0, y: 0, width: 302, height: 750)
        guard let screen = IOSurface(properties: [.width: 390, .height: 844, .bytesPerElement: 4]) else {
            throw DeviceTools.failure("Cannot create layout test framebuffer")
        }
        tile.setSurfaceAspect(screen)
        tile.layoutSubtreeIfNeeded()
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            tile.appearance = NSAppearance(named: appearance)
            guard let layer = tile.layer, (layer.backgroundColor?.alpha ?? 0) == 0, layer.borderWidth == 0,
                  layer.sublayers?.contains(where: { $0.name == "deviceCardSurface" }) != true else {
                throw DeviceTools.failure("The workspace must show through behind the device in \(appearance.rawValue)")
            }
        }
        guard let shortcuts = tile.subviews.compactMap({ $0 as? DeviceShortcuts }).first else {
            throw DeviceTools.failure("Cannot find shortcut bar")
        }
        func shortcutButtons(in view: NSView) -> [WorkbenchButton] {
            if let button = view as? WorkbenchButton { return button.isHidden ? [] : [button] }
            return view.subviews.flatMap(shortcutButtons)
        }
        let buttons = shortcutButtons(in: shortcuts)
        let dockIDs = ["deviceHomeShortcut", "deviceRotate", "devicePreviewVisibility", "deviceAnnotateIssue", "deviceCardActions", "deviceShutdown"]
        guard shortcutButtons(in: tile) == buttons,
              buttons.sorted(by: { $0.frame.minX < $1.frame.minX }).compactMap({ $0.accessibilityIdentifier() }) == dockIDs,
              buttons.first?.image === WorkbenchChrome.icon("house") else {
            throw DeviceTools.failure("The bottom dock must contain Home, rotate, preview, annotate, menu and power, in that order")
        }
        func menuItems(in menu: NSMenu?) -> [NSMenuItem] {
            menu?.items.flatMap { [$0] + menuItems(in: $0.submenu) } ?? []
        }
        let menu = menuItems(in: tile.menu)
        let menuKeys = Set(menu.compactMap { $0.representedObject as? String })
        guard Set(["focusPreview", "floatPreview", "hotRefresh", "annotateIssue", "issueList", "record", "screenshot"]).isSubset(of: menuKeys),
              let focus = menu.first(where: { $0.representedObject as? String == "focusPreview" }),
              let target = focus.target as? DeviceMenu, let action = focus.action else {
            throw DeviceTools.failure("View modes, debugging, annotation, and media actions must remain in the device menu")
        }
        tile.onFocus = { [weak tile] in tile?.isFocused.toggle() }
        guard NSApp.sendAction(action, to: target, from: focus), tile.isFocused,
              target.validateMenuItem(focus), focus.title == L("返回所有设备") else {
            throw DeviceTools.failure("The focus menu item did not switch to the restore action")
        }
        guard NSApp.sendAction(action, to: target, from: focus), !tile.isFocused,
              target.validateMenuItem(focus), focus.title == L("放大设备") else {
            throw DeviceTools.failure("The focus menu item did not restore the device grid")
        }
        let duo = SimTile(device: nil, name: "Duo", udid: UUID().uuidString, index: 2, foldable: true)
        duo.updateFoldPose("half-open", angle: 90)
        let poses = menuItems(in: duo.menu).filter { ["closed", "half-open", "open"].contains($0.representedObject as? String ?? "") }
        guard poses.count == 3, let halfOpen = poses.first(where: { $0.representedObject as? String == "half-open" }),
              let foldMenu = halfOpen.target as? DeviceMenu, foldMenu.validateMenuItem(halfOpen), halfOpen.state == .on else {
            throw DeviceTools.failure("The Duo menu must expose and identify the active folding posture")
        }
        for available in [680.0, 1000.0, 2000.0, 3000.0] {
            let minimum = WorkspaceDivider.width(0, available: available)
            let maximum = WorkspaceDivider.width(2000, available: available)
            let normal = WorkspaceDivider.width(nil, available: available)
            guard minimum <= normal, normal <= maximum, maximum <= available - 285 - WorkspaceDivider.thickness else {
                throw DeviceTools.failure("Resizing the sidebar must leave room for the device canvas")
            }
        }
        guard Set(buttons.map(\.frame.size)).count == 1,
              buttons.allSatisfy({ $0.imagePosition == .imageOnly && $0.title.isEmpty && $0.image?.size == WorkbenchChrome.iconBox }),
              buttons.allSatisfy({ shortcuts.bounds.contains(shortcuts.convert($0.bounds, from: $0)) }) else {
            throw DeviceTools.failure("The shortcut bar must align its icon buttons and keep them within the dock")
        }
        let portrait = shortcuts.frame
        let footprint = tile.cardAspect
        let portraitScreen = tile.bezel.frame
        let base = tile.bezel.bounds
        guard tile.bezel.control(at: CGPoint(x: base.maxX - 1, y: base.height * 0.65)) == .power else {
            throw DeviceTools.failure("Portrait side key did not stay on the case")
        }
        tile.showDeviceOrientation(turns: 1)
        tile.layoutSubtreeIfNeeded()
        guard shortcuts.frame == portrait, tile.cardAspect == footprint,
              tile.bezel.frame.width > tile.bezel.frame.height, portraitScreen.height > portraitScreen.width else {
            throw DeviceTools.failure("Rotation moved the shortcuts or changed the card footprint")
        }
        let rotated = tile.bezel.bounds
        let previewBottom = DeviceCanvasLayout.dockBottomInset + DeviceShortcuts.reservedHeight
        let previewCenter = (tile.bounds.height - DeviceCanvasLayout.previewTopInset + previewBottom) / 2
        guard tile.bezel.control(at: CGPoint(x: rotated.width * 0.65, y: 1)) == .power,
              abs(tile.bezel.frame.midY - previewCenter) < 0.01 else {
            throw DeviceTools.failure("Rotated case and power key did not keep their shared geometry")
        }
        tile.frame.size.width = DeviceCanvasLayout.minimumWidth
        tile.layoutSubtreeIfNeeded()
        guard buttons.allSatisfy({ $0.imagePosition == .imageOnly && shortcuts.bounds.contains(shortcuts.convert($0.bounds, from: $0)) }),
              zip(buttons, buttons.dropFirst()).allSatisfy({ !$0.frame.intersects($1.frame) }) else {
            throw DeviceTools.failure("The narrow dock must retain every shortcut as an icon")
        }
        guard let power = shortcuts.subviews.compactMap({ $0 as? NSButton }).first(where: {
            $0.accessibilityIdentifier() == "deviceShutdown"
        }), !power.isHidden, shortcuts.bounds.contains(power.frame) else {
            throw DeviceTools.failure("The power button did not fit the narrow toolbar")
        }
        guard let eye = shortcuts.subviews.compactMap({ $0 as? NSButton }).first(where: {
            $0.accessibilityIdentifier() == "devicePreviewVisibility"
        }), let blackout = tile.displayView.layer?.sublayers?.first(where: { $0.name == "previewBlackout" }) else {
            throw DeviceTools.failure("Cannot find the preview toggle or black screen layer")
        }
        let frames = [tile.frame, tile.bezel.frame, shortcuts.frame, power.frame, eye.frame]
        guard let annotate = buttons.first(where: { $0.accessibilityIdentifier() == "deviceAnnotateIssue" }) else {
            throw DeviceTools.failure("Missing annotation button")
        }
        eye.performClick(nil)
        tile.layoutSubtreeIfNeeded()
        guard tile.isPreviewHidden, !annotate.isEnabled, !tile.bezel.isHidden, !blackout.isHidden, blackout.frame == tile.displayView.bounds else {
            throw DeviceTools.failure("Pausing must cover the complete display with black and preserve the bezel")
        }
        guard !power.isHidden, eye.title.isEmpty, eye.imagePosition == .imageOnly,
              [tile.frame, tile.bezel.frame, shortcuts.frame, power.frame, eye.frame] == frames else {
            throw DeviceTools.failure("Pausing must leave the card and icon buttons in place. Frames \(frames) became \([tile.frame, tile.bezel.frame, shortcuts.frame, power.frame, eye.frame]). Power hidden \(power.isHidden), eye title '\(eye.title)', image position \(eye.imagePosition.rawValue)")
        }
        eye.performClick(nil)
        guard !tile.isPreviewHidden, annotate.isEnabled, blackout.isHidden, eye.title.isEmpty else {
            throw DeviceTools.failure("Resuming must reveal the screen and keep the button icon-only")
        }
        let android = AndroidDevice(serial: "emulator-5554", name: "Toolbar QA")
        let androidTile = SimTile(device: nil, name: android.name, udid: android.serial, index: 3, android: android)
        guard let mark = shortcutButtons(in: androidTile).first(where: { $0.accessibilityIdentifier() == "deviceAnnotateIssue" }) else {
            throw DeviceTools.failure("Missing Android annotation shortcut")
        }
        mark.performClick(nil)
        guard androidTile.isAnnotatingIssue, mark.isAccent else { throw DeviceTools.failure("Android annotation did not start") }
        mark.performClick(nil)
        guard !androidTile.isAnnotatingIssue, !mark.isAccent else { throw DeviceTools.failure("Android annotation did not stop") }
        print("Verified transparent device backgrounds, six dock controls, annotation, menu actions, rotation and pause.")
    }
}
