import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkAuditHybridOutputs(context configured: RemuxModel, root: URL) async throws {
        let context = auditContext(configured), fm = FileManager.default
        let directory = root.appendingPathComponent("hybrid-sidecar-conflict")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("Movie.hevc"), subtitle = directory.appendingPathComponent("Movie.pl.srt")
        try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: source)
        try "1\n00:00:00,000 --> 00:00:01,000\nSubtitle\n".write(to: subtitle, atomically: true, encoding: .utf8)
        let hybrid = HybridModel(configuration: context.configuration)
        hybrid.load(base: source, donor: nil, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.options.output = .mkv; hybrid.options.fix.l5Mode = .keep
        hybrid.options.remux.copyExternalSRT = true
        hybrid.tracks = [Subtitles.track(at: subtitle)]
        for operation in [HybridOperation.base, .generateInject] {
            hybrid.setOperation(operation)
            hybrid.outputPath = directory.appendingPathComponent(operation.rawValue).path
            let files = try hybrid.outputFiles.get()
            try expect(files.count == 2 && files[1].pathExtension == "srt" && hybrid.validationError == nil,
                       "Hybrid and Generate declare a movie and an external subtitle sidecar")
            try fm.createDirectory(at: files[1].deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("existing subtitle".utf8).write(to: files[1])
            try expect(!fm.fileExists(atPath: files[0].path) && hybrid.validationError?.contains(files[1].path) == true,
                       "Existing sidecar is reported before starting, even when the main movie path is free: \(hybrid.validationError ?? "no error") · \(files.map(\.path))")
        }
    }
}
