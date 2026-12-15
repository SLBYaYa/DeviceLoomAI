import AppKit
import IOSurface

@main struct DeviceCanvasLayoutSmoke {
    static func main() throws {
        let aspects: [CGFloat] = [0.46, 0.46, 0.47, 0.56]
        let spacious = CGSize(width: 1340, height: 780)
        let inspectorOpen = CGSize(width: 620, height: 580)
        for viewport in [spacious, inspectorOpen] {
            let layout = DeviceCanvasLayout.arrange(in: viewport, aspects: aspects, zoom: nil)
            let visible = CGRect(origin: .zero, size: viewport)
            guard layout.frames.count == aspects.count, layout.frames.allSatisfy(visible.contains) else {
                throw DeviceTools.failure("Fit All must keep the four previews in view at \(viewport)")
            }
        }

        let compact = DeviceCanvasLayout.arrange(in: spacious, aspects: aspects, zoom: 0.65)
        let large = DeviceCanvasLayout.arrange(in: spacious, aspects: aspects, zoom: 1.4)
        guard compact.cardWidth < large.cardWidth, large.height > compact.height else {
            throw DeviceTools.failure("Zoom must resize previews and reflow the canvas")
        }

        let mixed = DeviceCanvasLayout.arrange(in: inspectorOpen, aspects: [0.46, 0.48, 1.4, 0.56], zoom: nil)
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
        let headerIDs = ["deviceCardActions", "deviceCardMini", "deviceCardFocus"]
        let headerButtons = shortcutButtons(in: tile).filter { button in
            headerIDs.contains { $0 == button.accessibilityIdentifier() }
        }
        guard headerButtons.count == 3, Set(headerButtons.map(\.frame.size)) == [CGSize(width: 26, height: 26)],
              headerButtons.allSatisfy({ $0.image?.size == WorkbenchChrome.iconBox }) else {
            throw DeviceTools.failure("The device header must use three equal controls with the shared icons")
        }
        guard let actionGroup = headerButtons[0].superview?.superview,
              actionGroup.identifier?.rawValue == "deviceCardActionGroup",
              let glass = actionGroup.subviews.compactMap({ $0 as? WorkbenchGlass }).first,
              actionGroup.bounds == glass.frame else {
            throw DeviceTools.failure("The three header controls must share one glass background")
        }
        guard buttons.count == 8, Set(buttons.map(\.frame.size)).count == 1,
              buttons.allSatisfy({ $0.imagePosition == .imageOnly && $0.title.isEmpty && $0.image?.size == WorkbenchChrome.iconBox }),
              buttons.allSatisfy({ shortcuts.bounds.contains(shortcuts.convert($0.bounds, from: $0)) }) else {
            throw DeviceTools.failure("The shortcut bar must align its icon buttons and keep them within the dock")
        }
        let portrait = shortcuts.frame
        let footprint = tile.cardAspect
        let portraitScreen = tile.bezel.frame
        tile.showDeviceOrientation(turns: 1)
        tile.layoutSubtreeIfNeeded()
        guard shortcuts.frame == portrait, tile.cardAspect == footprint,
              tile.bezel.frame.width > tile.bezel.frame.height, portraitScreen.height > portraitScreen.width else {
            throw DeviceTools.failure("Rotation moved the shortcuts or changed the card footprint")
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
        print("Verified light and dark card surfaces, fit, fixed shortcuts after rotation, and black screen with unchanged card, bezel and button frames.")
    }
}
