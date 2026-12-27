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
        let window = testWindow(900, 900)
        defer { window.close() }
        let host = NSHostingView(rootView: VStack(spacing: 12) {
            RemuxSourceCard(source: Binding(get: { state.source }, set: { state.source = $0 }), rules: rules,
                            preview: nil, add: { _ in }, drop: { _ in false }, remove: {})
            TextField("Layout marker", text: .constant("Marker")).accessibilityLabel("Layout marker")
        }.padding(16).frame(width: 900, height: 900).background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        try await settle(host)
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
        print("PASS: track selection keeps the card height and external subtitles name their file")
    }

}
