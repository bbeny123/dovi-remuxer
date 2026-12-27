import AppKit
import SwiftUI
import DoviRemuxerCore

struct L5PreviewView: View {
    let frame: CapturedFrame
    @Binding var area: ActiveArea
    let source: URL
    let preferences: L5PreviewPreferences
    let defaults: L5PreviewDefaults
    var detected = true
    var issue: String?
    private var areaError: String? {
        do { try area.validate(width: frame.video.width, height: frame.video.height, includeL5Prefix: false); return nil }
        catch { return error.localizedDescription }
    }
    private var notice: String? {
        if let message = areaError ?? issue { return message }
        return detected ? nil : localized("L5 not detected. Try another frame or enter margins")
    }
    private let cornerTitles = [localized("Top Left"), localized("Top Right"), localized("Bottom Left"), localized("Bottom Right")]
    private var mode: L5PreviewPreferences.Mode { preferences.mode(source) }
    @State private var decodedImage: CGImage?
    @State private var renderer = L5PreviewRenderer()
    private struct RenderKey: Hashable { let image: URL; let shadows: Double }
    private enum Boundaries { case full, lines, hidden }
    @State private var boundaries = Boundaries.full
    private var adjustments: Binding<L5PreviewPreferences.Adjustment> {
        adjustments(full: mode == .full)
    }
    private func adjustments(full: Bool) -> Binding<L5PreviewPreferences.Adjustment> {
        Binding(get: { preferences.value(source, full: full, defaults: defaults) },
                set: { preferences.set($0, source: source, full: full, defaults: defaults) })
    }
    private var zoomSlider: Binding<Double> {
        guard mode == .full else { return adjustments.zoom }
        // Keep small magnifications easy to select across the wider Full range.
        return Binding(get: { log2(adjustments.wrappedValue.zoom) },
                       set: { adjustments.wrappedValue.zoom = pow(2, $0) })
    }
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                margin(localized("Top"), $area.top); margin(localized("Bottom"), $area.bottom)
                margin(localized("Left"), $area.left); margin(localized("Right"), $area.right)
                Spacer()
                Picker(localized("L5 preview"), selection: Binding(get: { mode }, set: { preferences.setMode($0, source: source) })) {
                    ForEach(L5PreviewPreferences.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().controlSize(.small).frame(width: 550, alignment: .trailing)
            }
            HStack {
                Text(localized("Frame: \((try? MediaTime.timestamp(frame.seconds)) ?? "—") · \(frame.video.width) × \(frame.video.height)")).font(.caption.weight(.medium))
                if let notice {
                    Text(notice).font(.caption).foregroundStyle(areaError == nil ? .orange : .red).lineLimit(1)
                        .help(areaError ?? issue ?? "")
                }
                Spacer()
                Text(localized("Zoom")).font(.caption)
                Slider(value: zoomSlider, in: mode == .full ? 0...log2(L5PreviewDefaults.fullZoomRange.upperBound) : L5PreviewDefaults.cornerZoomRange).frame(width: 120)
                    .accessibilityLabel(localized(mode == .full ? "L5 full-frame zoom" : "L5 corner zoom"))
                Text(localized("Shadows")).font(.caption)
                Slider(value: adjustments.shadows, in: 0...100).frame(width: 100)
                    .accessibilityLabel(localized("L5 preview shadows"))
                    .help(localized("Brighten dark pixels to inspect edges. 0 shows the original image. Does not affect L5 detection or output."))
                Toggle(localized("Boundaries"), isOn: Binding(get: { boundaries == .full }, set: { boundaries = $0 ? .full : .hidden }))
                    .toggleStyle(.checkbox).font(.caption)
                    .help(defaults.swapBoundaryClicks
                          ? localized("Right-click the preview to toggle shading. Left-click hides boundaries. Either click restores hidden boundaries.")
                          : localized("Left-click the preview to toggle shading. Right-click hides boundaries. Either click restores hidden boundaries."))
            }
            if let warning = frame.previewWarning { Text(warning).font(.caption).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading) }
            if let image = decodedImage {
                let area = boundedArea(image)
                Group {
                    if mode != .full {
                        let points = [CGPoint(x: area.left, y: area.top), CGPoint(x: image.width - area.right, y: area.top),
                                      CGPoint(x: area.left, y: image.height - area.bottom), CGPoint(x: image.width - area.right, y: image.height - area.bottom)]
                        if let index = mode.cornerIndex {
                            GeometryReader { _ in
                                cornerImage(image, point: points[index], radius: 64)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        } else { cornerGrid(image, points: points) }
                    } else {
                        GeometryReader { geometry in
                            let fit = min(geometry.size.width / Double(image.width), geometry.size.height / Double(image.height))
                            zoomImage(image, viewport: CGRect(x: 0, y: 0, width: image.width, height: image.height), scale: fit, full: true)
                        }
                    }
                }.background(L5PreviewClicks { secondary in
                    if secondary != defaults.swapBoundaryClicks {
                        boundaries = boundaries == .hidden ? .full : .hidden
                    } else {
                        boundaries = boundaries == .full ? .lines : .full
                    }
                })
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { preferences.prepare(source, defaults: defaults) }
        .onChange(of: source) { preferences.prepare(source, defaults: defaults) }
        .onChange(of: defaults.perSource) { preferences.prepare(source, defaults: defaults) }
        .task(id: RenderKey(image: frame.image, shadows: adjustments.wrappedValue.shadows)) {
            let image = await renderer.image(frame.image, shadows: adjustments.wrappedValue.shadows)
            guard !Task.isCancelled else { return }
            decodedImage = image
        }
    }
    private func cornerGrid(_ image: CGImage, points: [CGPoint]) -> some View {
        GeometryReader { geometry in
            VStack(spacing: 10) {
                ForEach(0..<2, id: \.self) { row in
                    HStack(spacing: 10) {
                        ForEach(0..<2, id: \.self) { column in
                            let index = row * 2 + column
                            cornerImage(image, point: points[index], radius: 32)
                                .frame(maxWidth: .infinity).accessibilityLabel(cornerTitles[index])
                        }
                    }.frame(height: max(0, (geometry.size.height - 10) / 2))
                }
            }
        }
    }
    private func cornerImage(_ image: CGImage, point: CGPoint, radius: Double) -> some View {
        zoomImage(image, viewport: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
    }
    private func zoomImage(_ image: CGImage, viewport: CGRect, scale: Double = 1, full: Bool = false) -> some View {
        L5ZoomScrollView(zoom: adjustments(full: full).zoom, scale: scale, imageSize: viewport.size,
                         range: full ? L5PreviewDefaults.fullZoomRange : L5PreviewDefaults.cornerZoomRange,
                         modifiers: defaults.zoomModifiers, cursorAnchored: mode != .corners, preserveEdges: full,
                         center: full ? Binding(get: { preferences.fullCenter(source) },
                             set: { preferences.setFullCenter($0, source: source) }) : .constant(nil)) { zoom in
            pixelImage(image, viewport: viewport, zoom: zoom)
        }.id(source)
    }
    private func margin(_ title: String, _ value: Binding<Int>) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField("0", value: value, format: .number.grouping(.never)).frame(width: 50).accessibilityLabel(title)
        }
    }
    private func pixelImage(_ image: CGImage, viewport: CGRect, zoom: Double) -> some View {
        let visible = viewport.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ZStack(alignment: .topLeading) {
            Color.gray.opacity(0.15)
            if let crop = image.cropping(to: visible) {
                Image(decorative: crop, scale: 1).resizable().interpolation(.none)
                    .frame(width: visible.width * zoom, height: visible.height * zoom)
                    .offset(x: (visible.minX - viewport.minX) * zoom, y: (visible.minY - viewport.minY) * zoom)
            }
        }.frame(width: viewport.width * zoom, height: viewport.height * zoom)
            .overlay(alignment: .topLeading) {
                if boundaries != .hidden, zoom > 0 {
                    let size = CGSize(width: viewport.width * zoom, height: viewport.height * zoom)
                    let bounds = CGRect(origin: .zero, size: size)
                    let area = boundedArea(image)
                    let active = CGRect(x: (Double(area.left) - viewport.minX) * zoom, y: (Double(area.top) - viewport.minY) * zoom,
                                        width: Double(image.width - area.left - area.right) * zoom,
                                        height: Double(image.height - area.top - area.bottom) * zoom)
                    let inside = active.intersection(bounds)
                    let shades = [
                        CGRect(x: 0, y: 0, width: size.width, height: inside.minY),
                        CGRect(x: 0, y: inside.maxY, width: size.width, height: size.height - inside.maxY),
                        CGRect(x: 0, y: inside.minY, width: inside.minX, height: inside.height),
                        CGRect(x: inside.maxX, y: inside.minY, width: size.width - inside.maxX, height: inside.height)
                    ]
                    let edges = [
                        CGRect(x: active.minX - 0.5, y: active.minY - 0.5, width: active.width + 1, height: 1),
                        CGRect(x: active.minX - 0.5, y: active.maxY - 0.5, width: active.width + 1, height: 1),
                        CGRect(x: active.minX - 0.5, y: active.minY - 0.5, width: 1, height: active.height + 1),
                        CGRect(x: active.maxX - 0.5, y: active.minY - 0.5, width: 1, height: active.height + 1)
                    ]
                    // Solid rectangles avoid rasterizing one enormous Canvas at high Full zoom.
                    ZStack(alignment: .topLeading) {
                        if boundaries == .full {
                            ForEach(shades.indices, id: \.self) { index in
                                let rect = shades[index]
                                Color.orange.opacity(0.18).frame(width: rect.width, height: rect.height)
                                    .offset(x: rect.minX, y: rect.minY)
                            }
                        }
                        ForEach(edges.indices, id: \.self) { index in
                            let rect = edges[index].intersection(bounds)
                            if !rect.isNull {
                                Color.orange.frame(width: rect.width, height: rect.height)
                                    .offset(x: rect.minX, y: rect.minY)
                            }
                        }
                    }.frame(width: size.width, height: size.height, alignment: .topLeading).allowsHitTesting(false)
                }
            }.clipped()
    }
    private func boundedArea(_ image: CGImage) -> ActiveArea {
        let top = min(max(area.top, 0), image.height - 1), left = min(max(area.left, 0), image.width - 1)
        return ActiveArea(top: top, bottom: min(max(area.bottom, 0), image.height - top - 1),
                          left: left, right: min(max(area.right, 0), image.width - left - 1))
    }
}

private struct L5PreviewClicks: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let action: (Bool) -> Void

    func makeNSView(context: Context) -> ClickArea { ClickArea() }
    func updateNSView(_ view: ClickArea, context: Context) {
        view.action = action
        for click in view.clicks { click.isEnabled = isEnabled }
    }
    static func dismantleNSView(_ view: ClickArea, coordinator: Void) { view.detach() }

    final class ClickArea: NSView, NSGestureRecognizerDelegate {
        var action: (Bool) -> Void = { _ in }
        private var controlClick = false
        lazy var clicks: [NSClickGestureRecognizer] = [1, 2].map { mask in
            let click = NSClickGestureRecognizer(target: self, action: #selector(clicked(_:)))
            click.buttonMask = mask
            click.delegate = self
            return click
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            // The background's immediate parent does not contain SwiftUI's scroll views.
            for click in clicks { window?.contentView?.addGestureRecognizer(click) }
        }
        func detach() { for click in clicks { click.view?.removeGestureRecognizer(click) } }
        func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
            guard let root = gestureRecognizer.view, bounds.contains(convert(event.locationInWindow, from: nil)),
                  !(root.hitTest(root.convert(event.locationInWindow, from: nil)) is NSScroller) else { return false }
            if event.type == .leftMouseDown { controlClick = event.modifierFlags.contains(.control) }
            return true
        }
        @objc private func clicked(_ click: NSClickGestureRecognizer) { action(click.buttonMask == 2 || controlClick) }
    }
}
