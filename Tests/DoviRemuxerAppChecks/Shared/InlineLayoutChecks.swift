import AppKit
import Observation
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

@MainActor @Observable private final class InlineLayoutState {
    var source: RemuxSource
    init(_ url: URL) {
        var video = Track(source: url, index: 0, kind: .video, codec: "hevc")
        video.profile = "Main 10"; video.dvProfile = 7; video.selected = true
        var audio = Track(source: url, index: 1, kind: .audio, codec: "truehd")
        audio.profile = "Dolby TrueHD + Dolby Atmos"; audio.channels = 8; audio.language = "eng"; audio.title = "TrueHD Atmos 7.1"
        var compat = Track(source: url, index: 2, kind: .audio, codec: "ac3")
        compat.channels = 6; compat.language = "eng"; compat.title = "AC-3 5.1"
        var subtitle = Track(source: url, index: 3, kind: .subtitles, codec: "subrip")
        subtitle.language = "pol"; subtitle.title = "Polish"
        var external = Track(source: url.deletingLastPathComponent().appendingPathComponent("Extra.pl.srt"), index: 0, kind: .subtitles, codec: "subrip")
        external.isExternal = true; external.language = "pol"; external.title = "Polish"
        let tracks = [video, audio, compat, subtitle, external]
        source = RemuxSource(url: url)
        source.asset = MediaAsset(url: url, tracks: tracks)
        source.tracks = tracks; source.expanded = true; source.status = .ready
    }
}

extension DoviRemuxerAppChecks {
    @MainActor static func checkInlineLayout(context: RemuxModel, sources: [URL]) async throws {
        let state = InlineLayoutState(sources[0]), rules = BatchRules(configuration: context.configuration)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: VStack(spacing: 12) {
            RemuxSourceCard(source: Binding(get: { state.source }, set: { state.source = $0 }), rules: rules,
                            preview: nil, add: { _ in }, drop: { _ in false }, remove: {})
            TextField("Layout marker", text: .constant("Marker")).accessibilityLabel("Layout marker")
        }.padding(16).frame(width: 900, height: 900).background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host; NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        try await waitUntil { NSApp.isActive && window.isKeyWindow }
        try await snapshot(window, name: "remux-track-alignment")
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw DoviRemuxerError("Missing track render") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        func inkCenter(_ title: String, width: CGFloat? = nil) throws -> CGFloat {
            guard let node = controlElement(host, title: title) else { throw DoviRemuxerError("Missing inline text: " + title) }
            let frame = host.convert(window.convertFromScreen(controlFrame(node)), from: nil)
            let scale = CGFloat(bitmap.pixelsHigh) / host.bounds.height
            let top = host.isFlipped ? frame.minY : host.bounds.height - frame.maxY
            var rows: [Int] = []
            for y in max(0, Int(top * scale))..<min(bitmap.pixelsHigh, Int((top + frame.height) * scale)) {
                for x in max(0, Int(frame.minX * scale))..<min(bitmap.pixelsWide, Int((frame.minX + min(width ?? frame.width, frame.width)) * scale)) {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                       min(color.redComponent, color.greenComponent, color.blueComponent) > 0.4 { rows.append(y); break }
                }
            }
            guard let first = rows.first, let last = rows.last else { throw DoviRemuxerError("No visible glyphs for " + title) }
            return CGFloat(first + last) / (2 * scale)
        }
        let titleCenter = try inkCenter("TRUEHD · Dolby TrueHD + Dolby Atmos · 8 ch", width: 45)
        let indexCenter = try inkCenter("#1"), losslessCenter = try inkCenter("Lossless")
        try expect(abs(titleCenter - indexCenter) <= 1 && abs(titleCenter - losslessCenter) <= 1,
                   "Track name, index and Lossless glyphs must be visually centered: \(titleCenter), \(indexCenter), \(losslessCenter)")
        let marker = controlElement(host, title: "Layout marker")!
        let before = host.convert(window.convertFromScreen(controlFrame(marker)), from: nil).midY
        try expect(controlElement(host, title: "Keep subtitle Extra.pl.srt", role: .checkBox) != nil,
                   "The external subtitle checkbox names its file")
        let trackLabel = "Keep English · TrueHD Atmos 7.1 · 8 ch, track 1"
        try await pressControl(trackLabel, in: window)
        var after: CGFloat?
        var changed = ContinuousClock.now
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            guard !state.source.tracks[1].selected, let toggle = controlElement(host, title: trackLabel, role: .checkBox),
                  controlAttribute(toggle, "accessibilityValue") as? Int == 0,
                  let marker = controlElement(host, title: "Layout marker") else { return false }
            let position = host.convert(window.convertFromScreen(controlFrame(marker)), from: nil).midY
            if position != after { after = position; changed = .now }
            return ContinuousClock.now - changed >= .milliseconds(250)
        }
        try expect(abs((after ?? before) - before) < 0.5, "Track selection must not change card height: \(before) → \(after ?? before)")

        let watcher = WatcherModel(configuration: context.configuration)
        watcher.files = [WatchedFile(stamp: try FileStamp(sources[0]))]
        let watching = NSHostingView(rootView: WatcherView(watcher: watcher, context: context)
            .frame(width: 1050, height: 650).background(Color(nsColor: .windowBackgroundColor)))
        watching.appearance = NSAppearance(named: .darkAqua)
        window.contentView = watching; window.setContentSize(NSSize(width: 1050, height: 650))
        try await snapshot(window, name: "watcher-row-alignment")
        guard let name = controlElement(watching, title: sources[0].lastPathComponent),
              let path = controlElement(watching, title: sources[0].deletingLastPathComponent().path),
              let status = controlElement(watching, title: "Waiting") else { throw DoviRemuxerError("Missing Watcher row") }
        let block = controlFrame(name).union(controlFrame(path))
        try expect(abs(controlFrame(status).midY - block.midY) < 0.5, "Watcher status must be centered with the filename and path")
        print("PASS: rendered mixed-font tracks, stable selection heights and centered Watcher rows")
    }

    @MainActor static func checkInfoSourceLayout(context: RemuxModel, sources: [URL], window: NSWindow) async throws {
        let info = InfoModel(), local = auditContext(context)
        let session = local.session
        info.setInputs(sources, session: session); info.tab = .cuts
        let list = NSHostingView(rootView: InfoSourcesView(info: info, context: local, availability: [:], extractAll: {}, extract: { _ in })
            .padding(16).frame(width: 400, height: 650).background(Color(nsColor: .windowBackgroundColor)))
        list.appearance = NSAppearance(named: .darkAqua)
        window.contentView = list; window.setContentSize(NSSize(width: 400, height: 650))
        try await snapshot(window, name: "info-source-alignment")
        func positions(_ view: NSView) throws -> [CGFloat] {
            try sources.map { source in
                guard let name = controlElement(view, title: source.lastPathComponent) else { throw DoviRemuxerError("Missing source title") }
                return view.convert(window.convertFromScreen(controlFrame(name)), from: nil).midY
            }
        }
        let beforeReference = try positions(list)
        info.setAnalysisReference(sources[1], session: session)
        try await Task.sleep(for: .milliseconds(50))
        list.layoutSubtreeIfNeeded()
        let afterReference = try positions(list)
        try expect(zip(beforeReference.sorted(), afterReference.sorted()).allSatisfy { abs($0 - $1) < 0.5 },
                   "Reordering the shared reference preserves source card heights and spacing")

        let pair = InfoModel(comparison: true)
        pair.setInputs(sources, session: session)
        let comparison = NSHostingView(rootView: RPUComparisonView(info: pair, context: context, queue: JobQueue())
            .frame(width: 1050, height: 650).background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = comparison; window.setContentSize(NSSize(width: 1050, height: 650))
        try await Task.sleep(for: .milliseconds(50))
        comparison.layoutSubtreeIfNeeded()
        comparison.appearance = NSAppearance(named: .darkAqua)
        try await snapshot(window, name: "rpu-source-actions")
        let beforeBase = try positions(comparison)
        pair.setComparisonBase(sources[1])
        try await Task.sleep(for: .milliseconds(50))
        comparison.layoutSubtreeIfNeeded()
        let afterBase = try positions(comparison)
        let displayedOrder = sources.indices.sorted { comparison.isFlipped ? afterBase[$0] < afterBase[$1] : afterBase[$0] > afterBase[$1] }
        try expect(displayedOrder == [1, 0, 2] && pair.comparisonSources == sources,
                   "Changing the RPU Base pins only its displayed card, preserving other sources' insertion order")
        pair.setComparisonBase(sources[0])
        try await Task.sleep(for: .milliseconds(50))
        comparison.layoutSubtreeIfNeeded()
        let restoredBase = try positions(comparison)
        try expect(zip(beforeBase, restoredBase).allSatisfy { abs($0 - $1) < 0.5 },
                   "Restoring the original Base restores the compact source layout")
        print("PASS: compact Info cards and display-only RPU Base pinning preserve the source layout")
    }
}
