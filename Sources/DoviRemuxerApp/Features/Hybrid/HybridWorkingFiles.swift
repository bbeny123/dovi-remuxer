import SwiftUI
import DoviRemuxerCore

extension HybridModel {
    private func reusesFELBase(_ output: HybridOutput) -> Bool {
        [.hevc, .mkv, .mp4].contains(output) && GeneratePlan.outputsBL(
            transferLevels: operation == .generateTransfer, conversion: options.fix.convertP7, video: asset?.tracks.video)
    }
    var workingKinds: [WorkingFileKind] {
        guard rpuSource != nil else { return [] }
        let output = resolvedOutput
        var kinds: [WorkingFileKind] = []
        if output != .rpu {
            kinds += [.baseHEVC]
            if output != .hevc { kinds.append(.hybridHEVC) }
            if output == .mp4 { kinds.append(.muxMKV) }
            kinds.append(.finalRPU)
        }
        if operation.generates {
            if base?.pathExtension.lowercased() != "mov" {
                kinds.append(.prores)
                let reconstructsFEL = generationOptions.reconstructFEL
                    && (generationPrepared?.fel ?? (asset?.tracks.video?.dvProfile == 7))
                if reusesFELBase(output) || reconstructsFEL { kinds.append(.felLayers) }
            }
            kinds.append(.generatedRPU)
        }
        return kinds
    }
    var canResume: Bool {
        guard !folderChanged else { return false }
        return resolvedOutput != .rpu && (workingCandidates[.muxMKV] != nil || workingCandidates[.hybridHEVC] != nil)
            || workingCandidates[.finalRPU] != nil
            || operation.generates && workingCandidates[.generatedRPU] != nil
    }
    var workingStatuses: [WorkingFileKind: WorkingFileStatus] {
        let output = resolvedOutput
        var result = workingCandidates.mapValues(WorkingFileStatus.init)
        if operation.generates {
            if let movie = selectedProRes {
                result[.prores] = WorkingFileStatus(verified: !movie.needsReview, file: movie.url)
            } else if let base, base.pathExtension.lowercased() == "mov",
                      generationPrepared?.video.codec == "prores" || asset?.tracks.video?.codec == "prores" {
                result[.prores] = WorkingFileStatus(verified: true, file: base)
            }
        }
        func skip(_ kinds: [WorkingFileKind], reusing kind: WorkingFileKind) {
            for skipped in kinds { result[skipped] = .skipped(reusing: [kind]) }
        }
        if output != .rpu, let video = workingCandidates[.muxMKV] ?? workingCandidates[.hybridHEVC] {
            skip([.baseHEVC, .finalRPU, .prores, .generatedRPU, .felLayers], reusing: video.kind)
            if video.kind == .muxMKV { skip([.hybridHEVC], reusing: .muxMKV) }
        } else if workingCandidates[.finalRPU] != nil {
            skip([.prores, .generatedRPU, .felLayers], reusing: .finalRPU)
        } else if operation.generates, workingCandidates[.generatedRPU] != nil {
            skip([.prores], reusing: .generatedRPU)
            if reusesFELBase(output), workingCandidates[.baseHEVC] == nil, workingCandidates[.felLayers] != nil {
                skip([.baseHEVC], reusing: .felLayers)
            } else {
                skip([.felLayers], reusing: .generatedRPU)
            }
        } else if selectedProRes != nil {
            if reusesFELBase(output), workingCandidates[.felLayers] != nil {
                skip([.baseHEVC], reusing: .felLayers)
            } else {
                skip([.felLayers], reusing: .prores)
            }
        }
        // Discovery includes video checkpoints even when only RPU is requested.
        var relevant = Set(workingKinds + [.finalRPU])
        if output != .rpu { relevant.formUnion([.hybridHEVC, .muxMKV]) }
        if operation.generates { relevant.insert(.prores) }
        return result.filter { relevant.contains($0.key) }
    }
    var workingWarning: String? {
        let files = workingStatuses.filter { $0.value.state == .review }.map { $0.key.title }.sorted()
        guard !files.isEmpty else { return nil }
        return localized("Review working files: ") + files.joined(separator: ", ") + localized(". Provenance is missing; Run accepts reuse for this source and settings. Borrowed files are preserved.")
    }
    private func workingKey(_ context: RemuxModel, recipe: String) -> String {
        let kinds = workingKinds
        let exportedLayers = kinds.contains(.felLayers) ? context.exportedFELLayersRevision : 0
        return automaticKey + "|\(outputSubfolder)|\(recipe)|\(context.rpuRevision)|\(context.tempCleanupGeneration)|\(exportedLayers)|\(kinds)"
    }
    struct PreviewInputs: Equatable {
        let recipe: String
        let movies: [URL]
    }
    /// Run needs the copy that matches the final RPU, so only that one saves disk space.
    func selectBaseHEVC(losesEL: Bool) {
        guard workingCandidates[.baseHEVC] != nil else { return }
        workingCandidates[.baseHEVC] = baseHEVCCandidates[losesEL]
    }
    @discardableResult
    func refreshWorkingFiles(context: RemuxModel) async -> Bool {
        guard let base, rpuSource != nil, !Task.isCancelled else { return false }
        do {
            let store: WorkingFileStore, recipe: String, layerRecipe: String, baseRecipes: [(losesEL: Bool, recipe: String)]
            let generation: GeneratePlan?
            if operation.generates {
                let plan = try generatePlan.get()
                generation = plan
                store = try WorkingFileStore(source: base, output: plan.outputURL().deletingLastPathComponent(), temp: plan.options.remux.tempDirectory, options: plan.options.remux.workingFiles)
                recipe = try plan.workingRecipe(configuration: context.configuration)
                layerRecipe = try plan.felLayerRecipe()
                let losesEL = asset?.tracks.video?.dvProfile == 7 && plan.outputsBL
                baseRecipes = [(losesEL, try plan.baseHEVCRecipe(losesEL: losesEL))]
            } else {
                let plan = try plan.get(); store = try plan.workingStore(); recipe = try plan.workingRecipe(configuration: context.configuration)
                layerRecipe = recipe
                // The final RPU decides whether a Profile 7 Base keeps its EL.
                baseRecipes = try (asset?.tracks.video?.dvProfile == 7 ? [false, true] : [false]).map { ($0, try plan.baseHEVCRecipe(recipe, losesEL: $0)) }
                generation = nil
            }
            let key = workingKey(context, recipe: recipe)
            guard key != lastWorkingKey else { return true }
            // Include the main output's role for resumption even without a separate directory row.
            let kinds = Array(Set(workingKinds + [.finalRPU, .hybridHEVC, .muxMKV])).filter { $0 != .prores }
            let result = await Task.detached { Result {
                var found: [WorkingFileKind: WorkingFileCandidate] = [:]
                var bases: [Bool: WorkingFileCandidate] = [:]
                if kinds.contains(.baseHEVC) {
                    for (losesEL, recipe) in baseRecipes { bases[losesEL] = try store.candidates(.baseHEVC, recipe: recipe, loadL5: false).first }
                }
                for kind in kinds where kind != .baseHEVC {
                    found[kind] = try store.candidates(kind, recipe: kind == .felLayers ? layerRecipe : recipe, loadL5: false).first
                        ?? (kind == .felLayers ? generation?.exportedFELLayers() : nil)
                }
                let movies = base.pathExtension.lowercased() == "mov" ? [] : generation?.proResFiles(in: store.output) ?? []
                return (found, bases, movies)
            } }.value
            guard !Task.isCancelled, key == workingKey(context, recipe: recipe) else { return false }
            let (found, bases, movies) = try result.get()
            let currentRecipe = try operation.generates
                ? generatePlan.get().workingRecipe(configuration: context.configuration)
                : plan.get().workingRecipe(configuration: context.configuration)
            guard currentRecipe == recipe else { return false }
            lastWorkingKey = key
            workingFolder = outputSubfolder
            workingCandidates = found
            baseHEVCCandidates = bases
            workingCandidates[.baseHEVC] = bases[false] ?? bases[true]
            if let prepared { selectBaseHEVC(losesEL: prepared.losesEL) }
            previewInputs = PreviewInputs(recipe: recipe, movies: movies)
            if canResume { error = nil }
        } catch {
            workingCandidates = [:]
            workingFolder = nil
            lastWorkingKey = nil
            previewInputs = nil
        }
        return true
    }
}
