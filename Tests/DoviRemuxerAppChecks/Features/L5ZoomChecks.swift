import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkL5Zoom() async throws {
        var zoom = 2.0, modifiers: [L5ZoomModifier] = [.command, .option], cursor = true
        func preview() -> some View {
            L5ZoomScrollView(zoom: Binding(get: { zoom }, set: { zoom = $0 }), scale: 1,
                imageSize: CGSize(width: 2000, height: 1500), range: 1...8, modifiers: modifiers,
                cursorAnchored: cursor, preserveEdges: true) { factor in
                Color.black.frame(width: 2000 * factor, height: 1500 * factor)
            }
        }
        let host = NSHostingView(rootView: preview())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host; window.orderBack(nil)
        func find(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first
        }
        try await waitUntil { host.layoutSubtreeIfNeeded(); return find(host)?.documentView?.frame.width == 4000 }
        let scroll = find(host)!, clip = scroll.contentView
        // Keep the viewport fixed while measuring the effect of zoom alone.
        scroll.scrollerStyle = .overlay
        scroll.tile()
        scroll.layoutSubtreeIfNeeded()
        func refresh() async throws {
            host.rootView = preview()
            try await waitUntil { host.layoutSubtreeIfNeeded(); return abs(scroll.documentView!.frame.width - 2000 * zoom) < 1 }
        }
        func imagePoint(_ point: CGPoint) -> CGPoint {
            CGPoint(x: (clip.bounds.minX + point.x) / zoom, y: (clip.bounds.minY + point.y) / zoom)
        }
        func imageCenter() -> CGPoint { imagePoint(CGPoint(x: clip.bounds.width / 2, y: clip.bounds.height / 2)) }
        func close(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) < 1 && abs(a.y - b.y) < 1 }
        clip.scroll(to: CGPoint(x: 900, y: 600))
        scroll.reflectScrolledClipView(clip)
        let before = imageCenter()
        zoom = 3; try await refresh()
        try expect(close(imageCenter(), before), "Slider zoom preserves the visible image center after panning: \(before) → \(imageCenter())")
        clip.scroll(to: CGPoint(x: 0, y: 600)); zoom = 4; try await refresh()
        try expect(clip.bounds.minX == 0, "Slider zoom preserves a visible image edge")
        clip.scroll(to: CGPoint(x: scroll.documentView!.frame.width - clip.bounds.width, y: 600))
        zoom = 3; try await refresh()
        try expect(abs(clip.bounds.maxX - scroll.documentView!.frame.width) < 1, "Slider zoom preserves the opposite image edge")
        clip.scroll(to: CGPoint(x: 900, y: 600))
        func wheel(_ flags: CGEventFlags) throws -> NSEvent {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 20, wheel2: 0, wheel3: 0)
            else { throw DoviRemuxerError("Cannot create a zoom wheel event") }
            cg.flags = flags
            // NSEvent has no window for a synthetic CGEvent; its location is interpreted in window coordinates.
            let point = clip.convert(CGPoint(x: clip.bounds.minX + 200, y: clip.bounds.minY + 150), to: nil)
            cg.location = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
            guard let event = NSEvent(cgEvent: cg) else { throw DoviRemuxerError("Cannot read a zoom wheel event") }
            return event
        }
        for flag: CGEventFlags in [.maskCommand, .maskAlternate] {
            let event = try wheel(flag), p = clip.convert(event.locationInWindow, from: nil)
            let anchor = CGPoint(x: p.x - clip.bounds.minX, y: p.y - clip.bounds.minY)
            try expect(clip.bounds.size.width > anchor.x && anchor.x > 0 && clip.bounds.size.height > anchor.y && anchor.y > 0,
                       "The native zoom event targets a point inside the image")
            let before = imagePoint(anchor), previous = zoom
            scroll.scrollWheel(with: event)
            try expect(zoom > previous && close(imagePoint(anchor), before), "Either configured modifier zooms around the pointer")
        }
        cursor = false; zoom = 3; try await refresh()
        clip.scroll(to: CGPoint(x: 900, y: 600))
        let centered = imageCenter()
        scroll.scrollWheel(with: try wheel(.maskCommand))
        try expect(close(imageCenter(), centered), "Four-corner wheel zoom preserves the visible center instead of following the pointer")
        let previous = zoom
        scroll.scrollWheel(with: try wheel([]))
        try expect(zoom == previous, "Unmodified scrolling pans without changing zoom")
        modifiers = []; try await refresh()
        scroll.scrollWheel(with: try wheel(.maskCommand))
        try expect(zoom == previous, "An empty modifier selection disables wheel zoom")
        print("✓ L5 zoom: panned center, both edges, cursor anchoring, alternative modifiers and native scrolling.")
    }
}
