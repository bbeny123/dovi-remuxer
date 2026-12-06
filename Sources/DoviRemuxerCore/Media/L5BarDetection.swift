import Foundation

/// Pixel values are measured above nominal black; the caller owns the decoded buffer.
enum L5BarDetection {
    static func detect(width: Int, height: Int, threshold: Double, settings: L5DetectionSettings,
                       signalRange: Double = 255, signal: (Int, Int) -> Double) throws -> ActiveArea {
        let perThousand = Int((settings.pixelTolerance * 10).rounded())
        let rowTolerance = width * perThousand / 1000
        func blackRow(_ y: Int) -> Bool {
            var count = 0
            for x in 0..<width where signal(x, y) > threshold {
                count += 1
                if count > rowTolerance { return false }
            }
            return true
        }
        var area = ActiveArea()
        while area.top < height, blackRow(area.top) { area.top += 1 }
        guard area.top < height else { throw DoviRemuxerError(localized("Frame is too dark. Choose a brighter scene")) }
        while area.bottom < height - area.top - 1, blackRow(height - area.bottom - 1) { area.bottom += 1 }
        let rows = area.top..<(height - area.bottom), tolerance = rows.count * perThousand / 1000
        func blackColumn(_ x: Int) -> Bool {
            var count = 0
            for y in rows where signal(x, y) > threshold {
                count += 1
                if count > tolerance { return false }
            }
            return true
        }
        while area.left < width, blackColumn(area.left) { area.left += 1 }
        while area.right < width - area.left - 1, blackColumn(width - area.right - 1) { area.right += 1 }
        if settings.edgeRefinement > 0 && (settings.stableRefinement || settings.subBlackRefinement) {
            // Compare each candidate pass as a whole; never repeat a one-pixel correction.
            let initial = area, columns = initial.left..<(width - initial.right)
            let ratio = Double(settings.edgeThreshold) / 100
            func correction(length: Int, mean: (Int) -> Double, hasDetail: (Int) -> Bool) -> Int {
                guard length >= 3 else { return 0 }
                let first = mean(0)
                guard first > 0 || (settings.subBlackRefinement && first < threshold) else { return 0 }
                let second = mean(1)
                func stable(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= ratio * max(a, b) }
                let canRemoveOne = first < ratio * second
                let canRemoveTwo = settings.edgeRefinement == 2 && length >= 4
                guard canRemoveOne || canRemoveTwo else { return 0 }
                let third = mean(2)
                var count = 0
                if settings.stableRefinement, first > 0, canRemoveOne, stable(second, third) { return 1 }
                if canRemoveTwo, first < ratio * third, second < ratio * third {
                    let fourth = mean(3)
                    if settings.stableRefinement, first > 0, stable(third, fourth) { return 2 }
                    // Sparse encoding residue can stop the black scan even below black on average.
                    if settings.subBlackRefinement, max(first, second) < threshold,
                       max(first, second) < ratio * fourth { count = 2 }
                }
                if count == 0, settings.subBlackRefinement, canRemoveOne, first < threshold, first < ratio * third { count = 1 }
                // Only the sub-black exception needs this veto; stable-image corrections keep their original priority.
                if settings.protectBrightDetails {
                    for offset in 0..<count where hasDetail(offset) { return 0 }
                }
                return count
            }
            let brightThreshold = Double(settings.brightThreshold) / 100 * signalRange
            func hasDetail(_ indices: Range<Int>, value: (Int) -> Double) -> Bool {
                var run = 0
                for index in indices {
                    run = value(index) > brightThreshold ? run + 1 : 0
                    if run >= settings.brightRun { return true }
                }
                return false
            }
            func rowMean(_ y: Int) -> Double {
                var sum = 0.0
                for x in columns { sum += signal(x, y) }
                return max(0, sum / Double(columns.count))
            }
            func columnMean(_ x: Int) -> Double {
                var sum = 0.0
                for y in rows { sum += signal(x, y) }
                return max(0, sum / Double(rows.count))
            }
            if initial.top > 0 {
                area.top += correction(length: rows.count, mean: { rowMean(initial.top + $0) },
                    hasDetail: { offset in hasDetail(columns) { signal($0, initial.top + offset) } })
            }
            if initial.bottom > 0 {
                area.bottom += correction(length: rows.count, mean: { rowMean(height - initial.bottom - 1 - $0) },
                    hasDetail: { offset in hasDetail(columns) { signal($0, height - initial.bottom - 1 - offset) } })
            }
            if initial.left > 0 {
                area.left += correction(length: columns.count, mean: { columnMean(initial.left + $0) },
                    hasDetail: { offset in hasDetail(rows) { signal(initial.left + offset, $0) } })
            }
            if initial.right > 0 {
                area.right += correction(length: columns.count, mean: { columnMean(width - initial.right - 1 - $0) },
                    hasDetail: { offset in hasDetail(rows) { signal(width - initial.right - 1 - offset, $0) } })
            }
        }
        try area.validate(width: width, height: height)
        return area
    }
}
