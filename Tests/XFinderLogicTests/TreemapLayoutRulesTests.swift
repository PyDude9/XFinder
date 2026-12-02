import XCTest

final class TreemapLayoutRulesTests: XCTestCase {

    func testEmptyZeroByteAndDegenerateBoundsReturnEmpty() {
        let empty: [TreemapItem<String>] = []
        XCTAssertTrue(TreemapLayoutRules.layout(items: empty, width: 400, height: 300).isEmpty)

        let zeroAndNegative = [
            TreemapItem(id: "zero", bytes: 0),
            TreemapItem(id: "neg", bytes: -1024),
        ]
        XCTAssertTrue(TreemapLayoutRules.layout(items: zeroAndNegative, width: 400, height: 300).isEmpty)

        let validItem = [TreemapItem(id: "ok", bytes: 512)]
        XCTAssertTrue(TreemapLayoutRules.layout(items: validItem, width: 0, height: 300).isEmpty)
        XCTAssertTrue(TreemapLayoutRules.layout(items: validItem, width: 400, height: -10).isEmpty)
        XCTAssertTrue(TreemapLayoutRules.layout(items: validItem, width: .nan, height: 300).isEmpty)
    }

    func testSinglePositiveItemFillsEntireBoundsSkippingZeroByteSiblings() {
        let items = [
            TreemapItem(id: "empty1", bytes: 0),
            TreemapItem(id: "sole", bytes: 10_000),
            TreemapItem(id: "empty2", bytes: 0),
        ]
        let bounds = TreemapRect(x: 12, y: 24, width: 500, height: 250)
        let placed = TreemapLayoutRules.layout(items: items, in: bounds)

        XCTAssertEqual(placed.count, 1)
        XCTAssertEqual(placed[0].id, "sole")
        XCTAssertEqual(placed[0].rect.x, 12, accuracy: 1e-9)
        XCTAssertEqual(placed[0].rect.y, 24, accuracy: 1e-9)
        XCTAssertEqual(placed[0].rect.width, 500, accuracy: 1e-9)
        XCTAssertEqual(placed[0].rect.height, 250, accuracy: 1e-9)
        XCTAssertEqual(placed[0].rect.aspectRatio, 2.0, accuracy: 1e-9)
    }

    func testCanonicalBrulsDatasetAreaConservationNonOverlapAndSquarifiedAspectRatios() {
        // Canonical Bruls-Huizing-van Wijk paper example: [6, 6, 4, 3, 2, 2, 1] inside 600 x 400.
        let items: [TreemapItem<Int>] = [
            TreemapItem(id: 1, bytes: 600),
            TreemapItem(id: 2, bytes: 600),
            TreemapItem(id: 3, bytes: 400),
            TreemapItem(id: 4, bytes: 300),
            TreemapItem(id: 5, bytes: 200),
            TreemapItem(id: 6, bytes: 200),
            TreemapItem(id: 7, bytes: 100),
        ]
        let bounds = TreemapRect(x: 0, y: 0, width: 600, height: 400)
        let placed = TreemapLayoutRules.layout(items: items, in: bounds)

        XCTAssertEqual(placed.count, 7)

        let totalBytes = Double(items.reduce(0) { $0 + $1.bytes })
        let expectedTotalArea = bounds.area
        let actualTotalArea = placed.reduce(0.0) { $0 + $1.rect.area }
        XCTAssertEqual(actualTotalArea, expectedTotalArea, accuracy: 1e-6)

        for item in placed {
            XCTAssertGreaterThan(item.rect.width, 0)
            XCTAssertGreaterThan(item.rect.height, 0)
            XCTAssertGreaterThanOrEqual(item.rect.x, bounds.x - 1e-9)
            XCTAssertGreaterThanOrEqual(item.rect.y, bounds.y - 1e-9)
            XCTAssertLessThanOrEqual(item.rect.x + item.rect.width, bounds.x + bounds.width + 1e-9)
            XCTAssertLessThanOrEqual(item.rect.y + item.rect.height, bounds.y + bounds.height + 1e-9)

            let expectedArea = (Double(item.bytes) / totalBytes) * expectedTotalArea
            XCTAssertEqual(item.rect.area, expectedArea, accuracy: 1e-5)
            // Squarified algorithm (Bruls et al. Fig. 3): worst tile on [6,6,4,3,2,2,1] in 6x4 is 25/9 ≈ 2.78
            // (whereas slice-and-dice produces a thin 25 x 400 strip of aspect ratio 16.0).
            XCTAssertLessThan(item.rect.aspectRatio, 3.0)
        }
        XCTAssertEqual(placed[0].rect.aspectRatio, 1.5, accuracy: 1e-6)
        XCTAssertEqual(placed[6].rect.aspectRatio, 25.0 / 9.0, accuracy: 1e-6)

        assertPairwiseNonOverlapping(placed.map(\.rect))
    }

    func testSkewedSizesConserveAreaWithoutOverlapOrNaN() {
        let items: [TreemapItem<String>] = [
            TreemapItem(id: "huge", bytes: 1_000_000_000),
            TreemapItem(id: "large", bytes: 150_000_000),
            TreemapItem(id: "med", bytes: 25_000_000),
            TreemapItem(id: "small", bytes: 2_500_000),
            TreemapItem(id: "tiny1", bytes: 100_000),
            TreemapItem(id: "tiny2", bytes: 10_000),
            TreemapItem(id: "zero", bytes: 0),
        ]
        let bounds = TreemapRect(x: 0, y: 0, width: 800, height: 500)
        let placed = TreemapLayoutRules.layout(items: items, in: bounds)

        XCTAssertEqual(placed.count, 6)
        let actualArea = placed.reduce(0.0) { $0 + $1.rect.area }
        XCTAssertEqual(actualArea, bounds.area, accuracy: 1e-4)
        for p in placed {
            XCTAssertTrue(p.rect.x.isFinite && p.rect.y.isFinite)
            XCTAssertTrue(p.rect.width.isFinite && p.rect.height.isFinite)
            XCTAssertGreaterThan(p.rect.width, 0)
            XCTAssertGreaterThan(p.rect.height, 0)
        }
        assertPairwiseNonOverlapping(placed.map(\.rect))
    }

    // MARK: - Helpers

    private func assertPairwiseNonOverlapping(_ rects: [TreemapRect], file: StaticString = #filePath, line: UInt = #line) {
        for i in 0..<rects.count {
            for j in (i + 1)..<rects.count {
                let a = rects[i]
                let b = rects[j]
                let overlapW = min(a.x + a.width, b.x + b.width) - max(a.x, b.x)
                let overlapH = min(a.y + a.height, b.y + b.height) - max(a.y, b.y)
                if overlapW > 0 && overlapH > 0 {
                    XCTAssertLessThan(
                        overlapW * overlapH,
                        1e-6,
                        "Rects \(i) and \(j) overlap: \(a) vs \(b)",
                        file: file,
                        line: line
                    )
                }
            }
        }
    }
}
