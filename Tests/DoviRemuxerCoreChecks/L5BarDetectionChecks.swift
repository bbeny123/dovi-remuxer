import Foundation
@testable import DoviRemuxerCore

func checkL5BarDetection() throws {
    func detect(_ profile: [Double], edge: Int = 0, limit: Int = 2, percent: Int = 10, border: Int = 2,
                sparseFirst: Bool = false, stable: Bool = true, subBlack: Bool = true) throws -> ActiveArea {
        var settings = L5DetectionSettings(edgeRefinement: limit, edgeThreshold: percent, stableRefinement: stable, subBlackRefinement: subBlack)
        settings.pixelTolerance = 0
        return try L5BarDetection.detect(width: 12, height: 12, threshold: 1, settings: settings) { x, y in
            guard (border..<(12 - border)).contains(x), (border..<(12 - border)).contains(y) else { return 0 }
            let offset = [y - border, 11 - border - y, x - border, 11 - border - x][edge]
            if sparseFirst, offset == 0 {
                return (edge < 2 ? x : y) == border ? profile[0] * Double(12 - 2 * border) : 0
            }
            return offset < profile.count ? profile[offset] : 100
        }
    }
    let unchanged = ActiveArea(top: 2, bottom: 2, left: 2, right: 2)
    try expect(try detect([5, 100, 100], stable: false, subBlack: false) == unchanged
               && detect([0.2, 6, 9.5, 8.9], sparseFirst: true, stable: false).top == 3,
               "Both removal heuristics have independent switches")
    for edge in 0..<4 {
        var expected = unchanged
        switch edge { case 0: expected.top = 4; case 1: expected.bottom = 4; case 2: expected.left = 4; default: expected.right = 4 }
        try expect(try detect([5, 8, 100, 105], edge: edge) == expected,
                   "Two weak lines before stable image content are refined at every edge")
        try expect(try detect([5, 8, 100, 105], edge: edge, limit: 0) == unchanged
                   && detect([5, 8, 100, 105], edge: edge, limit: 1) == unchanged,
                   "Disabling refinement and limiting it to one pixel retain a two-pixel transition")
        try expect(try detect([0.2, 0.3, 6, 9], edge: edge, sparseFirst: true) == expected,
                   "Two sub-black-average lines can be removed before a changing image when two-pixel refinement is enabled")
        try expect(try detect([0.2, 0.3, 6, 9], edge: edge, limit: 1, sparseFirst: true) == unchanged
                   && detect([0.2, 0.3, 6, 9], edge: edge, sparseFirst: true, subBlack: false) == unchanged
                   && detect([0.2, 0.3, 6, 9], edge: edge, percent: 1, sparseFirst: true) == unchanged
                   && detect([0.2, 1.2, 30, 45], edge: edge, sparseFirst: true) == unchanged,
                   "The two-line exception respects its toggle, pixel limit, ratio and black threshold for both removed lines")
        switch edge { case 0: expected.top = 3; case 1: expected.bottom = 3; case 2: expected.left = 3; default: expected.right = 3 }
        try expect(try detect([0.2, 6, 9.5, 8.9], edge: edge, sparseFirst: true) == expected,
                   "A sub-black-average encoding fringe can lose one pixel before a changing real image, never two")
        try expect(try detect([1.2, 20, 30, 29], edge: edge, sparseFirst: true) == unchanged
                   && detect([0.2, 6, 9.5, 8.9], edge: edge, limit: 0, sparseFirst: true) == unchanged
                   && detect([0.2, 6, 9.5, 8.9], edge: edge, sparseFirst: true, subBlack: false) == unchanged,
                   "The single-fringe exception preserves stronger detail and respects disabled refinement")
    }
    try expect(try detect([5, 100, 90]).top == 3 && detect([5, 100, 89]).top == 2,
               "Retained lines may differ by at most ten percent of the brighter line")
    try expect(try detect([10, 100, 100]) == unchanged && detect([9.9, 100, 100]).top == 3,
               "A removed line must be strictly below ten percent of the retained image signal")
    try expect(try detect([5, 100, 85]) == unchanged && detect([5, 100, 85], percent: 20).top == 3,
               "The configured percentage also controls the retained-line stability check")
    try expect(try detect([20, 100, 100]) == unchanged && detect([20, 100, 100], percent: 25).top == 3,
               "The configured percentage controls weak-line acceptance")
    try expect(try detect([5, 8, 100, 105], limit: 1) == unchanged,
               "A two-pixel transition cannot be removed by repeating a one-pixel correction")
    try expect(try detect([5, 100, 100], border: 0) == ActiveArea(),
               "Refinement never invents a bar at a frame edge with no detected margin")
    try expect(try detect([5, 0, 100, 250]) == unchanged,
               "Anora-like alternating weak rows before an unstable interior retain the original boundary")
    func detail(edge: Int, subBlack: Bool = false, protected: Bool = true, run: Int = 4, threshold: Int = 5,
                fragmented: Bool = false, twoLines: Bool = false, scale: Double = 1) throws -> ActiveArea {
        let settings = L5DetectionSettings(stableRefinement: !subBlack, subBlackRefinement: subBlack,
            protectBrightDetails: protected, brightRun: run, brightThreshold: threshold)
        return try L5BarDetection.detect(width: 64, height: 64, threshold: scale, settings: settings, signalRange: 255 * scale) { x, y in
            guard (2..<62).contains(x), (2..<62).contains(y) else { return 0 }
            let offset = [y - 2, 61 - y, x - 2, 61 - x][edge], along = (edge < 2 ? x : y) - 2
            if twoLines, offset == 0 { return (along == 0 ? 2 : 0) * scale }
            let line = offset - (twoLines ? 1 : 0)
            if line == 0 {
                let bright = fragmented ? along < 8 && along.isMultiple(of: 2) : along < 4
                return (bright ? (subBlack ? 4 : 32) : (subBlack ? 0 : 1)) * scale
            }
            return (line == 1 ? (subBlack ? 6 : 80) : line == 2 ? (subBlack ? 9.5 : 82) : 100) * scale
        }
    }
    for edge in 0..<4 {
        var refined = unchanged
        switch edge { case 0: refined.top = 3; case 1: refined.bottom = 3; case 2: refined.left = 3; default: refined.right = 3 }
        try expect(try detail(edge: edge) == refined && detail(edge: edge, protected: false) == refined,
                   "Stable-image refinement has priority over the bright-detail veto")
        try expect(try detail(edge: edge, subBlack: true, threshold: 1) == unchanged
                   && detail(edge: edge, subBlack: true, protected: false, threshold: 1) == refined
                   && detail(edge: edge, subBlack: true, threshold: 1, fragmented: true) == refined
                   && detail(edge: edge, subBlack: true, run: 5, threshold: 1) == refined
                   && detail(edge: edge, subBlack: true, threshold: 2) == refined
                   && detail(edge: edge, subBlack: true, threshold: 1, scale: 257) == unchanged,
                   "Contiguous bright details veto sub-black refinement on every edge; isolated pixels do not; length, brightness and normalized HDR range are respected")
        switch edge { case 0: refined.top = 4; case 1: refined.bottom = 4; case 2: refined.left = 4; default: refined.right = 4 }
        try expect(try detail(edge: edge, subBlack: true, threshold: 1, twoLines: true) == unchanged
                   && detail(edge: edge, subBlack: true, protected: false, threshold: 1, twoLines: true) == refined,
                   "A bright detail in the second candidate line vetoes the entire two-pixel exception")
    }
    print("PASS: bounded L5 edge refinement, all four edges, relative thresholds and stable retained content")
}
