import AppKit
import ImageIO

/// Renders the real tile layout using previously captured fixture frames.
@main struct HandsetAppearanceSmoke {
    @MainActor static func render(style: String, source: URL, output: URL) throws {
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else { throw DeviceTools.failure("Missing fixture") }
        let android = style == "android" ? AndroidDevice(serial: "emulator-5582", name: "Pixel 7") : nil
        let tile = SimTile(device: nil, name: style, udid: android?.serial ?? UUID().uuidString,
                           index: 1, android: android, foldable: style == "duo")
        tile.isMini = true
        let landscape = image.width > image.height
        let area = landscape ? NSSize(width: 620, height: 490) : NSSize(width: 285, height: 610)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: area), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = tile
        tile.surfW = CGFloat(image.width)
        tile.surfH = CGFloat(image.height)
        tile.displayView.layer?.contents = image
        tile.needsLayout = true
        tile.layoutSubtreeIfNeeded()
        let glass = tile.displayView.frame, shell = tile.bezel.bounds
        let short = min(glass.width, glass.height)
        let edge = (min(shell.width, shell.height) - short) / 2
        let radius = tile.bezel.glassCorner
        guard abs(glass.width / glass.height - tile.surfW / tile.surfH) < 0.001 else {
            throw DeviceTools.failure("Framebuffer aspect ratio changed")
        }
        switch style {
        case "android":
            guard radius == 0, (0.014...0.027).contains(edge / short) else { throw DeviceTools.failure("Incorrect Android glass") }
        case "duo":
            guard (0.024...0.040).contains(edge / short), (0.095...0.115).contains(radius / short) else { throw DeviceTools.failure("Incorrect Duo front rail") }
        default:
            guard (0.175...0.195).contains(radius / short), (0.038...0.050).contains(edge / short) else {
                throw DeviceTools.failure("Incorrect iPhone silhouette")
            }
        }
        guard tile.bezel.containsGlass(CGPoint(x: glass.width / 2, y: glass.height / 2)),
              tile.bezel.containsGlass(CGPoint(x: 0.1, y: 0.1)) == (style == "android") else {
            throw DeviceTools.failure("Glass clip and pointer area did not match")
        }
        guard let bitmap = tile.bezel.bitmapImageRepForCachingDisplay(in: shell) else { throw DeviceTools.failure("Missing bitmap") }
        tile.bezel.cacheDisplay(in: shell, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: output)
        print("\(style) \(image.width)×\(image.height), glass \(glass), shell \(shell.size), radius \(radius)")
    }

    static func main() async {
        do {
            _ = NSApplication.shared
            guard CommandLine.arguments.count == 4 else { throw DeviceTools.failure("Usage: HandsetAppearanceSmoke iphone|android|duo CAPTURE.png OUTPUT.png") }
            try render(style: CommandLine.arguments[1], source: URL(fileURLWithPath: CommandLine.arguments[2]),
                       output: URL(fileURLWithPath: CommandLine.arguments[3]))
        } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    }
}
