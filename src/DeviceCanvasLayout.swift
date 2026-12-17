import AppKit

struct DeviceCanvasLayout {
    static let standardWidth: CGFloat = 302
    static let minimumWidth: CGFloat = 158
    static let maximumWidth: CGFloat = 546
    static let gap: CGFloat = 12
    static let sideInset: CGFloat = 12
    static let previewTopInset: CGFloat = 32
    static let dockBottomInset: CGFloat = 9

    struct Preview {
        let aspect: CGFloat
        let style: BezelView.DeviceStyle

        func height(for cardWidth: CGFloat) -> CGFloat {
            let ratio = style.caseRatio(for: max(0.33, aspect))
            let shellHeight = max(1, cardWidth - 2 * DeviceCanvasLayout.sideInset) * ratio.height / ratio.width
            return ceil(max(112, shellHeight + DeviceCanvasLayout.previewTopInset +
                            DeviceShortcuts.reservedHeight + DeviceCanvasLayout.dockBottomInset))
        }
    }

    let cardWidth: CGFloat
    let columns: Int
    let frames: [CGRect]
    let height: CGFloat
    let usesHeightLimit: Bool

    static func arrange(in viewport: CGSize, previews: [Preview], zoom: CGFloat?) -> Self {
        let available = max(1, viewport.width - 2 * gap)
        let minimum = min(available, minimumWidth)
        let maximum = min(available, maximumWidth)
        let capacity = min(previews.count, max(1, Int((available + gap) / (minimum + gap))))
        guard capacity > 0 else { return Self(cardWidth: minimum, columns: 1, frames: [], height: 0, usesHeightLimit: false) }

        func rowHeights(_ width: CGFloat, columns: Int) -> [CGFloat] {
            stride(from: 0, to: previews.count, by: columns).map { index in
                previews[index..<min(index + columns, previews.count)].map { $0.height(for: width) }.max() ?? 0
            }
        }

        func contentWidth(_ columns: Int) -> CGFloat {
            (available - CGFloat(columns - 1) * gap) / CGFloat(columns)
        }

        func contentHeight(_ width: CGFloat, _ columns: Int) -> CGFloat {
            rowHeights(width, columns: columns).reduce(0, +) + CGFloat((previews.count + columns - 1) / columns + 1) * gap
        }

        let width: CGFloat
        let columns: Int
        let usesHeightLimit: Bool
        if let zoom {
            width = max(minimum, min(maximum, round(standardWidth * zoom)))
            columns = min(previews.count, max(1, Int((available + gap) / (width + gap))))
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
            let remaining = previews.count - row * columns
            let count = min(remaining, columns)
            let gridWidth = CGFloat(count) * width + CGFloat(count - 1) * gap
            let leading = floor((viewport.width - gridWidth) / 2)
            for column in 0..<count {
                frames.append(CGRect(x: leading + CGFloat(column) * (width + gap), y: y, width: width,
                                     height: height))
            }
            y += height + gap
        }
        return Self(cardWidth: width, columns: columns, frames: frames, height: y, usesHeightLimit: usesHeightLimit)
    }
}
