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
        var turns: Int = 0

        var span: Int {
            switch style {
            case .duoCover: return 1
            case .ipad, .duoInner: return 2
            case .iphone, .android: return Self.isWideDisplay(aspect) ? 2 : 1
            }
        }

        // Rotation doesn't change whether a device occupies two grid columns.
        static func isWideDisplay(_ aspect: CGFloat) -> Bool {
            min(aspect, 1 / aspect) >= 0.60
        }

        func height(for cardWidth: CGFloat) -> CGFloat {
            // Keep the phone dock stable on rotation. Large screens follow the active panel.
            let shape = span == 1 ? min(aspect, 1 / aspect) : aspect
            let ratio = style.caseRatio(for: max(0.33, shape), turns: span == 1 ? 0 : turns)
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
        let spans = previews.map(\.span)
        let slots = spans.reduce(0, +)
        let capacity = min(slots, max(1, Int((available + gap) / (minimum + gap))))
        guard capacity > 0 else { return Self(cardWidth: minimum, columns: 1, frames: [], height: 0, usesHeightLimit: false) }

        // Keep drag order. A two-column device starts a new row if only one slot remains.
        func rows(_ columns: Int) -> [Range<Int>] {
            var result: [Range<Int>] = []
            var start = 0, used = 0
            for (index, span) in spans.enumerated() {
                if used > 0 && used + span > columns {
                    result.append(start..<index)
                    start = index
                    used = 0
                }
                used += span
            }
            result.append(start..<spans.count)
            return result
        }

        func cardWidth(_ index: Int, _ unit: CGFloat) -> CGFloat {
            min(available, CGFloat(spans[index]) * (unit + gap) - gap)
        }

        func rowHeight(_ row: Range<Int>, _ unit: CGFloat) -> CGFloat {
            row.reduce(CGFloat.zero) { max($0, previews[$1].height(for: cardWidth($1, unit))) }
        }

        func contentWidth(_ columns: Int) -> CGFloat {
            (available - CGFloat(columns - 1) * gap) / CGFloat(columns)
        }

        func contentHeight(_ width: CGFloat, _ groups: [Range<Int>]) -> CGFloat {
            groups.reduce(gap) { $0 + rowHeight($1, width) + gap }
        }

        let width: CGFloat
        let columns: Int
        let usesHeightLimit: Bool
        if let zoom {
            width = max(minimum, min(maximum, round(standardWidth * zoom)))
            columns = min(slots, max(1, Int((available + gap) / (width + gap))))
            usesHeightLimit = false
        } else {
            var best: (width: CGFloat, columns: Int)?
            let first = min(capacity, spans.max() ?? 1)
            for count in first...capacity {
                let groups = rows(count)
                guard contentHeight(minimum, groups) <= viewport.height else { continue }
                var low = Int(floor(minimum))
                var high = max(low, Int(floor(min(maximum, contentWidth(count)))))
                while low < high {
                    let middle = (low + high + 1) / 2
                    if contentHeight(CGFloat(middle), groups) <= viewport.height { low = middle }
                    else { high = middle - 1 }
                }
                if CGFloat(low) > (best?.width ?? 0) { best = (CGFloat(low), count) }
            }
            (width, columns) = best ?? (max(minimum, min(maximum, floor(contentWidth(capacity)))), capacity)
            usesHeightLimit = best == nil
        }

        var frames: [CGRect] = []
        var y = gap
        let groups = rows(columns)
        let rowLimit = max(112, floor((viewport.height - CGFloat(groups.count + 1) * gap) / CGFloat(groups.count)))
        for row in groups {
            let preferredHeight = rowHeight(row, width)
            let height = usesHeightLimit ? min(preferredHeight, rowLimit) : preferredHeight
            let gridWidth = row.reduce(-gap) { $0 + cardWidth($1, width) + gap }
            var x = floor((viewport.width - gridWidth) / 2)
            for index in row {
                let w = cardWidth(index, width)
                frames.append(CGRect(x: x, y: y, width: w, height: height))
                x += w + gap
            }
            y += height + gap
        }
        return Self(cardWidth: width, columns: columns, frames: frames, height: y, usesHeightLimit: usesHeightLimit)
    }
}
