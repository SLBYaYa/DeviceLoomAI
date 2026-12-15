import AppKit

struct DeviceCanvasLayout {
    static let standardWidth: CGFloat = 302
    static let minimumWidth: CGFloat = 158
    static let maximumWidth: CGFloat = 546
    static let gap: CGFloat = 12

    let cardWidth: CGFloat
    let columns: Int
    let frames: [CGRect]
    let height: CGFloat
    let usesHeightLimit: Bool

    static func arrange(in viewport: CGSize, aspects: [CGFloat?], zoom: CGFloat?) -> Self {
        let available = max(1, viewport.width - 2 * gap)
        let minimum = min(available, minimumWidth)
        let maximum = min(available, maximumWidth)
        let capacity = min(aspects.count, max(1, Int((available + gap) / (minimum + gap))))
        guard capacity > 0 else { return Self(cardWidth: minimum, columns: 1, frames: [], height: 0, usesHeightLimit: false) }

        func rowHeights(_ width: CGFloat, columns: Int) -> [CGFloat] {
            stride(from: 0, to: aspects.count, by: columns).map { index in
                aspects[index..<min(index + columns, aspects.count)].map { aspect in
                    guard let aspect else { return SimTile.collapsedHeight }
                    return ceil(max(112, (width - 28) / max(0.33, aspect) + 49 + DeviceShortcuts.reservedHeight))
                }.max() ?? 0
            }
        }

        func contentWidth(_ columns: Int) -> CGFloat {
            (available - CGFloat(columns - 1) * gap) / CGFloat(columns)
        }

        func contentHeight(_ width: CGFloat, _ columns: Int) -> CGFloat {
            rowHeights(width, columns: columns).reduce(0, +) + CGFloat((aspects.count + columns - 1) / columns + 1) * gap
        }

        let width: CGFloat
        let columns: Int
        let usesHeightLimit: Bool
        if let zoom {
            width = max(minimum, min(maximum, round(standardWidth * zoom)))
            columns = min(aspects.count, max(1, Int((available + gap) / (width + gap))))
            usesHeightLimit = false
        } else {
            var best: (width: CGFloat, columns: Int)?
            for count in 1...capacity {
                guard contentHeight(minimum, count) <= viewport.height else { continue }
                var low = Int(floor(minimum))
                var high = max(low, Int(floor(min(maximum, contentWidth(count)))))
                while low < high {
                    let middle = (low + high + 1) / 2
                    if contentHeight(CGFloat(middle), count) <= viewport.height { low = middle }
                    else { high = middle - 1 }
                }
                if CGFloat(low) > (best?.width ?? 0) { best = (CGFloat(low), count) }
            }
            (width, columns) = best ?? (max(minimum, min(maximum, floor(contentWidth(capacity)))), capacity)
            usesHeightLimit = best == nil
        }

        var frames: [CGRect] = []
        var y = gap
        let heights = rowHeights(width, columns: columns)
        let rowLimit = max(112, floor((viewport.height - CGFloat(heights.count + 1) * gap) / CGFloat(heights.count)))
        for (row, preferredHeight) in heights.enumerated() {
            let height = usesHeightLimit ? min(preferredHeight, rowLimit) : preferredHeight
            let remaining = aspects.count - row * columns
            let count = min(remaining, columns)
            let gridWidth = CGFloat(count) * width + CGFloat(count - 1) * gap
            let leading = floor((viewport.width - gridWidth) / 2)
            for column in 0..<count {
                let collapsed = aspects[row * columns + column] == nil
                frames.append(CGRect(x: leading + CGFloat(column) * (width + gap), y: y, width: width,
                                     height: collapsed ? SimTile.collapsedHeight : height))
            }
            y += height + gap
        }
        return Self(cardWidth: width, columns: columns, frames: frames, height: y, usesHeightLimit: usesHeightLimit)
    }
}
