import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkRemuxCommentaryRules(_ source: URL) throws {
        var remux = RemuxSource(url: source), rules = BatchRules(configuration: Configuration())
        let commentary = Subtitles.track(at: source.deletingLastPathComponent().appendingPathComponent("Movie.en.commentary.srt"))
        remux.asset = MediaAsset(url: source, tracks: []); remux.status = .ready
        remux.tracks = [commentary]
        try expect(try remux.request(rules: rules).chosen.isEmpty, "Remux skips a commentary SRT found beside the source")
        rules.skipCommentary.subtitles = false
        try expect(try remux.request(rules: rules).chosen.map(\.id) == [commentary.id], "Remux follows the subtitle commentary setting")
        rules.skipCommentary.subtitles = true; remux.manualSubtitles = [commentary.source]
        try expect(try remux.request(rules: rules).chosen.map(\.id) == [commentary.id], "A manually added commentary SRT stays selected")
    }
}
