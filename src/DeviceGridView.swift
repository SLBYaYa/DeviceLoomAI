import Cocoa

final class DeviceGridView: NSView {
    static let cardType = NSPasteboard.PasteboardType("ai.deviceloom.workspace.device-card")

    var usesColumns = true
    var moveCard: ((String, String, Bool) -> Bool)?
    private lazy var marker: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        view.layer?.cornerRadius = 2
        view.layer?.zPosition = 1
        view.isHidden = true
        addSubview(view, positioned: .above, relativeTo: nil)
        return view
    }()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([Self.cardType])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func origin(of drag: NSDraggingInfo) -> SimTile? {
        guard let source = drag.draggingSource as? SimTile, source.superview === self, source.allowsReordering,
              drag.draggingPasteboard.string(forType: Self.cardType) == source.inventoryKey else { return nil }
        return source
    }

    private func destination(for source: SimTile, at point: CGPoint) -> (tile: SimTile, after: Bool)? {
        guard source.superview === self, source.allowsReordering else { return nil }
        let tiles = subviews.compactMap { $0 as? SimTile }
        guard let tile = tiles.first(where: {
            !$0.isHidden && $0.frame.insetBy(dx: -5, dy: -5).contains(point)
        }), tile !== source else { return nil }
        let after = usesColumns ? point.x >= tile.frame.midX : point.y >= tile.frame.midY
        return (tile, after)
    }

    private func scrollNearEdge(_ point: CGPoint) {
        guard let scroll = enclosingScrollView else { return }
        let visible = scroll.documentVisibleRect
        let nearEdge = min(34, visible.height / 4)
        let direction: CGFloat = point.y > visible.maxY - nearEdge ? 1 : (point.y < visible.minY + nearEdge ? -1 : 0)
        let top = min(max(0, bounds.height - visible.height), max(0, visible.minY + 14 * direction))
        if top != visible.minY {
            scroll.contentView.scroll(to: CGPoint(x: visible.minX, y: top))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    override func wantsPeriodicDraggingUpdates() -> Bool { true }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let source = origin(of: sender) else { return [] }
        scrollNearEdge(convert(sender.draggingLocation, from: nil))
        guard let target = destination(for: source, at: convert(sender.draggingLocation, from: nil)) else {
            marker.isHidden = true
            return []
        }
        let frame = target.tile.frame
        marker.frame = usesColumns
            ? NSRect(x: (target.after ? frame.maxX : frame.minX) - 2, y: frame.minY + 3, width: 4, height: frame.height - 6)
            : NSRect(x: frame.minX + 3, y: (target.after ? frame.maxY : frame.minY) - 2, width: frame.width - 6, height: 4)
        marker.isHidden = false
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { marker.isHidden = true }
    override func draggingEnded(_ sender: NSDraggingInfo) { marker.isHidden = true }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let source = origin(of: sender) else { return false }
        return destination(for: source, at: convert(sender.draggingLocation, from: nil)) != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        marker.isHidden = true
        guard let source = origin(of: sender) else { return false }
        return drop(source, at: convert(sender.draggingLocation, from: nil))
    }

    func drop(_ source: SimTile, at point: CGPoint) -> Bool {
        guard let target = destination(for: source, at: point) else { return false }
        return moveCard?(source.inventoryKey, target.tile.inventoryKey, target.after) ?? false
    }
}
