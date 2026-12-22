import Foundation
import DoviRemuxerCore

struct RemuxWorkingFileStatus: Sendable {
    private var checkpoints: [RemuxRequest: [WorkingFileKind: FileStamp]] = [:]
    private(set) var statuses: [WorkingFileKind: WorkingFileStatus] = [:]

    init(_ plans: [RemuxPlan], pendingSources: Int, previous: Self? = nil,
         read: (RemuxPlan) throws -> [WorkingFileKind: FileStamp]) {
        var counts: [WorkingFileKind: Int] = [:], files: [WorkingFileKind: [FileStamp]] = [:]
        var skippedBy: [WorkingFileKind: Set<WorkingFileKind>] = [:]
        var pending = pendingSources
        for plan in plans {
            if Task.isCancelled { return }
            let request = plan.request
            guard let video = request.chosen.first(where: { $0.kind == .video }) else { pending += 1; continue }
            var kinds: [WorkingFileKind] = []
            if plan.fixesRPU {
                kinds.append(.hybridHEVC)
                if video.source.pathExtension.lowercased() != "hevc" || request.options.sampleSeconds != nil { kinds.append(.baseHEVC) }
                if plan.format == .mp4 { kinds.append(.muxMKV) }
            } else if plan.rebuildsMKVVideo {
                kinds.append(.baseHEVC)
            } else if plan.format == .mp4 && video.source.pathExtension.lowercased() == "hevc" {
                kinds.append(.muxMKV)
            }
            guard !kinds.isEmpty else { continue }
            let cached = previous?.checkpoints[request] ?? (try? read(plan)) ?? [:]
            checkpoints[request] = cached
            if kinds.contains(.muxMKV), cached[.muxMKV] != nil {
                for kind in kinds where kind != .muxMKV { skippedBy[kind, default: []].insert(.muxMKV) }
                kinds = [.muxMKV]
            } else if kinds.contains(.hybridHEVC), cached[.hybridHEVC] != nil {
                if kinds.contains(.baseHEVC) { skippedBy[.baseHEVC, default: []].insert(.hybridHEVC) }
                kinds.removeAll { $0 == .baseHEVC }
            }
            for kind in kinds {
                counts[kind, default: 0] += 1
                if let file = cached[kind] { files[kind, default: []].append(file) }
            }
        }
        for kind in [WorkingFileKind.baseHEVC, .hybridHEVC, .muxMKV] {
            let count = counts[kind, default: 0] + pending
            if count == 0 {
                statuses[kind] = skippedBy[kind].map { .skipped(reusing: Array($0)) }
                    ?? WorkingFileStatus(notNeeded: localized("Not needed for the current output."))
                continue
            }
            guard let files = files[kind] else { continue }
            let detail = files.count == count ? "" : "\n" + localized("Remaining sources will be processed normally.")
            let help = localized("Reusable for \(files.count)/\(count) sources.") + detail + "\n\n" + files.map(\.path).joined(separator: "\n")
            statuses[kind] = WorkingFileStatus(verified: files.count == count, help: help)
        }
    }
}
