import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybridMetadataDrops(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        try await concurrently(["donor-file", "donor-folder", "base-file"]) { scenario in
            let directory = root.appendingPathComponent("metadata-drop-" + scenario)
            let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
            defer { gate.release(); context.analysis.cancel() }
            let source = root.appendingPathComponent("A.2024.mkv")
            let inputs = directory.appendingPathComponent("inputs")
            try fm.createDirectory(at: inputs, withIntermediateDirectories: true)
            let added = inputs.appendingPathComponent("Donor.mp4")
            try fm.copyItem(at: root.appendingPathComponent("B.2023.mp4"), to: added)
            let hybrid = HybridModel(configuration: context.configuration)
            hybrid.load(base: source, donor: nil, context: context)
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            let asDonor = scenario != "base-file"
            try expect(hybrid.busy && hybrid.drop([scenario == "donor-folder" ? inputs : added], context: context, asDonor: asDonor),
                       "A file or folder drop is accepted during Base metadata reading: " + scenario)
            try await waitUntil { asDonor ? hybrid.donor == added : hybrid.base == added }
            let final = scenario == "donor-file" ? root.appendingPathComponent("C.2022.ts") : added
            if final != added {
                try expect(hybrid.drop([final], context: context, asDonor: true), "A newer Donor replaces the previous pending choice")
            }
            gate.release()
            try await waitUntil { !hybrid.busy && context.lightRunners.isEmpty && !context.analysis.busy }
            try expect(hybrid.base == (asDonor ? source : final) && hybrid.donor == (asDonor ? final : nil)
                       && hybrid.asset?.url == hybrid.base && hybrid.donorAsset?.url == hybrid.donor,
                       "Retired metadata consumers cannot restore an older Base or Donor: " + scenario)
            let probes = context.logs.filter { $0.level == .command && $0.message.contains("-show_streams") }
            try expect(probes.count == 2 && context.analysis.reads[source]?.status == .ready,
                       "Source replacement reuses the in-flight Base read without reading a superseded Donor")
            hybrid.busy = true
            try expect(!hybrid.drop([source], context: context, asDonor: true), "A non-metadata operation still blocks source replacement")
            hybrid.busy = false
        }
        print("PASS: Hybrid accepts file/folder drops during metadata reading, preserves newer roles and reuses in-flight analysis")
    }
}
