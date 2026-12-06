import Foundation
import DoviRemuxerCore

extension HybridModel {
    var diskAllocations: [DiskAllocation] {
        var reused = Set(workingCandidates.keys)
        if generationPrepared?.prores != nil { reused.insert(.prores) }
        let video = (workingCandidates[.muxMKV] ?? workingCandidates[.hybridHEVC])?.files.first
        let files = operation.generates
            ? try? generatePlan.get().diskAllocations(reused: reused, cachedVideo: video, renderingFEL: generationPrepared?.fel == true && generationOptions.reconstructFEL)
            : try? plan.get().diskAllocations(reused: reused, cachedVideo: video, losesEL: prepared?.losesEL)
        if let files { return files }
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
            let bytes: DiskBytes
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
    var workingLocations: [(source: URL, output: URL)] {
        let plans = currentPlanning?.plans ?? [:]
        return items.filter(\.selected).compactMap { item in
            guard let plan = plans[item.url],
                  let video = plan.request.chosen.first(where: { $0.kind == .video }) else { return nil }
            return (video.source, plan.output.deletingLastPathComponent())
        }
    }
    var workingKinds: [WorkingFileKind] {
        guard items.contains(where: \.selected) else { return [] }
        let rules = rules
        if items.contains(where: { $0.selected && $0.effectiveRPU(rules: rules).enabled }) { return [.baseHEVC, .hybridHEVC, .muxMKV] }
        var kinds: Set<WorkingFileKind> = []
        let plans = currentPlanning?.plans ?? [:]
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
