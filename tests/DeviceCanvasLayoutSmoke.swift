import AppKit
import IOSurface

@main struct DeviceCanvasLayoutSmoke {
    static func main() throws {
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
        let tile = SimTile(device: nil, name: "Layout Test", udid: UUID().uuidString, index: 1)
        tile.appearance = NSAppearance(named: .aqua)
        tile.frame = NSRect(x: 0, y: 0, width: 302, height: 750)
        guard let screen = IOSurface(properties: [.width: 390, .height: 844, .bytesPerElement: 4]) else {
            throw DeviceTools.failure("Cannot create layout test framebuffer")
        }
        tile.setSurfaceAspect(screen)
        tile.layoutSubtreeIfNeeded()
        guard let cardSurface = tile.layer?.sublayers?.first as? CAGradientLayer,
              cardSurface.name == "deviceCardSurface", cardSurface.frame == tile.bounds,
              cardSurface.cornerRadius == tile.layer?.cornerRadius,
              let stops = cardSurface.colors as? [CGColor], stops.count == 2,
              stops.allSatisfy({ $0.alpha > 0 && $0.alpha <= 1 }),
              stops.allSatisfy({ ($0.alpha == 1) == NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }) else {
            throw DeviceTools.failure("The card surface must cover the tile behind its controls and respect reduced transparency")
        }
        tile.appearance = NSAppearance(named: .darkAqua)
        guard let darkStops = cardSurface.colors as? [CGColor], darkStops != stops else {
            throw DeviceTools.failure("The card surface must update its tint in dark appearance")
        }
        guard let shortcuts = tile.subviews.compactMap({ $0 as? DeviceShortcuts }).first else {
            throw DeviceTools.failure("Cannot find shortcut bar")
        }
        func shortcutButtons(in view: NSView) -> [WorkbenchButton] {
            if let button = view as? WorkbenchButton { return button.isHidden ? [] : [button] }
            return view.subviews.flatMap(shortcutButtons)
        }
        let buttons = shortcutButtons(in: shortcuts)
        let headerIDs = ["deviceCardMini", "deviceCardFocus"]
        let headerButtons = shortcutButtons(in: tile).filter { button in
            headerIDs.contains { $0 == button.accessibilityIdentifier() }
        }
        guard headerButtons.count == 2, Set(headerButtons.map(\.frame.size)) == [CGSize(width: 26, height: 26)],
              headerButtons.allSatisfy({ $0.image?.size == WorkbenchChrome.iconBox }) else {
            throw DeviceTools.failure("The device header must contain the focus and floating-window controls")
        }
        guard let actionGroup = headerButtons[0].superview?.superview,
              actionGroup.identifier?.rawValue == "deviceCardActionGroup",
              let glass = actionGroup.subviews.compactMap({ $0 as? WorkbenchGlass }).first,
              actionGroup.bounds == glass.frame else {
            throw DeviceTools.failure("The header controls must share a glass background")
        }
        guard let focusButton = headerButtons.first(where: { $0.accessibilityIdentifier() == "deviceCardFocus" }) else {
            throw DeviceTools.failure("Cannot find the header focus control")
        }
        tile.onFocus = { [weak tile] in tile?.isFocused.toggle() }
        focusButton.performClick(nil)
        guard tile.isFocused, focusButton.toolTip == L("返回所有设备") else {
            throw DeviceTools.failure("The header focus control did not switch to the restore action")
        }
        focusButton.performClick(nil)
        guard !tile.isFocused, focusButton.toolTip == L("放大设备") else {
            throw DeviceTools.failure("The header focus control did not restore the device grid")
        }
        let dockIDs = Set(buttons.compactMap { $0.accessibilityIdentifier() })
        guard !dockIDs.contains("deviceCardFocus"), dockIDs.contains("deviceCardActions"),
              !dockIDs.contains("deviceRecording"), !dockIDs.contains("deviceScreenshot"),
              tile.menu?.items.contains(where: { $0.representedObject as? String == "record" }) == true,
              tile.menu?.items.contains(where: { $0.representedObject as? String == "screenshot" }) == true else {
            throw DeviceTools.failure("The device menu must be in the dock, with screenshot and recording inside the menu")
        }
        for available in [680.0, 1000.0, 2000.0, 3000.0] {
            let minimum = WorkspaceDivider.width(0, available: available)
            let maximum = WorkspaceDivider.width(2000, available: available)
            let normal = WorkspaceDivider.width(nil, available: available)
            guard minimum <= normal, normal <= maximum, maximum <= available - 285 - WorkspaceDivider.thickness else {
                throw DeviceTools.failure("Resizing the sidebar must leave room for the device canvas")
            }
        }
        guard buttons.count == 7, Set(buttons.map(\.frame.size)).count == 1,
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
        let headerFrames = headerButtons.map { tile.convert($0.bounds, from: $0) }
        guard cardSurface.frame == tile.bounds, headerFrames.allSatisfy(tile.bounds.contains),
              zip(headerFrames, headerFrames.dropFirst()).allSatisfy({ !$0.intersects($1) }) else {
            throw DeviceTools.failure("Device header buttons must remain distinct and inside a narrow card")
        }
        guard buttons.allSatisfy({ $0.imagePosition == .imageOnly && shortcuts.bounds.contains(shortcuts.convert($0.bounds, from: $0)) }) else {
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
        eye.performClick(nil)
        tile.layoutSubtreeIfNeeded()
        guard tile.isPreviewHidden, !tile.bezel.isHidden, !blackout.isHidden, blackout.frame == tile.displayView.bounds else {
            throw DeviceTools.failure("Pausing must cover the complete display with black and preserve the bezel")
        }
        guard !power.isHidden, eye.title.isEmpty, eye.imagePosition == .imageOnly,
              [tile.frame, tile.bezel.frame, shortcuts.frame, power.frame, eye.frame] == frames else {
            throw DeviceTools.failure("Pausing must leave the card and icon buttons in place. Frames \(frames) became \([tile.frame, tile.bezel.frame, shortcuts.frame, power.frame, eye.frame]). Power hidden \(power.isHidden), eye title '\(eye.title)', image position \(eye.imagePosition.rawValue)")
        }
        eye.performClick(nil)
        guard !tile.isPreviewHidden, blackout.isHidden, eye.title.isEmpty else {
            throw DeviceTools.failure("Resuming must reveal the screen and keep the button icon-only")
        }
        print("Verified sidebar width, light and dark card surfaces, dock controls, and stable previews during rotation and pause.")
    }
}
