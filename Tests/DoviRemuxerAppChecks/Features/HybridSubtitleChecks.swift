import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybridSubtitles(context configured: RemuxModel, root: URL) async throws {
        let context = auditContext(configured), hybrid = HybridModel(configuration: context.configuration)
        defer { context.cancelLightOperations() }
        let directory = root.appendingPathComponent("manual-hybrid-srt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = directory.appendingPathComponent("Base.mkv"), donor = directory.appendingPathComponent("Donor.mp4")
        try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: base)
        try FileManager.default.copyItem(at: root.appendingPathComponent("B.2023.mp4"), to: donor)
        let baseSRT = directory.appendingPathComponent("Base.eng.srt"), donorSRT = directory.appendingPathComponent("Donor.eng.srt")
        let first = directory.appendingPathComponent("Manual.pol.srt"), second = directory.appendingPathComponent("Manual.eng.srt")
        let subtitle = "1\n00:00:00,000 --> 00:00:00,400\nSubtitle\n\n"
        context.session.add([base, donor])
        try subtitle.write(to: donorSRT, atomically: true, encoding: .utf8)
        for source in [base, donor] { _ = try await context.analysis.read(source, context: context) }
        try FileManager.default.removeItem(at: donorSRT)
        for file in [baseSRT, first, second] { try subtitle.write(to: file, atomically: true, encoding: .utf8) }
        hybrid.load(base: base, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.tracks.contains { $0.source == baseSRT } && !hybrid.tracks.contains { $0.source == donorSRT },
                   "Selecting analyzed Hybrid sources discovers newly added nearby SRT and drops the deleted one")
        try FileManager.default.removeItem(at: baseSRT)
        try subtitle.write(to: donorSRT, atomically: true, encoding: .utf8)
        let probes = context.logs.filter { $0.level == .command && $0.message.contains("-show_streams") }.count
        try expect(hybrid.drop([donor], context: context, asDonor: true), "Dropping the same Donor is accepted")
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.tracks.contains { $0.source == donorSRT } && !hybrid.tracks.contains { $0.source == baseSRT }
                   && context.logs.filter { $0.level == .command && $0.message.contains("-show_streams") }.count == probes,
                   "Dropping the same Donor updates nearby subtitles without repeating video probes")
        let count = hybrid.tracks.count
        try expect(hybrid.addSubtitles([first, first, second], session: context.session) && hybrid.tracks.count == count + 2,
                   "Manual SRT accepts multiple files and skips duplicate paths")
        try expect(hybrid.tracks.filter { [first, second].contains($0.source) }.allSatisfy { $0.selected && $0.isExternal },
                   "Manually added SRT starts selected and retains its External classification")
        hybrid.showDonor = false
        try expect(hybrid.outputTracks.filter { [first, second].contains($0.source) }.allSatisfy(\.selected)
                   && !hybrid.donorSources.contains(first), "Manual SRT belongs to Base, independently of Show Donor and donor shift")
        let index = hybrid.tracks.firstIndex { $0.source == first }!
        hybrid.tracks[index].title = "Manual title"; hybrid.tracks[index].languageOverride = "fra"
        hybrid.tracks[index].isDefault = true; hybrid.tracks[index].forced = true
        hybrid.moveTrack(hybrid.tracks[index], by: 1)
        let edited = hybrid.tracks.first { $0.source == first }!
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.tracks.first { $0.source == first } == edited,
                   "Metadata retries preserve manual SRT and its edited title, language and flags")
        hybrid.setDonor(nil, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.tracks.first { $0.source == first } == edited,
                   "Changing Donor cannot discard manually added Base subtitles")
        try expect(context.session.availableHistory(excluding: hybrid.tracks.map(\.source), types: ["srt"]).isEmpty,
                   "The add menu hides files that are already attached")
        hybrid.setBase(donor, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(!hybrid.tracks.contains { [first, second].contains($0.source) }
                   && context.session.availableHistory(excluding: hybrid.tracks.map(\.source), types: ["srt"]).count == 2,
                   "Changing Base clears manual additions while leaving them available in compatible history")
        print("✓ Hybrid manual SRT: multiple inputs, duplicate prevention, Base ownership, metadata/Donor retention and Base reset.")
    }
}
