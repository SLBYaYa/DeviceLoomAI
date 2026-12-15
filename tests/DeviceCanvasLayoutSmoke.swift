import AppKit

@main struct DeviceCanvasLayoutSmoke {
    static func main() throws {
        let aspects: [CGFloat?] = [0.46, 0.46, 0.47, 0.56]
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

        let mixed = DeviceCanvasLayout.arrange(in: inspectorOpen, aspects: [0.46, nil, 1.4, 0.56], zoom: nil)
        guard mixed.frames[1].height == SimTile.collapsedHeight,
              mixed.frames.allSatisfy(CGRect(origin: .zero, size: inspectorOpen).contains) else {
            throw DeviceTools.failure("Fit All must respect a hidden preview and a landscape device")
        }
        print("Verified zoom reflow and fit with an open inspector, landscape and hidden previews.")
    }
}
