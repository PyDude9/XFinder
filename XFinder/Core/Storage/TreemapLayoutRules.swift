import Foundation

struct TreemapItem<ID: Hashable & Sendable>: Sendable, Equatable {
    let id: ID
    let bytes: Int64
}

struct TreemapRect: Sendable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var area: Double { width * height }

    /// Aspect ratio >= 1.0 (`max(width/height, height/width)`), or `.infinity` when degenerate.
    var aspectRatio: Double {
        guard width > 0, height > 0 else { return .infinity }
        return max(width / height, height / width)
    }
}

struct PlacedTreemapItem<ID: Hashable & Sendable>: Sendable, Equatable, Identifiable {
    let id: ID
    let bytes: Int64
    let rect: TreemapRect
}

/// XF-T42-W5c — pure Foundation squarified treemap layout (Bruls, Huizing, van Wijk).
enum TreemapLayoutRules {

    private struct ScaledEntry<ID: Hashable & Sendable> {
        let id: ID
        let bytes: Int64
        let originalIndex: Int
        let area: Double
    }

    /// Computes a squarified treemap layout for `items` inside `bounds`.
    /// Zero-byte and negative-byte items are skipped cleanly; when `bounds` has non-positive dimensions
    /// or no positive-byte items remain, returns `[]`.
    static func layout<ID: Hashable & Sendable>(
        items: [TreemapItem<ID>],
        in bounds: TreemapRect
    ) -> [PlacedTreemapItem<ID>] {
        guard bounds.width > 0, bounds.height > 0,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.x.isFinite, bounds.y.isFinite else {
            return []
        }

        let positive = items.enumerated().filter { $0.element.bytes > 0 }
        guard !positive.isEmpty else { return [] }

        let sorted = positive.sorted { lhs, rhs in
            if lhs.element.bytes != rhs.element.bytes {
                return lhs.element.bytes > rhs.element.bytes
            }
            return lhs.offset < rhs.offset
        }

        let totalBytes = sorted.reduce(0.0) { $0 + Double($1.element.bytes) }
        let totalArea = bounds.area
        guard totalBytes > 0, totalArea > 0, totalArea.isFinite else { return [] }

        let scaled: [ScaledEntry<ID>] = sorted.map { pair in
            ScaledEntry(
                id: pair.element.id,
                bytes: pair.element.bytes,
                originalIndex: pair.offset,
                area: (Double(pair.element.bytes) / totalBytes) * totalArea
            )
        }

        var placed: [PlacedTreemapItem<ID>] = []
        placed.reserveCapacity(scaled.count)

        var remaining = bounds
        var currentRow: [ScaledEntry<ID>] = []
        var currentRowAreas: [Double] = []

        for entry in scaled {
            if currentRow.isEmpty {
                currentRow.append(entry)
                currentRowAreas.append(entry.area)
                continue
            }

            let side = min(remaining.width, remaining.height)
            let existingWorst = worstAspectRatio(areas: currentRowAreas, side: side)
            let candidateWorst = worstAspectRatio(areas: currentRowAreas + [entry.area], side: side)

            if candidateWorst <= existingWorst {
                currentRow.append(entry)
                currentRowAreas.append(entry.area)
            } else {
                commitRow(currentRow, into: &remaining, isFinal: false, output: &placed)
                currentRow = [entry]
                currentRowAreas = [entry.area]
            }
        }

        if !currentRow.isEmpty {
            commitRow(currentRow, into: &remaining, isFinal: true, output: &placed)
        }

        return placed
    }

    /// Convenience overload accepting `(width, height)` directly anchored at `(0, 0)`.
    static func layout<ID: Hashable & Sendable>(
        items: [TreemapItem<ID>],
        width: Double,
        height: Double
    ) -> [PlacedTreemapItem<ID>] {
        layout(items: items, in: TreemapRect(x: 0, y: 0, width: width, height: height))
    }

    // MARK: - Squarify helpers

    static func worstAspectRatio(areas: [Double], side: Double) -> Double {
        guard !areas.isEmpty, side > 0 else { return .infinity }
        var sum = 0.0
        var minArea = Double.greatestFiniteMagnitude
        var maxArea = 0.0
        for a in areas {
            guard a > 0 else { continue }
            sum += a
            if a < minArea { minArea = a }
            if a > maxArea { maxArea = a }
        }
        guard sum > 0, minArea < Double.greatestFiniteMagnitude, minArea > 0 else {
            return .infinity
        }
        let s2 = sum * sum
        let w2 = side * side
        return max((w2 * maxArea) / s2, s2 / (w2 * minArea))
    }

    private static func commitRow<ID: Hashable & Sendable>(
        _ row: [ScaledEntry<ID>],
        into remaining: inout TreemapRect,
        isFinal: Bool,
        output: inout [PlacedTreemapItem<ID>]
    ) {
        guard !row.isEmpty, remaining.width > 0, remaining.height > 0 else { return }
        let rowArea = row.reduce(0.0) { $0 + $1.area }
        guard rowArea > 0 else { return }

        if remaining.width >= remaining.height {
            // Shorter side is height: slice a vertical strip on the left.
            let stripWidth = isFinal
                ? remaining.width
                : min(remaining.width, rowArea / remaining.height)
            let endY = remaining.y + remaining.height
            var cursorY = remaining.y

            for (index, item) in row.enumerated() {
                let isLast = index == row.count - 1
                let itemHeight = isLast
                    ? max(0, endY - cursorY)
                    : max(0, (item.area / rowArea) * remaining.height)
                output.append(PlacedTreemapItem(
                    id: item.id,
                    bytes: item.bytes,
                    rect: TreemapRect(x: remaining.x, y: cursorY, width: stripWidth, height: itemHeight)
                ))
                cursorY += itemHeight
            }

            remaining = TreemapRect(
                x: remaining.x + stripWidth,
                y: remaining.y,
                width: max(0, remaining.width - stripWidth),
                height: remaining.height
            )
        } else {
            // Shorter side is width: slice a horizontal strip across the top.
            let stripHeight = isFinal
                ? remaining.height
                : min(remaining.height, rowArea / remaining.width)
            let endX = remaining.x + remaining.width
            var cursorX = remaining.x

            for (index, item) in row.enumerated() {
                let isLast = index == row.count - 1
                let itemWidth = isLast
                    ? max(0, endX - cursorX)
                    : max(0, (item.area / rowArea) * remaining.width)
                output.append(PlacedTreemapItem(
                    id: item.id,
                    bytes: item.bytes,
                    rect: TreemapRect(x: cursorX, y: remaining.y, width: itemWidth, height: stripHeight)
                ))
                cursorX += itemWidth
            }

            remaining = TreemapRect(
                x: remaining.x,
                y: remaining.y + stripHeight,
                width: remaining.width,
                height: max(0, remaining.height - stripHeight)
            )
        }
    }
}
