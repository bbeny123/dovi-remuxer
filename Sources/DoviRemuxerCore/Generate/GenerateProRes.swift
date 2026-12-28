import Foundation
import Synchronization

extension GenerateJob {
    // The encoder copies color tags from frames. When only the container declares PQ, cm_analyze would read the MOV as SDR.
    private static let pqTags = "setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc"

    private func dependency(_ tool: GenerateDependencies.FELTool) throws -> URL {
        guard let found = GenerateDependencies.dependency(tool, configuration: configuration) else {
            throw DoviRemuxerError(localized("FEL requires \(tool.name). Configure it in Settings → Tools."))
        }
        return found
    }
    private func intermediateProRes(signature: String) throws -> URL {
        let store = try plan.workingStore()
        return try store.path(.prores, recipe: FileStamp.hash(signature))
    }

    private func baseCopyForProRes(_ prepared: GeneratePrepared) throws
        -> (store: WorkingFileStore, recipe: String, output: URL, filter: String?, metadata: WorkingFileMetadata)? {
        guard plan.resolvedOutput != .rpu, plan.options.fix.editorFile == nil,
              prepared.video.dvProfile != 7 || prepared.summary?.profile == 7 else { return nil }
        let losesEL = prepared.summary?.profile == 7 && keepsBL
        let hybrid = try plan.hybridPlan(generatedRPU: nil, fix: plan.options.fix)
        let store = try plan.workingStore(), recipe = try plan.baseHEVCRecipe(losesEL: losesEL)
        let existing = try losesEL
            ? reusableBaseLayer(store: store)
            : service.reusableWorkingFile(.baseHEVC, recipe: recipe, in: store, runner: runner, log: log)?.files.first
        guard existing == nil, hybrid.exportedBaseHEVC(losesEL: losesEL) == nil else { return nil }
        let profile = plan.outputsBL ? 8 : prepared.summary?.profile
        let (hdrFilter, hdr) = try hybrid.baseHEVCFilter(profile: profile, tools: tools, runner: runner, log: log)
        let filter = losesEL ? HybridPlan.baseLayerFilter(after: hdrFilter) : hdrFilter
        var metadata = WorkingFileMetadata()
        metadata.bitstreamHDR = hdr
        metadata.appliedHEVCColorFilter = hybrid.outputHEVCColorFilter
        return (store, recipe, try store.path(.baseHEVC, recipe: recipe), filter, metadata)
    }

    func prores(_ prepared: GeneratePrepared, rate: String, workspace: TaskWorkspace) throws -> (url: URL, frames: Int, stamp: FileStamp, baseHEVC: FileStamp?) {
        func removeLayers(_ expected: [FileStamp] = []) throws -> FileStamp? {
            let layers = try expected.isEmpty ? layerFiles() : expected.map(\.url)
            let retained = try workspace.withInputs(keepsBL ? Array(expected.prefix(1)) : []) { () -> FileStamp? in
                guard keepsBL, let bl = layers.first, FileManager.default.fileExists(atPath: bl.path) else { return nil }
                let stamp = try expected.first ?? FileStamp(bl)
                let store = try plan.workingStore()
                try store.remember(.baseHEVC, recipe: plan.baseHEVCRecipe(losesEL: true), files: [stamp], owned: workspace.owns(bl))
                return stamp
            }
            try removeIndexes(for: layers, workspace: workspace, expected: expected)
            for layer in layers where workspace.owns(layer) {
                if layer == layers[0], keepsBL { continue }
                try workspace.removeTemporary(layer)
            }
            return retained
        }
        if let movie = prepared.prores {
            if !movie.declaresPQ { workspace.emit("ProRes", .warning, localized("Input does not declare PQ. Check HDR and source validity before analysis.")) }
            return try workspace.withInputs([movie.stamp]) {
                try rememberProRes(at: movie.url, workspace: workspace, provenance: movie.provenance)
                let bl = try removeLayers()
                workspace.emit("ProRes", .reused, localized("ProRes found: \(movie.url.path)"))
                return (movie.url, movie.frames, movie.stamp, bl)
            }
        }
        if plan.source.pathExtension.lowercased() == "mov" {
            if prepared.video.transfer != "smpte2084" { workspace.emit("ProRes", .warning, localized("Input does not declare PQ. Check HDR and source validity before analysis.")) }
            workspace.emit("ProRes", .reused, localized("Using existing ProRes without copying or re-encoding."))
            return (plan.source, prepared.frames, try FileStamp(plan.source), nil)
        }
        let profile = plan.options.profile ?? plan.options.encoder.defaultProfile
        let provenance = try ProResProvenance(plan: plan, video: prepared.video, fel: prepared.fel && plan.options.reconstructFEL)
        let metadata = try provenance.json()
        // Renders without PQ tags used the previous signature.
        let signature = "pq-tags|" + metadata + (plan.options.newProResID.map { "|" + $0.uuidString } ?? "")
        let output = try intermediateProRes(signature: signature)
        func checked(_ movie: ProResMovie) throws -> Int {
            guard movie.matches(provenance, video: prepared.video) else { throw DoviRemuxerError(localized("ProRes has a mismatched format or provenance.")) }
            return movie.frames
        }
        if try workspace.completed("ProRes", inputs: [plan.source], settings: signature, outputs: [output]) {
            let stamp = try workspace.recordedFiles("ProRes", inputs: [plan.source], settings: signature, outputs: [output])[0]
            return try workspace.withInputs([stamp]) {
                let movie = try ProResMovie.read(output, tools: tools, runner: runner, log: log)
                let frames = try checked(movie)
                try rememberProRes(at: output, workspace: workspace)
                let bl = try removeLayers()
                workspace.emit("ProRes", .reused, localized("Reusing rendered ProRes."))
                return (output, frames, stamp, bl)
            }
        }
        try VideoTimestamps.validateDecodableStart(plan.source, tools: tools, runner: runner, log: log)
        var encoding = ["-c:v", plan.options.encoder.codec, "-profile:v", String(profile)]
        if plan.options.encoder == .software { encoding += ["-qscale:v", "4", "-vendor", "apl0", "-pix_fmt", profile >= 4 ? "yuva444p10le" : "yuv422p10le"] }
        encoding += ["-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", "-an", "-map_chapters", "-1", "-map_metadata", "-1",
                     "-movflags", "use_metadata_tags", "-metadata", ProResProvenance.tag + "=" + metadata]
        var frames = 0
        var renderedLayers: [FileStamp] = []
        let sourceExtension = plan.source.pathExtension.lowercased()
        let isTransport = ["ts", "m2ts"].contains(sourceExtension)
        let sharesBaseRead = !provenance.fel && (isTransport || ["mkv", "mp4"].contains(sourceExtension))
        let base = try sharesBaseRead ? baseCopyForProRes(prepared) : nil
        func render(_ movie: URL, raw: URL? = nil, timing: URL? = nil) throws {
            if provenance.fel {
                renderedLayers = try renderFEL(prepared, rate: rate, encoding: encoding, output: movie, workspace: workspace)
            } else {
                if prepared.fel { workspace.emit("ProRes", .warning, localized("BL only selected: FEL reconstruction is skipped.")) }
                if prepared.video.transfer != "smpte2084" { workspace.emit("ProRes", .warning, localized("Input does not declare PQ. Check HDR and source validity before analysis.")) }
                // Analyze Base in its own coordinates, before any container rotation or crop.
                var args = ["-noautorotate", "-apply_cropping", "codec"]
                if sourceExtension == "hevc" { args += ["-r", rate] }
                // FFmpeg rebases TS video and corrects transport discontinuities without -copyts.
                if timing != nil, !isTransport { args.append("-copyts") }
                args += ["-i", plan.source.path, "-map", "0:V:0", "-vf", "settb=expr=1/(\(rate)),setpts=N," + Self.pqTags, "-r", rate, "-fps_mode", "cfr"]
                args += encoding + [movie.path]
                if let raw {
                    if prepared.summary?.profile == 7, keepsBL {
                        workspace.emit("HEVC", .warning, localized("Output uses BL without EL; the FEL/MEL layer will be lost."))
                    }
                    args += ["-map", "0:V:0", "-c:v", "copy"]
                    if let filter = base?.filter { args += ["-bsf:v", filter] }
                    args += ["-f", "hevc", raw.path]
                }
                if let timing { args += VideoTimestamps.frameCRCArguments(timing) }
                let decodingFailed = Mutex(false)
                func run(_ decoding: [String]) throws {
                    try RemuxMux.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-stats"] + decoding + args, progressFrames: prepared.frames > 0 ? prepared.frames : nil, progressDuration: prepared.video.duration),
                                     tools: tools, runner: runner, job: plan.source, stage: "ProRes", source: plan.source) { event in
                        if event.level == .tool, event.message.contains("[dec:") || event.message.contains("Invalid data found") { decodingFailed.withLock { $0 = true } }
                        log(event)
                    }
                }
                // VideoToolbox ignores the left and top offsets of a crop written in the video.
                let probe = try JSONSerialization.jsonObject(with: tools.metadata.read(plan.source, query: .probe, tools: tools, runner: runner, log: log)) as? [String: Any]
                let stream = VideoDetails.primaryStream(in: probe?["streams"] as? [[String: Any]] ?? [])
                let isCropped = [("width", "coded_width"), ("height", "coded_height")].contains { stream?[$0] as? Int != stream?[$1] as? Int }
                do {
                    // Without -xerror, VideoToolbox silently drops the frames that follow damaged video.
                    try run(isCropped ? [] : ["-xerror", "-hwaccel", "videotoolbox"])
                } catch let error as ToolFailure {
                    guard !isCropped, decodingFailed.withLock({ $0 }) else { throw error }
                    workspace.emit("ProRes", .warning, localized("Hardware decoding failed. Rendering again with software decoding; check the source for damage."))
                    for file in [movie, raw, timing].compactMap({ $0 }) where FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
                    try run([])
                }
            }
            frames = try checked(ProResMovie.read(movie, tools: tools, runner: runner, log: log))
            if try MOVMasteringMinimum.repairInPlace(movie) > 0 { workspace.emit("MDL", .warning, localized("ProRes: minimum MDL repaired (0.0000 → 0.0001 nits). Video and maximum luminance are unchanged.")) }
        }
        let stamp: FileStamp
        let timing = sharesBaseRead && plan.options.fps.isEmpty && [.mkv, .mp4].contains(plan.resolvedOutput)
            ? [workspace.artifact(Self.proresTimingSettings, extension: "txt")] : []
        if base != nil || !timing.isEmpty {
            let outputs = timing + [base?.output, output].compactMap { $0 }
            let rawSettings = base.map { copy in copy.filter.map { copy.recipe + "|" + $0 } ?? copy.recipe }
            // Publish ProRes last so a completed render can resume with both side outputs available.
            let stamps = try workspace.stageFiles("ProRes", inputs: [plan.source],
                settings: timing.map { _ in Self.proresTimingSettings } + [rawSettings, signature].compactMap { $0 }, outputs: outputs) { indices, staging in
                let pending = Dictionary(uniqueKeysWithValues: zip(indices, staging))
                guard let movie = pending[outputs.count - 1] else { throw DoviRemuxerError(localized("Invalid ProRes staging outputs.")) }
                try render(movie, raw: base == nil ? nil : pending[timing.count], timing: timing.isEmpty ? nil : pending[0])
            }
            if let base {
                try base.store.remember(.baseHEVC, recipe: base.recipe, files: [stamps[timing.count]], owned: true, metadata: base.metadata)
            }
            stamp = stamps[outputs.count - 1]
        } else {
            stamp = try workspace.stage("ProRes", inputs: [plan.source], settings: signature, outputs: [output]) {
                try render($0[0])
            }[0]
        }
        let bl = try workspace.withInputs([stamp]) {
            try rememberProRes(at: output, workspace: workspace)
            return try removeLayers(renderedLayers)
        }
        return (output, frames, stamp, bl)
    }
    private func index(for stamp: FileStamp, workspace: TaskWorkspace) -> URL {
        workspace.artifact("FFMS2", settings: stamp.key, extension: "ffindex")
    }
    func removeIndexes(for layers: [URL], workspace: TaskWorkspace, expected: [FileStamp] = []) throws {
        let stamps = try expected.isEmpty ? layers.filter { FileManager.default.fileExists(atPath: $0.path) }.map(FileStamp.init) : expected
        for stamp in stamps {
            let file = index(for: stamp, workspace: workspace)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }
    var keepsBL: Bool { plan.outputsBL && [.hevc, .mkv, .mp4].contains(plan.resolvedOutput) }
    private static let felFrameCRCStage = "FEL Base frame timestamps"
    private static let proresTimingSettings = "ProRes Base frame timestamps"
    static func cachedBaseFrameCRC(_ source: URL, root: URL) -> FileStamp? {
        guard let folder = try? TemporaryStorage.operationDirectory(source, kind: "generate", root: root) else { return nil }
        return TaskWorkspace.cachedFiles("ProRes", inputs: [source], settings: proresTimingSettings, folder: folder).first
            ?? TaskWorkspace.cachedFiles(felFrameCRCStage, inputs: [source], settings: "", folder: folder).first
    }
    func layerFiles() throws -> [URL] {
        let store = try plan.workingStore()
        if let pair = try service.reusableWorkingFile(.felLayers, recipe: plan.felLayerRecipe(), in: store, runner: runner, log: log) {
            return pair.files.map(\.url)
        }
        return try ["BL", "EL"].map { try store.path(.felLayers, recipe: plan.felLayerRecipe(), component: $0) }
    }
    private func prepareFELLayers(_ video: VideoDetails, workspace: TaskWorkspace) throws -> [FileStamp] {
        let store = try plan.workingStore()
        let recipe = try plan.felLayerRecipe()
        if let candidate = try service.reusableWorkingFile(.felLayers, recipe: recipe, in: store, runner: runner, log: log) {
            // Matching files remain borrowed when their provenance is recorded.
            if !candidate.verified {
                workspace.emit(localized("BL + EL"), .warning, localized("Run accepted matching BL/EL files without provenance."))
                try workspace.checkInputs()
                try store.remember(.felLayers, recipe: recipe, files: candidate.files, owned: false)
            }
            workspace.emit(localized("BL + EL"), .reused, candidate.url.path)
            return candidate.files
        }

        let sourceExtension = plan.source.pathExtension.lowercased()
        let isTransport = ["ts", "m2ts"].contains(sourceExtension)
        let usesNativeSplit = sourceExtension == "mkv" && video.dvProfile == 7
        let layers: [HEVCLayer] = [.base, .enhancement]
        var files = layers.map(plan.exportedMKVLayer)
        // dovi_tool demux produces the pair. FFmpeg can write either layer by itself.
        if !usesNativeSplit, files.contains(nil) { files = [nil, nil] }
        let borrowed = files.compactMap { $0 }
        let missing = layers.indices.filter { files[$0] == nil }
        let destinations = try missing.map { try store.path(.felLayers, recipe: recipe, component: layers[$0].rawValue) }
        let stage = "FEL BL and EL"
        let logStage = localized("FEL BL and EL")

        func split(indices: [Int], files: [URL]) throws {
            let outputs: [String]
            let demux: ToolCommand?
            if usesNativeSplit {
                outputs = zip(indices, files).flatMap { index, file in
                    let mode = layers[index] == .base ? "bl" : "el_rpu"
                    return ["-map", "0:V:0", "-bsf:v", "dovi_split=mode=" + mode, "-c:v", "copy", "-f", "hevc", file.path]
                }
                demux = nil
            } else {
                let isRaw = plan.source.pathExtension == "hevc"
                let command = ToolCommand(tools["dovi_tool"], ["demux", "-i", isRaw ? plan.source.path : "-", "--bl-out", files[0].path, "--el-out", files[1].path])
                if isRaw {
                    _ = try runner.run(command, job: plan.source.lastPathComponent, stage: logStage, source: plan.source, log: log)
                    return
                }
                outputs = ["-map", "0:V:0", "-c:v", "copy", "-f", "hevc", "pipe:1"]
                demux = command
            }
            func run(timing: URL? = nil) throws {
                // Match Hybrid's timing pass, including FFmpeg's rebasing for TS discontinuities.
                var args = ["-v", "error", "-nostdin", "-stats"] + (timing != nil && !isTransport ? ["-copyts"] : [])
                args += ["-i", plan.source.path] + outputs
                if let timing { args += VideoTimestamps.frameCRCArguments(timing) }
                let commands = [ToolCommand(tools["ffmpeg"], args)] + [demux].compactMap { $0 }
                try RemuxMux.requiringCompleteInputs(log: log) {
                    _ = try runner.pipeline(commands, job: plan.source.lastPathComponent, stage: logStage, source: plan.source, log: $0)
                }
            }
            let captureTiming = (usesNativeSplit || isTransport) && keepsBL && [.mkv, .mp4].contains(plan.resolvedOutput) && plan.options.fps.isEmpty
            let timestamps = workspace.artifact(Self.felFrameCRCStage, extension: "txt")
            if captureTiming, try !workspace.completed(Self.felFrameCRCStage, inputs: [plan.source], outputs: [timestamps]) {
                try workspace.stage(Self.felFrameCRCStage, logStage: localized("Base timestamps"), inputs: [plan.source], outputs: [timestamps]) { timing in
                    try run(timing: timing[0])
                }
            } else {
                try run()
            }
        }

        return try workspace.withInputs(borrowed) {
            for file in borrowed {
                workspace.emit(localized("BL + EL"), .reused, localized("Existing HEVC from Export: ") + file.path)
            }
            let created: [FileStamp]
            if missing.isEmpty { created = [] }
            else if usesNativeSplit {
                // Keep each receipt usable even when the set of available exports changes after Stop.
                created = try workspace.stageFiles(stage, inputs: [plan.source], settings: missing.map { _ in recipe }, outputs: destinations) { indices, staging in
                    try split(indices: indices.map { missing[$0] }, files: staging)
                }
            } else {
                created = try workspace.stage(stage, inputs: [plan.source], settings: recipe, outputs: destinations) { staging in
                    try split(indices: missing, files: staging)
                }
            }
            for (index, file) in zip(missing, created) { files[index] = file }
            let pair = files.compactMap { $0 }
            try store.remember(.felLayers, recipe: recipe, files: pair, owned: borrowed.isEmpty)
            return pair
        }
    }

    private func renderFEL(_ prepared: GeneratePrepared, rate: String, encoding: [String], output: URL, workspace: TaskWorkspace) throws -> [FileStamp] {
        let vspipe = try dependency(GenerateDependencies.vspipe)
        let ffms = try dependency(GenerateDependencies.ffms2)
        let baker = try dependency(GenerateDependencies.felbaker)
        let stamps = try prepareFELLayers(prepared.video, workspace: workspace)
        let bl = URL(fileURLWithPath: stamps[0].path), el = URL(fileURLWithPath: stamps[1].path)
        return try workspace.withInputs(stamps) {
            func quoted(_ value: String) throws -> String {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
                return String(decoding: try encoder.encode(value), as: UTF8.self)
            }
            let script = workspace.artifact("FEL", extension: "vpy")
            let python = try """
            import vapoursynth as vs
            core = vs.core
            if not hasattr(core, 'ffms2'):
                core.std.LoadPlugin(\(quoted(ffms.path)))
            if not hasattr(core, 'fel'):
                core.std.LoadPlugin(\(quoted(baker.path)))
            bl = core.ffms2.Source(\(quoted(bl.path)), cachefile=\(quoted(index(for: stamps[0], workspace: workspace).path)), threads=4)
            el = core.ffms2.Source(\(quoted(el.path)), cachefile=\(quoted(index(for: stamps[1], workspace: workspace).path)), threads=4)
            if el.width != bl.width or el.height != bl.height:
                el = core.resize.Spline16(el, width=bl.width, height=bl.height)
            baked = core.fel.Bake(bl, el, no_resample=1)
            baked444 = core.resize.Spline16(baked, format=vs.YUV444P12)
            core.fel.ToRGB(baked444).set_output()
            """
            try python.write(to: script, atomically: true, encoding: .utf8)
            let args = ["-v", "error", "-nostdin", "-stats", "-f", "rawvideo", "-pixel_format", "gbrp16le", "-colorspace", "rgb", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-color_range", "pc", "-field_order", "progressive", "-video_size", "\(prepared.video.width)x\(prepared.video.height)", "-r", rate, "-i", "-"]
            if stamps.contains(where: { !FileManager.default.fileExists(atPath: index(for: $0, workspace: workspace).path) }) {
                log(LogEvent(job: plan.source.lastPathComponent, stage: "ProRes", source: plan.source, level: .stage,
                             message: localized("FFMS2 may need to index the BL and EL streams. Encoding progress may take several minutes to appear.")))
            }
            _ = try runner.pipeline([ToolCommand(vspipe, [script.path, "-"]), ToolCommand(tools["ffmpeg"], args + encoding + [output.path], progressFrames: prepared.frames > 0 ? prepared.frames : nil, progressDuration: prepared.video.duration)], job: plan.source.lastPathComponent, stage: "ProRes", source: plan.source, log: log)
            return stamps
        }
    }
}
