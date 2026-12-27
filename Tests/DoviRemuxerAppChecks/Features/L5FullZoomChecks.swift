import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkL5FullZoom(frame: CapturedFrame, source: URL) async throws {
        let preferences = L5PreviewPreferences(), defaults = L5PreviewDefaults()
        preferences.prepare(source, defaults: defaults)
        preferences.setMode(.full, source: source)
        preferences.set(.init(zoom: 256, shadows: 0), source: source, full: true, defaults: defaults)
        let area = try frame.detectBars()
        let host = NSHostingView(rootView: L5PreviewView(frame: frame, area: .constant(area), source: source,
            preferences: preferences, defaults: defaults).preferredColorScheme(.dark))
        let window = testWindow(1100, 1000)
        defer { window.close() }
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        try await waitUntil { host.layoutSubtreeIfNeeded(); return firstView(NSScrollView.self, in: host)?.documentView != nil }
        let scroll = firstView(NSScrollView.self, in: host)!, clip = scroll.contentView
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw DoviRemuxerError("Cannot render Full L5 preview")
        }
        func pixels() -> (lines: Int, shading: Int) {
            var lines = 0, shading = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                          c.redComponent > c.greenComponent + 0.03,
                          c.greenComponent > c.blueComponent + 0.02 else { continue }
                    if min(c.redComponent - c.greenComponent, c.greenComponent - c.blueComponent) > 0.12 { lines += 1 }
                    else { shading += 1 }
                }
            }
            return (lines, shading)
        }
        for zoom in [256.0, 4, 256] {
            preferences.set(.init(zoom: zoom, shadows: 0), source: source, full: true, defaults: defaults)
            try await waitUntil {
                host.layoutSubtreeIfNeeded()
                let size = scroll.documentView!.frame.size
                let ratio = max(size.width / clip.bounds.width, size.height / clip.bounds.height)
                return abs(ratio - zoom) < zoom * 0.1
            }
            let size = scroll.documentView!.frame.size
            clip.scroll(to: CGPoint(x: (size.width - clip.bounds.width) / 2,
                y: max(0, Double(area.top) / Double(frame.video.height) * size.height - clip.bounds.height / 2)))
            scroll.reflectScrolledClipView(clip)
            try await snapshot(window, name: "l5-full-boundaries-\(Int(zoom))")
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let result = pixels()
            try expect(result.lines > 10 && result.shading > 100,
                       "Both the boundary line and shading remain visible at Full zoom \(zoom): \(result)")
        }
    }
}
