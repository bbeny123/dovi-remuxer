import Foundation
import DoviRemuxerCore

func checkTrackSelection() throws {
    let url = URL(fileURLWithPath: "/input.mkv")
    var audio = [Track(source: url, index: 0, kind: .audio, codec: "truehd"),
                 Track(source: url, index: 1, kind: .audio, codec: "ac3"),
                 Track(source: url, index: 2, kind: .audio, codec: "dts"),
                 Track(source: url, index: 3, kind: .audio, codec: "ac3")]
    for i in audio.indices { audio[i].language = i < 2 ? "eng" : "pol" }
    audio[2].isDefault = true
    try expect(TrackSelection.apply(to: audio, audioLanguages: [], srtLanguages: []).filter(\.selected).map(\.index) == [0, 1], "file order wins over default flag; TrueHD keeps AC3")
    try expect(TrackSelection.apply(to: audio, audioLanguages: ["pl"], srtLanguages: []).allSatisfy(\.selected), "all tracks of extra languages are retained")
    var ddPlus = Track(source: url, index: 4, kind: .audio, codec: "eac3")
    ddPlus.language = "en"
    for pair in [[ddPlus, audio[1]], [audio[1], ddPlus]] {
        let tracks = [audio[0], audio[3]] + pair
        let selected = TrackSelection.apply(to: tracks, audioLanguages: [], srtLanguages: []).filter(\.selected)
        try expect(selected.map(\.id) == [audio[0].id, pair[0].id], "TrueHD uses the first same-language AC-3 or E-AC-3 in file order")
    }
    let dtsAudio = [Track(source: url, index: 0, kind: .audio, codec: "dts"), Track(source: url, index: 1, kind: .audio, codec: "ac3")]
    try expect(TrackSelection.apply(to: dtsAudio, audioLanguages: [], srtLanguages: []).filter(\.selected).map(\.index) == [0], "DTS does not add separate compatibility track")

    var subs = [Track(source: url, index: 0, kind: .subtitles, codec: "subrip"),
                Track(source: url, index: 1, kind: .subtitles, codec: "ass"),
                Track(source: url, index: 2, kind: .subtitles, codec: "mov_text"),
                Track(source: url, index: 3, kind: .subtitles, codec: "hdmv_pgs_subtitle"),
                Track(source: URL(fileURLWithPath: "/input.eng.srt"), index: 0, kind: .subtitles, codec: "subrip")]
    for i in subs.indices { subs[i].language = "pol" }
    subs[4].language = "eng"; subs[4].isExternal = true
    try expect(TrackSelection.apply(to: subs, audioLanguages: [], srtLanguages: ["pl"]).filter(\.selected).map(\.id) == [subs[0].id, subs[2].id, subs[4].id], "text languages select SRT and mov_text; external SRT ignores language filter")
    try expect(TrackSelection.apply(to: subs, audioLanguages: [], srtLanguages: [], pgsLanguages: ["pl"]).filter(\.selected).map(\.id) == [subs[3].id, subs[4].id], "PGS has independent languages and does not select embedded text or ASS")
    try expect(TrackSelection.apply(to: audio, audioLanguages: [], srtLanguages: [], audioAllLanguages: true).allSatisfy(\.selected),
               "All audio includes every source language without changing the saved language list")
    try expect(TrackSelection.apply(to: subs, audioLanguages: [], srtLanguages: [], srtAllLanguages: true).filter(\.selected).map(\.id) == [subs[0].id, subs[2].id, subs[4].id],
               "All SRT includes SRT and mov_text while leaving PGS and ASS untouched")
    try expect(TrackSelection.apply(to: subs, audioLanguages: [], srtLanguages: [], pgsAllLanguages: true).filter(\.selected).map(\.id) == [subs[3].id, subs[4].id],
               "All PGS includes embedded PGS independently of text languages and nearby SRT")
}

func checkRemuxContainer() throws {
    let url = URL(fileURLWithPath: "/input.mkv")
    var video = Track(source: url, index: 0, kind: .video, codec: "hevc")
    video.selected = true; video.dvProfile = 8
    var lossy = Track(source: url, index: 1, kind: .audio, codec: "ac3"); lossy.selected = true
    var options = RemuxOptions(input: url, configuration: Configuration())
    options.outputDirectory = URL(fileURLWithPath: "/output")
    var request = RemuxRequest(asset: MediaAsset(url: url, tracks: [video, lossy]), tracks: [video, lossy], options: options)
    try expect(request.resolvedFormat == .mp4, "DV8 and lossy defaults to MP4")
    request.tracks[0].dvProfile = 7
    try expect(request.resolvedFormat == .mkv && !request.mp4Problems.isEmpty, "DV7 blocks MP4")
    request.tracks[0].dvProfile = nil
    try expect(request.resolvedFormat == .mkv && request.mp4Problems.isEmpty, "no DV defaults to MKV but allows explicit MP4")
    request.tracks[0].dvProfile = 8
    var truehd = Track(source: url, index: 2, kind: .audio, codec: "truehd"); truehd.selected = true
    request.tracks.append(truehd)
    try expect(request.resolvedFormat == .mkv, "selected lossless requires MKV")
    try expect(request.warnings.contains("Lossy audio precedes lossless audio."), "lossy audio before lossless is reported")
    request.tracks[2].selected = false
    try expect(request.resolvedFormat == .mp4, "unselected lossless does not block MP4")
    var pgs = Track(source: url, index: 3, kind: .subtitles, codec: "hdmv_pgs_subtitle"); pgs.selected = true
    request.tracks.append(pgs)
    try expect(request.resolvedFormat == .mkv, "selected bitmap subtitle requires MKV")
    request.tracks[3].selected = false
    request.tracks += [Subtitles.track(at: URL(fileURLWithPath: "/Film.pol.forced.srt")), Subtitles.track(at: URL(fileURLWithPath: "/Film.pl.forced.srt"))]
    let sidecars = try request.plan().subtitles.map { $0.destination.lastPathComponent }
    try expect(sidecars == ["input.pl.forced.srt", "input.pl.forced.2.srt"], "duplicate sidecars receive distinct short-code names")
    request.tracks[4].language = "../../outside"
    do { _ = try request.plan(); throw DoviRemuxerError("unsafe language should fail") }
    catch let error as DoviRemuxerError { try expect(error.message.contains("language code"), "language cannot escape output directory") }
}
