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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 1000),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        func find(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first
        }
        try await waitUntil { host.layoutSubtreeIfNeeded(); return find(host)?.documentView != nil }
        let scroll = find(host)!, clip = scroll.contentView
        guard var bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw DoviRemuxerError("Cannot render Full L5 preview")
        }
        let captureScreen = CGPreflightScreenCaptureAccess()
        let screenshot = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("l5-full-boundaries-screen.png")
        defer { try? FileManager.default.removeItem(at: screenshot) }
        if !captureScreen { print("Screen recording unavailable: Full L5 checks cover offscreen rendering only") }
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
        for zoom in [256.0, 4, 16, 64, 256] {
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
            if captureScreen {
                // Cached view drawing can succeed while the actual Canvas layer is absent onscreen.
                let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), screenshot.path]
                try capture.run(); capture.waitUntilExit()
                guard capture.terminationStatus == 0,
                      let captured = NSBitmapImageRep(data: try Data(contentsOf: screenshot)) else {
                    throw DoviRemuxerError("Cannot capture the Full L5 test window")
                }
                bitmap = captured
            } else { host.cacheDisplay(in: host.bounds, to: bitmap) }
            let result = pixels()
            print("Full boundaries at \(zoom): lines=\(result.lines), shading=\(result.shading), document=\(size)")
            try expect(result.lines > 10 && result.shading > 100,
                       "Both the boundary line and shading remain visible at Full zoom \(zoom)")
        }
    }
}
