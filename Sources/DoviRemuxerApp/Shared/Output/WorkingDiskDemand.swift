import Foundation
import DoviRemuxerCore

extension HybridModel {
    private var reusedKinds: Set<WorkingFileKind> {
        Set(workingCandidates.keys).union(generationPrepared?.prores == nil ? [] : [.prores])
    }
    private var cachedVideo: FileStamp? {
        (workingCandidates[.muxMKV] ?? workingCandidates[.hybridHEVC])?.files.first
    }
    func plannedAllocations(_ plan: GeneratePlan) -> [DiskAllocation]? {
        try? plan.diskAllocations(reused: reusedKinds, cachedVideo: cachedVideo,
                                  renderingFEL: generationPrepared?.fel == true && generationOptions.reconstructFEL)
    }
    func plannedAllocations(_ plan: HybridPlan) -> [DiskAllocation]? {
        try? plan.diskAllocations(reused: reusedKinds, cachedVideo: cachedVideo, losesEL: prepared?.losesEL)
    }
    /// Used while the draft cannot form a plan yet.
    var draftAllocations: [DiskAllocation] {
        let reused = reusedKinds
        guard let base else { return [] }
        let temp = try? directories.workingDirectory
        let output = rpuOutputDirectory ?? base.deletingLastPathComponent()
        let sample = operation.generates ? nil : options.remux.sampleSeconds
        let size = DiskSpace.videoSize(base, asset: asset, sample: sample)
        let finalSize = [.mkv, .mp4].contains(resolvedOutput)
            ? DiskSpace.muxSize([base] + outputTracks.filter(\.selected).map(\.source),
                                assets: [asset, donorAsset].compactMap { $0 }, sample: sample) : size
        // For incomplete drafts, conservatively count the known destinations together.
        // An unresolved Custom path must not hide demand on the other volumes.
        var estimate: [DiskAllocation] = resolvedOutput == .rpu ? []
            : [DiskAllocation(localized("Final output"), directory: output, bytes: finalSize, start: 0)]
        for kind in workingKinds where !reused.contains(kind) {
            let bytes: Double
            switch kind {
            case .baseHEVC, .hybridHEVC, .felLayers, .muxMKV: bytes = size
            case .prores:
                if generationOptions.newProResID == nil, generationOptions.prores != nil { continue }
                bytes = DiskSpace.proresSize(base, asset: asset, fps: options.fps, profile: generationOptions.profile ?? generationOptions.encoder.defaultProfile)
            case .finalRPU, .generatedRPU: continue
            }
            if options.remux.workingFiles[kind].location == .temp, temp == nil { continue }
            if let directory = try? options.remux.workingFiles.directory(kind, source: base, output: output, temp: temp ?? output) {
                estimate.append(DiskAllocation(kind.title, directory: directory, bytes: bytes, start: 0))
            }
        }
        return estimate
    }
}

extension RemuxWorkspace {
    func workingLocations(_ plans: [URL: RemuxPlan]) -> [(source: URL, output: URL)] {
        return items.filter(\.selected).compactMap { item in
            guard let plan = plans[item.url],
                  let video = plan.request.chosen.video else { return nil }
            return (video.source, plan.output.deletingLastPathComponent())
        }
    }
    func workingKinds(_ plans: [URL: RemuxPlan], rules: BatchRules) -> [WorkingFileKind] {
        guard items.contains(where: \.selected) else { return [] }
        if items.contains(where: { $0.selected && $0.effectiveRPU(rules: rules).enabled }) { return [.baseHEVC, .hybridHEVC, .muxMKV] }
        var kinds: Set<WorkingFileKind> = []
        for source in items where source.selected {
            if let plan = plans[source.url] {
                if plan.restoresMKVDV { kinds.insert(.baseHEVC) }
                if plan.format == .mp4 { kinds.insert(.muxMKV) }
            } else if (source.customRules.contains(.container) ? source.format : format) == .mp4 {
                kinds.insert(.muxMKV)
            }
        }
        return [.baseHEVC, .muxMKV].filter(kinds.contains)
    }
}
