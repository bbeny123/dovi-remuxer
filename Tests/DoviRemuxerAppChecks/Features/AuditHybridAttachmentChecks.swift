import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybridAttachmentRefresh(context configured: RemuxModel, root: URL) async throws {
        try checkHybridDiskDraft(configuration: configured.configuration, root: root)
        let context = auditContext(configured), fm = FileManager.default
        context.configuration.hybrid.attachments = .base
        context.configuration.hybrid.output = .mkv
        context.configuration.hybrid.srtAllLanguages = true
        context.configuration.hybrid.nearbySRT = true
        context.configuration.createSubfolder = true
        context.configuration.workingFiles.baseHEVC.location = .source
        let base = root.appendingPathComponent("Attachment Base.mkv"), donor = root.appendingPathComponent("Attachment Donor.mkv")
        let fixture = root.appendingPathComponent("Hybrid tracks.mkv")
        _ = try ToolRunner().run(ToolCommand(context.tools!["mkvmerge"], ["--quiet", "-o", fixture.path,
            root.appendingPathComponent("replacement2.hevc").path, "--no-video", root.appendingPathComponent("A.2024.mkv").path]), job: "Fixture", stage: "Mux")
        for file in [base, donor] { try fm.copyItem(at: fixture, to: file) }
        try "1\n00:00:00,000 --> 00:00:00,300\nNearby subtitle\n".write(to: root.appendingPathComponent("Attachment Base.pl.srt"), atomically: true, encoding: .utf8)
        let hybrid = HybridModel(configuration: context.configuration)
        context.configuration.hybrid.attachments = .none
        context.configuration.hybrid.output = .mp4
        context.configuration.hybrid.nearbySRT = false
        context.configuration.createSubfolder = false
        context.configuration.workingFiles.baseHEVC.location = .output
        hybrid.load(base: base, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.options.output == .mkv && hybrid.asset?.attachments.first?.selected == true
                   && hybrid.createSubfolder && hybrid.options.remux.workingFiles.baseHEVC.location == .source
                   && hybrid.tracks.contains { $0.kind == .subtitles && $0.selected },
                   "Current Hybrid keeps startup output, attachment and track defaults when Settings changes")
        try checkHybridOutputDefaults(hybrid, context: context)
        try checkHybridOutputDraft(hybrid)
        try checkHybridAttachmentVisibility(hybrid)
        let muxKey = hybrid.automaticKey
        hybrid.asset?.attachments[0].selected = false
        hybrid.donorAsset?.attachments[0].selected = true
        try expect(hybrid.automaticKey == muxKey, "Changing attachments in fixed MKV mode preserves analysis")
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.asset?.attachments.first?.selected == false && hybrid.donorAsset?.attachments.first?.selected == true,
                   "Unchanged Base and Donor metadata preserve manual attachment choices")

        let replacement = root.appendingPathComponent("Replacement attachment.mkv"), payload = root.appendingPathComponent("New attachment.txt")
        try "New attachment payload".write(to: payload, atomically: true, encoding: .utf8)
        let tools = context.tools!
        _ = try ToolRunner().run(ToolCommand(tools["mkvmerge"], ["--quiet", "-o", replacement.path,
            "--attachment-mime-type", "text/plain", "--attach-file", payload.path, root.appendingPathComponent("base.mkv").path]), job: "Fixture", stage: "Mux")
        for file in [base, donor] { try fm.removeItem(at: file); try fm.copyItem(at: replacement, to: file) }
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.asset?.attachments.first?.name == payload.lastPathComponent && hybrid.donorAsset?.attachments.first?.name == payload.lastPathComponent
                   && hybrid.asset?.attachments.first?.selected == true && hybrid.donorAsset?.attachments.first?.selected == false,
                   "Same-path Base and Donor replacement uses defaults for the new attachments, not old numeric-ID choices")
        let next = HybridModel(configuration: context.configuration)
        next.load(base: base, donor: donor, context: context)
        try await waitUntil { !next.busy }
        try expect(next.options.output == .mp4 && next.asset?.attachments.first?.selected == false
                   && !next.createSubfolder && next.options.remux.workingFiles.baseHEVC.location == .output
                   && next.tracks.first { $0.source.lastPathComponent == "Attachment Base.pl.srt" }?.selected == false,
                   "A new Hybrid session uses the edited defaults")
    }

    @MainActor private static func checkHybridOutputDraft(_ hybrid: HybridModel) throws {
        let options = hybrid.options, generation = hybrid.generationOptions, operation = hybrid.operation
        defer { hybrid.setOperation(operation); hybrid.options = options; hybrid.generationOptions = generation }
        for operation in [HybridOperation.base, .transfer, .donor, .generateTransfer, .generateInject] {
            hybrid.setOperation(operation)
            for output in [HybridOutput.auto, .mkv, .mp4] {
                hybrid.options.output = output; hybrid.options.remux.filename = "Draft"; hybrid.options.fps = "24"
                let expected: HybridOutput = output == .auto ? .mkv : output // Fixture contains lossless audio and Base attachments.
                hybrid.options.remux.filename = ""
                try expect(hybrid.validationError != nil && hybrid.resolvedOutput == expected && hybrid.workingKinds.contains(.baseHEVC),
                           "An empty filename blocks Run without hiding container tracks or working files in \(operation)/\(output)")
                hybrid.options.fps = "invalid"
                try expect(hybrid.resolvedOutput == expected && hybrid.workingKinds.contains(.baseHEVC),
                           "Invalid draft settings do not change the selected output format")
            }
        }
        print("PASS: Hybrid output format remains stable while filename and FPS drafts are invalid")
    }

    @MainActor private static func checkHybridOutputDefaults(_ hybrid: HybridModel, context: RemuxModel) throws {
        try checkHybridDonorVisibility(hybrid)
        let original = hybrid.tracks
        try expect(hybrid.outputMatchesDefaults(.audio) && hybrid.outputMatchesDefaults(.subtitles), "New tracks match startup defaults")
        try expect(original.filter { hybrid.donorSources.contains($0.source) }.allSatisfy { !$0.selected }, "Donor tracks start unchecked")
        let audio = hybrid.tracks.indices.filter { hybrid.tracks[$0].kind == .audio }
        guard let first = audio.first, let last = audio.last else { throw DoviRemuxerError("Missing reset audio fixture") }
        hybrid.tracks[first].title = "Custom audio"; hybrid.tracks[first].languageOverride = "deu"
        hybrid.tracks[first].isDefault.toggle(); hybrid.tracks[first].selected.toggle()
        hybrid.tracks.swapAt(first, last)
        guard let subtitle = hybrid.tracks.firstIndex(where: { $0.kind == .subtitles }) else { throw DoviRemuxerError("Missing reset subtitle fixture") }
        hybrid.tracks[subtitle].title = "Custom subtitles"; hybrid.tracks[subtitle].forced.toggle()
        hybrid.setShift(7, session: context.session)
        hybrid.tracksExpanded = false
        hybrid.options.remux.title = "Custom title"; hybrid.options.remux.filename = "Custom filename"
        hybrid.options.output = .mp4
        let source = hybrid.base, donor = hybrid.donor, output = hybrid.outputPath, temp = hybrid.tempPath
        try expect(!hybrid.outputMatchesDefaults(.audio) && !hybrid.outputMatchesDefaults(.subtitles), "Editing or reordering tracks enables the section reset")
        hybrid.resetOutput(.audio)
        try expect(hybrid.outputMatchesDefaults(.audio) && !hybrid.outputMatchesDefaults(.subtitles)
                   && hybrid.tracks.filter { $0.kind == .audio } == original.filter { $0.kind == .audio },
                   "Audio reset restores selection, order, titles, language and flags without changing subtitles")
        hybrid.resetOutput(.subtitles)
        try expect(hybrid.outputMatchesDefaults(.subtitles) && hybrid.tracks == original, "Subtitle reset restores its original tracks and flags")
        hybrid.resetOutput(.naming)
        try expect(hybrid.outputMatchesDefaults(.naming) && hybrid.base == source && hybrid.donor == donor
                   && hybrid.outputPath == output && hybrid.tempPath == temp && hybrid.options.sync == .manual && hybrid.options.shift == 7
                   && !hybrid.tracksExpanded, "Section resets preserve sources, directories, manual shift and Tracks expansion")
        hybrid.asset?.attachments[0].selected = false; hybrid.donorAsset?.attachments[0].selected = true
        try expect(!hybrid.outputMatchesDefaults(.attachments), "Attachment edits enable the combined reset")
        hybrid.resetOutput(.attachments)
        try expect(hybrid.asset?.attachments.first?.selected == true && hybrid.donorAsset?.attachments.first?.selected == false
                   && hybrid.outputMatchesDefaults(.attachments), "Attachment reset restores Base and Donor defaults together")
        hybrid.options.remux.workingFiles.baseHEVC = WorkingFileDestination(location: .custom, customDirectory: "/Custom media")
        hybrid.resetOutput(.workingFiles)
        try expect(hybrid.outputMatchesDefaults(.workingFiles) && hybrid.options.remux.workingFiles.baseHEVC.customDirectory == "/Custom media",
                   "Working-file reset restores placement rules while preserving custom directory text")
        hybrid.tracks[first].selected.toggle(); hybrid.tracks[subtitle].forced.toggle()
        hybrid.chapterOverride = HybridChapterSource.none
        hybrid.asset?.attachments[0].selected = false; hybrid.donorAsset?.attachments[0].selected = true
        hybrid.options.output = .mp4
        try expect(!hybrid.outputMatchesDefaults(.tracks), "Any changed track subsection enables the Tracks reset")
        hybrid.resetOutput(.tracks)
        try expect(hybrid.outputMatchesDefaults(.tracks) && hybrid.tracks == original && hybrid.chapterOverride == nil && hybrid.options.output == .mp4
                   && hybrid.options.sync == .manual && hybrid.options.shift == 7 && !hybrid.tracksExpanded,
                   "Tracks reset restores all collapsed sections while preserving the format, manual shift and expansion state")
        print("PASS: Hybrid section resets preserve unrelated edits, directories and manual alignment")
    }

    @MainActor private static func checkHybridDonorVisibility(_ hybrid: HybridModel) throws {
        let original = hybrid.tracks, showDonor = hybrid.showDonor
        defer { hybrid.tracks = original; hybrid.showDonor = showDonor }
        try expect(!showDonor && hybrid.hasDonorTracks, "Donor rows are available but hidden by default")
        for kind in [TrackKind.audio, .subtitles] {
            try expect(hybrid.visibleTracks(kind) == original.filter { $0.kind == kind && !hybrid.donorSources.contains($0.source) },
                       "Hidden Donor shows only Base tracks")
            hybrid.showDonor = true
            try expect(hybrid.visibleTracks(kind) == original.filter { $0.kind == kind }, "Show Donor exposes both track groups")
            hybrid.showDonor = false
        }
        let base = original.filter { $0.kind == .audio && !hybrid.donorSources.contains($0.source) }
        guard base.count > 1, var donor = original.first(where: { $0.kind == .audio && hybrid.donorSources.contains($0.source) }) else {
            throw DoviRemuxerError("Missing Base/Donor audio fixture")
        }
        donor.selected = true
        hybrid.tracks = [base[0], donor, base[1]]
        let hiddenKey = hybrid.automaticKey
        let hiddenPlan = try hybrid.plan.get(), hiddenGenerate = try hybrid.generatePlan.get()
        try expect(!hiddenPlan.tracks.contains { $0.source == donor.source && $0.selected }
                   && !hiddenGenerate.tracks.contains { $0.source == donor.source && $0.selected }
                   && !hybrid.donorTimingNeeded,
                   "Hidden Donor tracks are virtually deselected in both output plans and do not require timing")
        hybrid.showDonor = true
        try expect(try hybrid.plan.get().tracks.contains { $0.id == donor.id && $0.selected }
                   && hybrid.generatePlan.get().tracks.contains { $0.id == donor.id && $0.selected }
                   && hybrid.donorTimingNeeded && hybrid.automaticKey != hiddenKey,
                   "Showing Donor restores checked tracks to Hybrid/Generate output and refreshes required timing")
        hybrid.showDonor = false
        try expect(hybrid.automaticKey == hiddenKey && !hybrid.donorTimingNeeded && hybrid.tracks[1] == donor,
                   "Turning Show Donor off again removes timing without losing the saved selection")
        hybrid.moveTrack(base[1], by: -1)
        try expect(hybrid.visibleTracks(.audio).map(\.id) == [base[1].id, base[0].id]
                   && hybrid.tracks[1] == donor, "Reordering visible Base tracks skips hidden Donor and preserves its selection")
        hybrid.showDonor = true
        hybrid.moveTrack(donor, by: -1)
        try expect(hybrid.tracks.first == donor, "Visible Donor tracks can be reordered normally")
        hybrid.tracks = base
        let donorAsset = hybrid.donorAsset
        hybrid.donorAsset?.attachments = []
        try expect(!hybrid.hasDonorTracks && !hybrid.showsDonorTracks, "A Donor without audio, subtitles or attachments needs no visibility checkbox or source badges")
        hybrid.donorAsset = donorAsset
        var defaults = Configuration(); defaults.hybrid.showDonor = true
        try expect(HybridModel(configuration: defaults).showDonor, "Hybrid honors the configured Donor visibility default")
        print("PASS: Hybrid Donor visibility preserves selection and reorders only visible tracks")
    }

    @MainActor private static func checkHybridAttachmentVisibility(_ hybrid: HybridModel) throws {
        let base = hybrid.asset, donor = hybrid.donorAsset, tracks = hybrid.tracks
        let options = hybrid.options, operation = hybrid.operation, showDonor = hybrid.showDonor
        let chapters = hybrid.chapterOverride
        defer {
            hybrid.asset = base; hybrid.donorAsset = donor; hybrid.tracks = tracks
            hybrid.setOperation(operation); hybrid.options = options; hybrid.showDonor = showDonor; hybrid.chapterOverride = chapters
        }
        hybrid.options.output = .auto; hybrid.options.remux.sampleSeconds = nil
        hybrid.chapterOverride = HybridChapterSource.none
        hybrid.asset?.attachments = []
        if let index = hybrid.asset?.tracks.firstIndex(where: { $0.kind == .video }) { hybrid.asset?.tracks[index].dvProfile = 8 }
        hybrid.donorAsset?.attachments[0].selected = true
        hybrid.tracks = tracks.filter { !hybrid.donorSources.contains($0.source) }.map { var track = $0; track.selected = false; return track }
        for operation in [HybridOperation.base, .generateInject] {
            hybrid.setOperation(operation); hybrid.showDonor = false
            let hiddenKey = hybrid.automaticKey
            try expect(hybrid.hasDonorTracks && !hybrid.showsDonorTracks && hybrid.resolvedOutput == .mp4,
                       "A Donor with only attachments exposes Show Donor without forcing MKV while hidden")
            try expect(try hybrid.plan.get().donorAsset?.attachments.allSatisfy { !$0.selected } == true
                       && hybrid.generatePlan.get().donorAsset?.attachments.allSatisfy { !$0.selected } == true,
                       "Hidden Donor attachments are deselected in both execution plans")
            hybrid.showDonor = true
            try expect(hybrid.showsDonorTracks && hybrid.resolvedOutput == .mkv && hybrid.automaticKey != hiddenKey && !hybrid.donorTimingNeeded,
                       "Showing selected Donor attachments updates Auto to MKV without requesting a shift")
            try expect(try hybrid.plan.get().donorAsset?.attachments.first?.selected == true
                       && hybrid.generatePlan.get().donorAsset?.attachments.first?.selected == true,
                       "Showing Donor restores attachments to both execution plans")
            hybrid.showDonor = false
            try expect(hybrid.automaticKey == hiddenKey && hybrid.donorAsset?.attachments.first?.selected == true,
                       "Hiding Donor again restores the effective recipe while retaining attachment choices")
        }
        let beforeReset = hybrid.automaticKey
        hybrid.resetOutput(.attachments)
        try expect(hybrid.automaticKey == beforeReset && hybrid.resolvedOutput == .mp4 && hybrid.outputMatchesDefaults(.attachments),
                   "Resetting hidden Donor choices preserves the effective preview")
        print("PASS: Hidden Donor attachments are excluded from Hybrid/Generate output and Auto format selection")
    }
}
