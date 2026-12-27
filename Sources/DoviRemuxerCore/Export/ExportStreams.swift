import Foundation
import Synchronization

extension ExportJob {
    func completedHEVC(_ layer: HEVCLayer, sampleSeconds: Double?, workspace: TaskWorkspace,
                       allowOtherExports: Bool = false) throws -> FileStamp? {
        let (stage, settings, output) = plan.hevcCheckpoint(layer, sampleSeconds: sampleSeconds)
        if sampleSeconds == plan.options.sampleSeconds, plan.items.contains(where: { $0.layer == layer }) {
            if try workspace.completed(stage, inputs: [plan.input], settings: settings, outputs: [output]) {
                return try workspace.recordedFiles(stage, inputs: [plan.input], settings: settings, outputs: [output]).first
            }
        } else if let file = try workspace.publishedFile(stage, inputs: [plan.input], settings: settings, output: output) {
            return file
        }
        guard allowOtherExports, sampleSeconds == nil else { return nil }
        let besideSource = plan.input.resolvingSymlinksInPath().deletingLastPathComponent()
        return try workspace.publishedFile(stage, inputs: [plan.input], settings: settings, filename: output.lastPathComponent, movedTo: besideSource)
    }
    func completedRPUVideo(sampleSeconds: Double?, pendingLayers: [HEVCLayer: URL] = [:],
                           workspace: TaskWorkspace) throws -> (layer: HEVCLayer, file: FileStamp)? {
        let joiningFull = pendingLayers[.combined] != nil
        if joiningFull {
            // Skip the joint source read only if Full can be muxed entirely from published layers.
            guard plan.dualTrackDV7 != nil, pendingLayers.count == 1,
                  try completedHEVC(.base, sampleSeconds: sampleSeconds, workspace: workspace, allowOtherExports: true) != nil else { return nil }
        }
        // When no video output needs the source, either compatible stream can supply the full RPU.
        if let el = try completedHEVC(.enhancement, sampleSeconds: sampleSeconds, workspace: workspace,
                                      allowOtherExports: (pendingLayers.isEmpty || joiningFull) && plan.enhancementLayer == true) {
            return (.enhancement, el)
        }
        // Keep the independent frame count for HEVC whose Dolby Vision status is unknown.
        guard !joiningFull, plan.hasDolbyVision,
              let full = try completedHEVC(.combined, sampleSeconds: sampleSeconds, workspace: workspace,
                                           allowOtherExports: pendingLayers.isEmpty) else { return nil }
        return (.combined, full)
    }
    func streams(originalRPUKey: String, excludingOriginals: Set<FileStamp>,
                 workspace: TaskWorkspace) throws -> (files: [URL], rpus: [String: FileStamp], tracks: [URL: FileStamp], missingRPUScope: String?) {
        let input = plan.input, options = plan.options
        let inputStamp = try FileStamp(input)
        let scope = options.sampleScope
        let hevcItems = plan.items.filter { $0.kind == .hevc }, selectedRPU = plan.items.first { $0.kind == .rpu }
        let reusedRPU: FileStamp? = if scope == "full", let selectedRPU {
            try workspace.publishedFile("Streams", inputs: [input], settings: scope + originalRPUKey, output: selectedRPU.output)
                ?? (originalRPUKey.isEmpty ? plan.publishedOriginalRPU(for: selectedRPU) : nil)
        } else { nil }
        let rpuItem = reusedRPU == nil ? selectedRPU : nil
        let includesFull = hevcItems.contains { $0.layer == .combined }
        let layerState = try ExportLayerState(plan)
        // Profile 7 describes the movie, not necessarily every short sample.
        var layered = options.sampleSeconds != nil && plan.enhancementLayer == true ? layerState.load() : plan.enhancementLayer
        func availableHEVC(_ items: [ExportPlan.Item]) -> [ExportPlan.Item] {
            items.filter { $0.layer!.isNeeded(hasEL: layered, includesFull: includesFull) }
        }
        func optionalLayers(_ items: [ExportPlan.Item]) -> Set<Int> {
            guard layered == nil else { return [] }
            return Set(items.indices.filter { !items[$0].layer!.isNeeded(hasEL: false, includesFull: includesFull) })
        }
        let tracks = plan.items.compactMap { item in item.track.map { (item, $0) } }
        let outputDirectory = plan.outputDirectory
        let expectedProfile = expectedRPUProfile
        let rawRPU = input.isRPU
        var needsFullRPU = false
        for item in plan.items where [.l5, .cuts, .edl].contains(item.kind) && plan.asset?.tracks.contains(where: { $0.kind == .video && $0.codec == "hevc" }) == true {
            let checkpoint = try plan.checkpoint(for: item, originalRPUKey: originalRPUKey)
            if try !workspace.completed(checkpoint.name, inputs: [input], settings: checkpoint.settings, outputs: [item.output]) { needsFullRPU = true }
        }
        var rpus: [String: FileStamp] = [:]
        var rpuSummary: RPUSummary?
        var files: [URL] = [], trackFiles: [URL: FileStamp] = [:], missingRPU = false, tracksHandled = false
        if let reusedRPU, let selectedRPU {
            try workspace.requireInputs([reusedRPU])
            rpus["full"] = reusedRPU
            files.append(selectedRPU.output)
            workspace.emit("Streams", .reused, selectedRPU.output.lastPathComponent)
        } else if needsFullRPU {
            rpus["full"] = try service.existingOriginalFile(input, outputDirectory: outputDirectory, expectedProfile: expectedProfile,
                                                           excluding: excludingOriginals, runner: runner, log: log)
                ?? workspace.publishedFile("Streams", inputs: [input], settings: "full" + originalRPUKey,
                                           output: outputDirectory.appendingPathComponent(TemporaryStorage.originalName(input)))
        }
        var streamFullRPU = needsFullRPU && rpus["full"] == nil
        if streamFullRPU, options.sampleSeconds != nil,
           try completedHEVC(.enhancement, sampleSeconds: nil, workspace: workspace) != nil {
            // Metadata can use full EL unless another pending export already needs the whole source.
            streamFullRPU = try tracks.contains { item, _ in
                guard !item.kind.supportsSample else { return false }
                let checkpoint = try plan.checkpoint(for: item)
                return try !workspace.completed(checkpoint.name, inputs: [input], settings: checkpoint.settings, outputs: [item.output])
            }
        }
        let rpuSeconds = streamFullRPU ? nil : options.sampleSeconds
        let rpuScope = ExportOptions.sampleScope(seconds: rpuSeconds)
        let rpuSettings = rpuScope == "full" ? rpuScope + originalRPUKey : rpuScope
        let needsRPU = rpuItem != nil && rpuScope == scope || streamFullRPU
        var reuseEL = needsRPU && rpuScope == scope && plan.enhancementLayer == true && layered != false
            && hevcItems.contains { $0.layer == .enhancement }
        if reuseEL, plan.canStreamFullELWithRPU {
            // Reuse a completed layer or split the existing Full without reopening the container.
            reuseEL = try completedHEVC(.enhancement, sampleSeconds: nil, workspace: workspace) != nil
                || completedHEVC(.combined, sampleSeconds: nil, workspace: workspace) != nil
        }

        // Keep per-output checkpoints while producing missing streams in one source read.
        func withTracks(_ work: ([(ExportPlan.Item, Track)], [URL]) throws -> Void) throws {
            var ran = false
            if !tracks.isEmpty && !tracksHandled {
                let settings = try tracks.map { try plan.checkpoint(for: $0.0).settings }
                let outputs = tracks.map { $0.0.output }
                let optional = Set(tracks.indices.filter { options.sampleSeconds != nil && tracks[$0].0.kind == .topsubs })
                let published = try workspace.stageFiles("Tracks", inputs: [input], settings: settings, outputs: outputs, optional: optional) { indices, destinations in
                    ran = true
                    var missing: [((ExportPlan.Item, Track), URL)] = []
                    for (index, destination) in zip(indices, destinations) {
                        // Another topsubs mode or directory may already hold the same SUP.
                        if tracks[index].0.kind == .topsubs,
                           let file = try workspace.publishedFile("Tracks", inputs: [input], settings: settings[index],
                                                                  filename: outputs[index].lastPathComponent, movedTo: nil) {
                            try workspace.withInputs([file]) { try runner.copyFile(URL(fileURLWithPath: file.path), to: destination) }
                        } else { missing.append((tracks[index], destination)) }
                    }
                    try work(missing.map(\.0), missing.map(\.1))
                    for (index, file) in zip(indices, destinations) where optional.contains(index) {
                        try removeEmptySUP(file)
                    }
                }
                // Tracks share an output directory. Keep their published stamps even if that directory is retargeted later.
                let stampsByName = Dictionary(uniqueKeysWithValues: published.map { (URL(fileURLWithPath: $0.path).lastPathComponent, $0) })
                for (index, output) in outputs.enumerated() {
                    guard let stamp = stampsByName[output.lastPathComponent] else {
                        if optional.contains(index) { continue }
                        throw DoviRemuxerError(localized("Working file changed before reuse."))
                    }
                    if !optional.contains(index) || stamp.size > 0 { trackFiles[output] = stamp }
                }
                tracksHandled = true
            }
            if !ran { try work([], []) }
        }

        @discardableResult
        func run(hevc: [HEVCLayer: URL] = [:], rpu: URL? = nil, tracks: [(ExportPlan.Item, Track)], outputs: [URL], source: URL? = nil) throws -> Bool {
            if rpu != nil { try checkRPUPrefix(stamp: inputStamp, sampleSeconds: rpuSeconds) }
            let layers = hevc.filter { $0.key != .combined }
            let inspectLayers = layered == nil && (!layers.isEmpty || hevc[.combined] != nil && hevcItems.contains { $0.layer != .combined })
            let canDemuxFromFull = rpu == nil && tracks.isEmpty && !layers.isEmpty && hevc[.combined] == nil
            let full = canDemuxFromFull || inspectLayers && !layers.isEmpty && hevc[.combined] == nil
                ? try completedHEVC(.combined, sampleSeconds: options.sampleSeconds, workspace: workspace,
                                    allowOtherExports: canDemuxFromFull) : nil
            if let full { try workspace.requireInputs([full]) }
            let existingFull = full.map { URL(fileURLWithPath: $0.path) }
            if canDemuxFromFull, let existingFull, let layered {
                if layered {
                    _ = try runner.run(plan.demuxCommand(source: existingFull.path, outputs: layers, tools: tools), job: input.lastPathComponent, stage: localized("HEVC layers"), source: input, log: log)
                } else if let bl = hevc[.base] { try runner.copyFile(existingFull, to: bl) }
                return true
            }
            let streamedLayers = inspectLayers && plan.enhancementLayer == true && !layers.isEmpty
                && (rpu == nil || source == nil && plan.isDV7MKV)
            let countVideoFrames = hevc[.combined] != nil
                && (reuseEL && options.sampleSeconds == nil || missingRPU && rpuSeconds == options.sampleSeconds)
            let absent = NoRPUResult(), counter = FFmpegProgress(), noEL = Mutex(false)
            let doviTool = tools["dovi_tool"]
            let sink = counter.sink(tool: tools["ffmpeg"].lastPathComponent) { event in
                absent.observe(event, tool: doviTool.lastPathComponent)
                if event.level == .tool, event.tool == doviTool.lastPathComponent,
                   event.message.contains("Operation not permitted (os error 1)") || event.message.contains("No enhancement layer was found") {
                    noEL.withLock { $0 = true }
                }
                log(event)
            }
            do {
                let videoSource = source ?? (canDemuxFromFull ? existingFull : nil)
                var destinations = hevc
                var join: ToolCommand?
                var temporary: [URL] = []
                defer { for file in temporary { try? FileManager.default.removeItem(at: file) } }
                if plan.dualTrackDV7 != nil, let full = destinations.removeValue(forKey: .combined) {
                    // The workspace lock owns these paths across retries, even when a layer can now be reused.
                    let baseScratch = workspace.artifact("Join.BL", extension: "hevc")
                    let enhancementScratch = workspace.artifact("Join.EL", extension: "hevc")
                    for file in [baseScratch, enhancementScratch] where FileManager.default.fileExists(atPath: file.path) {
                        try FileManager.default.removeItem(at: file)
                    }
                    func layerFile(_ layer: HEVCLayer, scratch: URL) throws -> URL {
                        if let file = destinations[layer] { return file }
                        if let stamp = try completedHEVC(layer, sampleSeconds: nil, workspace: workspace, allowOtherExports: true) {
                            try workspace.requireInputs([stamp])
                            return URL(fileURLWithPath: stamp.path)
                        }
                        destinations[layer] = scratch
                        temporary.append(scratch)
                        return scratch
                    }
                    let base = try layerFile(.base, scratch: baseScratch)
                    let enhancement = try layerFile(.enhancement, scratch: enhancementScratch)
                    join = DualTrackDV7.muxCommand(base: base, enhancement: enhancement, output: full, tools: tools)
                }
                if !destinations.isEmpty || rpu != nil || !tracks.isEmpty {
                    let commands = plan.streamCommands(hevc: destinations, rpu: rpu, fullRPU: rpuSeconds == nil, tracks: tracks, outputs: outputs,
                                                       inspectLayers: inspectLayers, countVideoFrames: countVideoFrames, layered: layered, source: videoSource, tools: tools)
                    let readsWhole = options.sampleSeconds == nil || rpu != nil && rpuSeconds == nil || tracks.contains { !$0.0.kind.supportsSample }
                    try RemuxMux.requiringCompleteInputs(sample: !readsWhole, log: sink) {
                        _ = try runner.pipeline(commands, job: input.lastPathComponent, stage: localized("Stream export"), source: input, log: $0)
                    }
                }
                if let join {
                    _ = try runner.run(join, job: input.lastPathComponent, stage: localized("HEVC layers"), source: input, log: log)
                }
            } catch let error as ToolFailure where rpu != nil && absent.explains(error, tools: tools) {
                // A failed producer leaves partial files. Let both staging scopes discard them before retrying without RPU.
                if error.command.executable == tools["ffmpeg"] {
                    try service.rememberNoRPU(input, stamp: inputStamp, scope: rpuScope)
                    throw NoRPUMetadata()
                }
            } catch let error as ToolFailure where inspectLayers && rpu == nil && error.command.executable == doviTool
                && error.exitCode == 1 && noEL.withLock({ $0 }) && counter.outputBytes == 0 {
                // An EL-only consumer may fail on an empty layer. The successful
                // producer's final zero count establishes absence independently.
            }
            if inspectLayers {
                guard let bytes = counter.outputBytes else { throw DoviRemuxerError(localized("Could not determine whether HEVC contains an enhancement layer.")) }
                layered = bytes > 0
                if bytes == 0 {
                    let manager = FileManager.default
                    // A layer-only pass can leave a partial BL when the sample lacks EL.
                    for (layer, output) in layers where !layer.isNeeded(hasEL: false, includesFull: includesFull) || streamedLayers && layer == .base {
                        if manager.fileExists(atPath: output.path) { try manager.removeItem(at: output) }
                    }
                    if streamedLayers, !includesFull, let bl = hevc[.base] {
                        if let existingFull { try runner.copyFile(existingFull, to: bl) }
                        else { try run(hevc: [.base: bl], tracks: [], outputs: []) }
                    }
                } else if !streamedLayers, !layers.isEmpty {
                    try finishLayerOutputs(hevc, existingFull: existingFull)
                }
                try layerState.save(bytes > 0)
            }
            // The EL/RPU output of a full Profile 7 source carries one packet per picture.
            if !inspectLayers, rpu != nil || countVideoFrames {
                try service.rememberFrameCount(input, stamp: inputStamp, seconds: rpuSeconds, frames: counter.frames)
            }
            if let rpu {
                if absent.absent {
                    try service.rememberNoRPU(input, stamp: inputStamp, scope: rpuScope)
                    return false
                }
                let summary = try service.summary(rpu, runner: runner, log: log)
                rpuSummary = summary
                if inspectLayers, plan.isDV7MKV {
                    // Progress counts the EL probe; DV7 has one RPU per picture.
                    try service.rememberFrameCount(input, stamp: inputStamp, seconds: rpuSeconds, frames: summary.frames)
                }
            }
            return true
        }

        let jointRPU = !rawRPU && needsRPU && !reuseEL
            && (hevcItems.isEmpty || includesFull || layered == false || plan.canSplitLayersWithRPU)
        if jointRPU {
            let explicitRPU = rpuItem != nil && rpuScope == scope
            let rpuOutput: URL
            if explicitRPU { rpuOutput = rpuItem!.output }
            else {
                let location = service.configuration.rpuLocation
                let directory = try location.directory(source: input, output: outputDirectory, temp: workspace.folder)
                let name = try TemporaryStorage.originalName(input)
                let destination = directory.appendingPathComponent(name)
                // A stale sidecar may occupy the configured location for an implicit extraction.
                let useTemp = try location == .temp || FileManager.default.fileExists(atPath: destination.path)
                    && workspace.publishedFile("Streams", inputs: [input], settings: rpuSettings, output: destination) == nil
                rpuOutput = useTemp ? workspace.folder.appendingPathComponent(TemporaryStorage.internalName(name)) : destination
            }
            let existing = if rpuSeconds != nil {
                service.cachedExtractionFile(input, sample: RPUSample(seconds: rpuSeconds), outputDirectory: outputDirectory)
            } else if needsFullRPU {
                rpus["full"]
            } else {
                try service.existingOriginalFile(input, outputDirectory: outputDirectory, expectedProfile: expectedProfile,
                                                 excluding: excludingOriginals, runner: runner, log: log)
            }
            let readyRPU = try existing != nil || workspace.completed("Streams", inputs: [input], settings: rpuSettings, outputs: [rpuOutput])
            // When layer demux needs the pipe, publish Full HEVC and RPU first so demux can reuse the completed file.
            let available = availableHEVC(hevcItems)
            let deferLayers = !readyRPU && !plan.canSplitLayersWithRPU && (layered == true || plan.enhancementLayer == true && layered == nil)
            let jointHEVC = deferLayers ? available.filter { $0.layer == .combined } : available
            let outputs = jointHEVC.map(\.output) + [rpuOutput]
            let settings = try jointHEVC.map { try plan.checkpoint(for: $0).settings } + [rpuSettings]
            do {
                let optional = optionalLayers(jointHEVC).union([outputs.count - 1])
                var copiedFrom: FileStamp?
                var embedded = false
                let published = try workspace.stageFiles("Streams", inputs: [input], settings: settings, outputs: outputs, optional: optional,
                    exportedEmbeddedRPU: { rpuSeconds == nil && $0 == outputs.count - 1 ? embedded : nil }) { indices, destinations in
                    let pending = Dictionary(uniqueKeysWithValues: zip(indices, destinations))
                    let hevc = Dictionary(uniqueKeysWithValues: jointHEVC.enumerated().compactMap { index, item in pending[index].map { (item.layer!, $0) } })
                    let rpu = pending[outputs.count - 1]
                    try withTracks { tracks, trackFiles in
                        if let rpu, let existing {
                            rpuSummary = try copyRPU(existing, to: rpu, workspace: workspace)
                            copiedFrom = existing
                            if rpuSeconds == nil { embedded = service.isFullExtraction(existing, from: input) }
                            if !hevc.isEmpty || !tracks.isEmpty { try run(hevc: hevc, tracks: tracks, outputs: trackFiles) }
                            return
                        }
                        var source: URL?
                        if let rpu, tracks.isEmpty, hevc.isEmpty || rpuScope == scope,
                           let video = try completedRPUVideo(sampleSeconds: rpuSeconds, pendingLayers: hevc, workspace: workspace) {
                            if video.layer == .combined, hevc[.base] != nil, plan.canFilterBaseWithRPU {
                                try workspace.requireInputs([video.file])
                                source = URL(fileURLWithPath: video.file.path)
                            } else {
                                let extracted = try service.extractedFile(input, sampleSeconds: rpuSeconds, outputDirectory: outputDirectory,
                                                                          persistIntermediate: false, expectedProfile: expectedProfile, excludingOriginals: excludingOriginals,
                                                                          directInput: video.file, runner: runner, log: log)
                                let summary = try copyRPU(extracted, to: rpu, workspace: workspace)
                                rpuSummary = summary
                                if hevc[.combined] != nil {
                                    try service.rememberFrameCount(input, stamp: inputStamp, seconds: rpuSeconds, frames: summary.frames)
                                }
                                copiedFrom = extracted
                                if rpuSeconds == nil { embedded = service.isFullExtraction(extracted, from: input) }
                                if !hevc.isEmpty { try run(hevc: hevc, tracks: tracks, outputs: trackFiles) }
                                return
                            }
                        }
                        if try !run(hevc: hevc, rpu: rpu, tracks: tracks, outputs: trackFiles, source: source) {
                            missingRPU = true
                            if let rpu, FileManager.default.fileExists(atPath: rpu.path) { try FileManager.default.removeItem(at: rpu) }
                        } else { embedded = rpu != nil }
                    }
                }
                if missingRPU { workspace.emit("RPU", .warning, NoRPUMetadata().localizedDescription) }
                else if let output = published.last {
                    if let rpuSummary { try service.persistSummary(rpuSummary, for: output, runner: runner) }
                    rpus[rpuScope] = copiedFrom ?? output
                }
                files += availableHEVC(jointHEVC).map(\.output)
                if explicitRPU && !missingRPU { files.append(rpuOutput) }
            } catch is NoRPUMetadata { missingRPU = true; workspace.emit("RPU", .warning, NoRPUMetadata().localizedDescription) }
        }
        let pendingHEVC = availableHEVC(hevcItems).filter { !files.contains($0.output) }
        if !pendingHEVC.isEmpty {
            let settings = try pendingHEVC.map { try plan.checkpoint(for: $0).settings }
            try workspace.stageFiles("Streams", inputs: [input], settings: settings, outputs: pendingHEVC.map(\.output), optional: optionalLayers(pendingHEVC)) { indices, destinations in
                let hevc = Dictionary(uniqueKeysWithValues: zip(indices, destinations).map { (pendingHEVC[$0.0].layer!, $0.1) })
                try withTracks { pending, trackFiles in try run(hevc: hevc, tracks: pending, outputs: trackFiles) }
            }
            files += availableHEVC(pendingHEVC).map(\.output)
        }
        if layered == false, hevcItems.contains(where: { $0.layer == .enhancement }) {
            workspace.emit("EL", .warning, localized("EL skipped: no enhancement layer in the requested video."))
        }
        if layered == false, includesFull, hevcItems.contains(where: { $0.layer == .base }) {
            workspace.emit("BL", .stage, localized("BL skipped: identical to Full HEVC."))
        }
        if !tracks.isEmpty {
            if !tracksHandled {
                try withTracks { pending, trackFiles in
                    if !pending.isEmpty { try run(tracks: pending, outputs: trackFiles) }
                }
            }
            files += tracks.map(\.0).filter { trackFiles[$0.output] != nil && ($0.images == nil || options.topsubsOutput != .images) }.map(\.output)
        }
        return (files, rpus, trackFiles, missingRPU ? rpuScope : nil)
    }
}
