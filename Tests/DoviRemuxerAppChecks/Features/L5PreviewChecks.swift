import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkL5InfoScrolling(context: RemuxModel, source: URL, window: NSWindow) async throws {
        let preferences = context.l5Preview, defaults = context.configuration.l5Preview
        let savedMode = preferences.mode(source)
        let savedCorner = preferences.value(source, full: false, defaults: defaults)
        let savedFull = preferences.value(source, full: true, defaults: defaults)
        defer {
            preferences.set(savedCorner, source: source, full: false, defaults: defaults)
            preferences.set(savedFull, source: source, full: true, defaults: defaults)
            preferences.setMode(savedMode, source: source)
        }
        preferences.set(.init(zoom: 32, shadows: 0), source: source, full: false, defaults: defaults)
        preferences.set(.init(zoom: 256, shadows: 0), source: source, full: true, defaults: defaults)
        let host = window.contentView!
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        func picker(_ view: NSView) -> NSSegmentedControl? {
            if let picker = view as? NSSegmentedControl, picker.segmentCount == 6 { return picker }
            return view.subviews.lazy.compactMap(picker).first
        }
        for (index, mode) in L5PreviewPreferences.Mode.allCases.enumerated() {
            preferences.setMode(mode, source: source)
            try await waitUntil { host.layoutSubtreeIfNeeded(); return picker(host)?.selectedSegment == index }
            guard let field = controlElement(host, title: "Top", role: .textField) else { throw DoviRemuxerError("Missing L5 margin field") }
            let before = controlFrame(field)
            guard let outer = scrollViews(host).first(where: {
                window.convertToScreen($0.convert($0.bounds, to: nil)).contains(NSPoint(x: before.midX, y: before.midY))
            }), let document = outer.documentView else { throw DoviRemuxerError("Missing Info L5 outer scroll area") }
            try expect(document.bounds.height <= outer.contentSize.height + 1,
                       "Zoomed \(mode.title) stays inside the preview instead of enlarging the Info page: \(document.bounds.height) > \(outer.contentSize.height)")
            guard let inner = scrollViews(document).first else { throw DoviRemuxerError("Missing L5 image scroll area") }
            let imageOrigin = inner.contentView.bounds.origin, pageOrigin = outer.contentView.bounds.origin
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -90, wheel2: 0, wheel3: 0),
                  let event = NSEvent(cgEvent: cg) else { throw DoviRemuxerError("Cannot create L5 scroll event") }
            inner.scrollWheel(with: event)
            try await waitUntil { inner.contentView.bounds.origin != imageOrigin }
            try expect(outer.contentView.bounds.origin == pageOrigin && abs(controlFrame(field).midY - before.midY) < 1,
                       "Scrolling \(mode.title) moves pixels while the L5 controls stay fixed")
            if mode == .full { try await snapshot(window, name: "l5-full-zoom") }
        }
    }

    @MainActor static func checkL5PreviewLayout(frame: CapturedFrame, source: URL) async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let preferences = L5PreviewPreferences()
        let host = NSHostingView(rootView: L5PreviewView(frame: frame, area: .constant(ActiveArea()), source: source,
            preferences: preferences, defaults: L5PreviewDefaults()))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        func topField() throws -> NSRect {
            guard let field = controlElement(host, title: "Top", role: .textField) else { throw DoviRemuxerError("Missing L5 Top field") }
            return window.convertFromScreen(controlFrame(field))
        }
        let before = try topField()
        try expect(before.midY > 550, "L5 controls stay at the top before the preview image is decoded: \(before)")
        try await waitUntil { controlElement(host, title: "Top Left", role: .scrollArea) != nil }
        host.layoutSubtreeIfNeeded()
        try expect(abs(try topField().midY - before.midY) < 1, "Decoding the preview cannot move L5 controls")
        func picker(_ view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl, control.segmentCount == 6 { return control }
            return view.subviews.lazy.compactMap(picker).first
        }
        guard let modes = picker(host) else { throw DoviRemuxerError("Missing L5 preview modes") }
        modes.selectedSegment = 3
        modes.sendAction(modes.action, to: modes.target)
        try expect(preferences.mode(source) == .topRight, "Choosing a corner updates the shared source preview preference")
        let reopened = NSHostingView(rootView: L5PreviewView(frame: frame, area: .constant(ActiveArea()), source: source,
            preferences: preferences, defaults: L5PreviewDefaults()))
        window.contentView = reopened
        try await waitUntil { reopened.layoutSubtreeIfNeeded(); return picker(reopened)?.selectedSegment == 3 }
        try expect(preferences.mode(source) == .topRight, "A newly opened preview restores the exact corner selected in the other workspace")
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        preferences.set(.init(zoom: 4, shadows: 0), source: source, full: true, defaults: L5PreviewDefaults())
        preferences.setMode(.full, source: source)
        try await waitUntil {
            reopened.layoutSubtreeIfNeeded()
            return picker(reopened)?.selectedSegment == 0 && scrollViews(reopened).count == 1
                && (scrollViews(reopened).first?.documentView?.frame.width ?? 0) > 1000
        }
        let full = scrollViews(reopened)[0], clip = full.contentView, document = full.documentView!
        clip.scroll(to: CGPoint(x: document.frame.width * 0.35 - clip.bounds.width / 2,
                               y: document.frame.height * 0.64 - clip.bounds.height / 2))
        full.reflectScrolledClipView(clip)
        func center(_ scroll: NSScrollView) -> CGPoint {
            CGPoint(x: scroll.contentView.bounds.midX / scroll.documentView!.frame.width,
                    y: scroll.contentView.bounds.midY / scroll.documentView!.frame.height)
        }
        let panned = center(full)
        preferences.setMode(.corners, source: source)
        try await waitUntil { reopened.layoutSubtreeIfNeeded(); return scrollViews(reopened).count == 4 }
        preferences.setMode(.full, source: source)
        try await waitUntil {
            reopened.layoutSubtreeIfNeeded()
            guard scrollViews(reopened).count == 1 else { return false }
            let restored = center(scrollViews(reopened)[0])
            return abs(restored.x - panned.x) < 0.0001 && abs(restored.y - panned.y) < 0.0001
        }
        preferences.setMode(.corners, source: source)
        for swap in [false, true] {
            var defaults = L5PreviewDefaults(); defaults.swapBoundaryClicks = swap
            let preview = NSHostingView(rootView: L5PreviewView(frame: frame, area: .constant(try frame.detectBars()), source: source,
                preferences: preferences, defaults: defaults))
            window.contentView = preview
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
            try await waitUntil { window.isKeyWindow && controlElement(preview, title: "Top Left", role: .scrollArea) != nil }
            preview.layoutSubtreeIfNeeded()
            guard let bitmap = preview.bitmapImageRepForCachingDisplay(in: preview.bounds) else { throw DoviRemuxerError("Cannot render L5 boundaries") }
            func orangePixels() -> Int {
                preview.cacheDisplay(in: preview.bounds, to: bitmap)
                var count = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                        if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                           color.redComponent > 0.08 && color.redComponent > color.greenComponent * 1.25
                            && color.greenComponent > color.blueComponent * 1.5 { count += 1 }
                    }
                }
                return count
            }
            func clickCorner(_ title: String, secondary: Bool, modifiers: NSEvent.ModifierFlags = []) async throws {
                if !NSApp.isActive || !window.isKeyWindow {
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                }
                // Wait for activation and for AppKit to reset the previous click.
                try await waitUntil {
                    guard NSApp.isActive, window.isKeyWindow else { return false }
                    let clicks = preview.gestureRecognizers.compactMap { $0 as? NSClickGestureRecognizer }
                    return clicks.count >= 2 && clicks.allSatisfy { $0.state == .possible }
                }
                guard let corner = controlElement(preview, title: title, role: .scrollArea) else { throw DoviRemuxerError("Missing L5 corner") }
                let bounds = controlFrame(corner)
                let point = window.convertPoint(fromScreen: NSPoint(x: bounds.midX + 10, y: bounds.midY + 10))
                // This preview installs window-level recognizers. Deliver synthetic pairs to that window.
                click(window, at: point, secondary: secondary, modifiers: modifiers)
            }
            func checked() -> Bool {
                controlElement(preview, title: "Boundaries", role: .checkBox).flatMap {
                    controlAttribute($0, "accessibilityValue") as? NSNumber
                }?.boolValue == true
            }
            try await waitUntil { checked() && orangePixels() > 0 }
            let full = orangePixels()
            try await clickCorner("Top Left", secondary: swap)
            try await waitUntil { !checked() && orangePixels() < full / 2 }
            try expect(orangePixels() > 0, "The shading action retains the orange lines in all corners")
            try await snapshot(window, name: "l5-boundaries-lines")
            try await clickCorner("Bottom Right", secondary: swap)
            try await waitUntil { checked() && orangePixels() > full * 9 / 10 }
            try await clickCorner("Top Left", secondary: !swap)
            try await waitUntil { !checked() && orangePixels() == 0 }
            try await clickCorner("Bottom Right", secondary: !swap)
            try await waitUntil { checked() && orangePixels() > full * 9 / 10 }
            try await clickCorner("Top Left", secondary: swap)
            try await waitUntil { !checked() && orangePixels() > 0 && orangePixels() < full / 2 }
            try await clickCorner("Bottom Right", secondary: !swap)
            try await waitUntil { !checked() && orangePixels() == 0 }
            try await snapshot(window, name: "l5-boundaries-hidden")
            try await clickCorner("Top Left", secondary: swap)
            try await waitUntil { checked() && orangePixels() > full * 9 / 10 }
            try await clickCorner("Top Left", secondary: false, modifiers: .control)
            try await waitUntil { !checked() && (swap ? orangePixels() > 0 : orangePixels() == 0) }
            try await clickCorner("Bottom Right", secondary: false, modifiers: .control)
            try await waitUntil { checked() && orangePixels() > full * 9 / 10 }
            try await pressControl("Boundaries", in: window, role: .checkBox)
            try await waitUntil { !checked() && orangePixels() == 0 }
            try await pressControl("Boundaries", in: window, role: .checkBox)
            try await waitUntil { checked() && orangePixels() > full * 9 / 10 }
        }
    }

    @MainActor static func checkL5Preview(root: URL) async throws {
        try await checkL5Zoom()
        let preferences = L5PreviewPreferences(), a = root.appendingPathComponent("preview-a.mkv"), b = root.appendingPathComponent("preview-b.mkv")
        var defaults = L5PreviewDefaults()
        defaults.fullZoom = 2; defaults.cornerZoom = 6
        defaults.shadows = 20
        preferences.prepare(a, defaults: defaults)
        preferences.setMode(.full, source: a)
        preferences.setMode(.bottomRight, source: b)
        try expect(preferences.mode(a) == .full && preferences.mode(b) == .bottomRight,
                   "Each source retains its exact preview mode independently of other inputs")
        preferences.set(.init(zoom: 8, shadows: 55), source: a, full: false, defaults: defaults)
        preferences.prepare(b, defaults: defaults)
        try expect(preferences.value(a, full: false, defaults: defaults).zoom == 8
                   && preferences.value(a, full: false, defaults: defaults).shadows == 55
                   && preferences.value(a, full: true, defaults: defaults).shadows == 55
                   && preferences.value(b, full: false, defaults: defaults).shadows == 20
                   && preferences.value(a, full: true, defaults: defaults).zoom == 2,
                   "Shadows is shared across modes of one input while zoom and other inputs stay independent")
        defaults.shadows = 30
        let c = root.appendingPathComponent("preview-c.mkv")
        preferences.prepare(c, defaults: defaults)
        try expect(preferences.value(b, full: false, defaults: defaults).shadows == 20
                   && preferences.value(c, full: false, defaults: defaults).shadows == 30,
                   "New defaults apply to new sources without changing an existing session")
        defaults.perSource = false
        preferences.prepare(a, defaults: defaults)
        try expect(preferences.mode(a) == .full && preferences.mode(b) == .bottomRight && preferences.mode(c) == .corners,
                   "Preview mode remains per-source when Shadows and Zoom use shared session memory")
        preferences.set(.init(zoom: 3, shadows: 40), source: a, full: true, defaults: defaults)
        try expect(preferences.value(b, full: true, defaults: defaults).zoom == 3
                   && preferences.value(b, full: true, defaults: defaults).shadows == 40
                   && preferences.value(b, full: false, defaults: defaults).shadows == 40
                   && preferences.value(b, full: false, defaults: defaults).zoom == 6,
                   "Shared memory follows Shadows across inputs and modes while retaining separate Full and corner zoom")
        defaults.perSource = true
        try expect(preferences.value(a, full: false, defaults: defaults).shadows == 55,
                   "Switching back to per-source memory restores its session values")

        try expect(!defaults.swapBoundaryClicks, "Boundary mouse buttons use the default actions initially")
        defaults.swapBoundaryClicks = true
        defaults.zoomModifiers = [.command, .option]
        var configuration = Configuration(); configuration.l5Preview = defaults
        let config = root.appendingPathComponent("preview-settings.json")
        try configuration.save(to: config)
        let restored = try Configuration.load(from: config)
        let fresh = L5PreviewPreferences()
        fresh.prepare(a, defaults: restored.l5Preview)
        try expect(fresh.mode(a) == .corners && restored.l5Preview.perSource && restored.l5Preview.swapBoundaryClicks
                   && restored.l5Preview.zoomModifiers == [.command, .option]
                   && fresh.value(a, full: false, defaults: restored.l5Preview).zoom == 6
                   && fresh.value(a, full: false, defaults: restored.l5Preview).shadows == 30,
                   "Starting values and boundary click behavior survive restart, never session source adjustments or preview mode")
        configuration.l5Preview.shadows = -1
        do { try configuration.save(to: config); throw DoviRemuxerError("Invalid preview defaults were saved") }
        catch let error as DoviRemuxerError { try expect(error.message.contains("L5 preview:"), "Invalid preview defaults cannot overwrite configuration") }

        let image = root.appendingPathComponent("preview-shadows.png")
        let pixels: [UInt8] = [0,0,0,255, 4,4,4,255, 32,32,32,255, 255,255,255,255]
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let cg = CGImage(width: 4, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 16,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let destination = CGImageDestinationCreateWithURL(image as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, cg, nil)
        try expect(CGImageDestinationFinalize(destination), "The shadow renderer has a real PNG fixture")
        let stamp = try FileStamp(image), renderer = L5PreviewRenderer()
        guard let original = await renderer.image(image, shadows: 0) else { throw DoviRemuxerError("Cannot decode L5 preview") }
        guard let bright = await renderer.image(image, shadows: 100) else { throw DoviRemuxerError("Cannot brighten L5 preview") }
        guard let reset = await renderer.image(image, shadows: 0) else { throw DoviRemuxerError("Cannot reset L5 preview") }
        func rgba(_ image: CGImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 16)
            bytes.withUnsafeMutableBytes { buffer in
                let context = CGContext(data: buffer.baseAddress, width: 4, height: 1, bitsPerComponent: 8, bytesPerRow: 16,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.draw(image, in: CGRect(x: 0, y: 0, width: 4, height: 1))
            }
            return bytes
        }
        let baseline = rgba(original), enhanced = rgba(bright)
        try expect(baseline == pixels && rgba(reset) == pixels, "Shadows 0 and reset display the original pixels exactly")
        try expect(enhanced[0] == 0 && enhanced[4] > baseline[4] && enhanced[8] > baseline[8] && enhanced[12] == 255,
                   "Shadows exposes dark pixels while keeping black black and white white")
        try expect(try FileStamp(image) == stamp, "Preview adjustments never rewrite the captured image")
        print("✓ L5 preview: source/shared session memory, separate modes, saved defaults and real shadow rendering.")
    }
}
