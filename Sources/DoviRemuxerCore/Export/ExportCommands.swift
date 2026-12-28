import Foundation

extension ExportPlan {
    var hevcColorFilter: String? { asset?.tracks.video?.exportHEVCColorFilter }
    var isDV7MKV: Bool {
        input.pathExtension.lowercased() == "mkv" && asset?.tracks.video?.dvProfile == 7
    }

    private func rpuPipeFilter(full: Bool, source: URL?) -> String? {
        // Short samples can contain RPU but no EL pictures for dovi_tool to parse.
        source == nil && (full || options.sampleSeconds == nil) && isDV7MKV ? "dovi_split=mode=el_rpu" : nil
    }

    var canFilterBaseWithRPU: Bool {
        // A short sample can lack EL even when the full source is dual-layer.
        options.sampleSeconds == nil && enhancementLayer == true && options.layers.contains(.base) && !options.layers.contains(.enhancement)
    }

    var canSplitLayersWithRPU: Bool { dualTrackDV7 != nil || isDV7MKV || canFilterBaseWithRPU }
    var canStreamFullELWithRPU: Bool { (dualTrackDV7 != nil || isDV7MKV) && options.sampleSeconds == nil }

    public func commands(tools: Tools) -> [String] {
        commands(tools: tools, pictureVideo: nil)
    }

    package func resolvedCommands(tools: Tools, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> [String] {
        let video: VideoDetails? = if options.toneMap != .none, items.contains(where: { $0.kind == .png }) {
            try VideoDetails.read(input, frameMetadata: true, tools: tools, runner: runner, log: log)
        } else { nil }
        return commands(tools: tools, pictureVideo: video)
    }

    private func commands(tools: Tools, pictureVideo: VideoDetails?) -> [String] {
        var commands: [String] = [], grouped = Set<ExportKind>()
        let tracks = items.compactMap { item in item.track.map { (item, $0) } }
        let hevc = items.filter { $0.kind == .hevc && (!needsLayerConfirmation || $0.layer == .combined) }
        let rpu = items.first { $0.kind == .rpu }
        if needsLayerConfirmation {
            commands.append(localized("BL/EL: layers will be checked at Run."))
            grouped.insert(.hevc)
        }
        let combined = hevc.first { $0.layer == .combined }
        let el = enhancementLayer == true && !canStreamFullELWithRPU ? hevc.first { $0.layer == .enhancement } : nil
        let rawRPU = input.isRPU
        let jointRPU = rpu != nil && !rawRPU && el == nil
            && (hevc.isEmpty || combined != nil || enhancementLayer == false || canSplitLayersWithRPU)
        if !hevc.isEmpty || jointRPU || !tracks.isEmpty {
            let separateDemux = jointRPU && enhancementLayer == true && !canSplitLayersWithRPU && hevc.contains { $0.layer != .combined }
            let streams = separateDemux ? hevc.filter { $0.layer == .combined } : hevc
            var destinations = Dictionary(uniqueKeysWithValues: streams.map { ($0.layer!, $0.output) })
            let rpuOutput = jointRPU ? rpu?.output : nil
            if dualTrackDV7 != nil, let full = destinations.removeValue(forKey: .combined) {
                commands.append(dualTrackHEVCCommands(full: full, layers: destinations, rpu: rpuOutput, tracks: tracks, tools: tools))
            } else {
                commands.append(streamCommands(hevc: destinations, rpu: rpuOutput, tracks: tracks, outputs: tracks.map { $0.0.output }, tools: tools)
                    .map(\.shellDescription).joined(separator: " | "))
            }
            if separateDemux, let combined {
                commands.append(demuxCommand(source: combined.output.path, outputs: Dictionary(uniqueKeysWithValues: hevc.map { ($0.layer!, $0.output) }), tools: tools).shellDescription)
            }
            if !hevc.isEmpty { grouped.insert(.hevc) }
            if jointRPU { grouped.insert(.rpu) }
        }
        commands += items.filter { !grouped.contains($0.kind) && $0.track == nil }.map { item in
            if item.kind == .png, options.toneMap == .none || pictureVideo != nil {
                return pictureCommand(seconds: item.seconds!, output: item.output, video: pictureVideo, tools: tools).shellDescription
            }
            if item.kind == .rpu {
                if rawRPU {
                    if options.sampleSeconds != nil { return localized("Prepare RPU sample → \(item.output.path)") }
                    return localized("Copy original RPU → \(item.output.path)")
                }
                if let el {
                    return RPUService.extractionCommand(input: el.output.path, output: item.output, tools: tools).shellDescription
                }
                return streamCommands(rpu: item.output, tools: tools).map(\.shellDescription).joined(separator: " | ")
            }
            let output = options.topsubsOutput == .images ? item.images ?? item.output : item.output
            return "\(item.kind.title) → \(output.path)"
        }
        return commands
    }

    private func dualTrackHEVCCommands(full: URL, layers: [HEVCLayer: URL], rpu: URL?, tracks: [(Item, Track)], tools: Tools) -> String {
        let template = options.tempDirectory.appendingPathComponent(".dovi-export.XXXXXXXX")
        var destinations = layers, expansions: [String: String] = [:]
        for layer in [HEVCLayer.base, .enhancement] where destinations[layer] == nil {
            let path = template.appendingPathComponent(layer.fileSuffix)
            destinations[layer] = path
            expansions[path.path] = "\"$scratch/\(layer.fileSuffix)\""
        }

        var lines = ["set -o pipefail"]
        if !expansions.isEmpty {
            let mkdir = ToolCommand(URL(fileURLWithPath: "/bin/mkdir"), ["-p", options.tempDirectory.path])
            let mktemp = ToolCommand(URL(fileURLWithPath: "/usr/bin/mktemp"), ["-d", template.path])
            lines += [mkdir.shellDescription + " || exit 1", "scratch=$(\(mktemp.shellDescription)) || exit 1",
                      #"trap '/bin/rm -rf -- "$scratch"' EXIT"#, "trap 'exit 1' HUP INT TERM"]
        }
        let extraction = streamCommands(hevc: destinations, rpu: rpu, tracks: tracks, outputs: tracks.map { $0.0.output }, tools: tools)
            .map { $0.shellDescription(expandingArguments: expansions) }.joined(separator: " | ")
        let mux = DualTrackDV7.muxCommand(base: destinations[.base]!, enhancement: destinations[.enhancement]!, output: full, tools: tools)
        lines += [extraction + " &&", mux.shellDescription(expandingArguments: expansions)]
        return (["("] + lines.map { "    " + $0 } + [")"]).joined(separator: "\n")
    }

    func streamCommands(hevc: [HEVCLayer: URL] = [:], rpu: URL? = nil, fullRPU: Bool = false, tracks: [(Item, Track)] = [], outputs: [URL] = [], inspectLayers: Bool = false, countVideoFrames: Bool = false, layered: Bool? = nil, source: URL? = nil, tools: Tools) -> [ToolCommand] {
        // A non-DV source may still need the independent frame count from ffmpeg for Hybrid.
        if let rpu, hevc.isEmpty, tracks.isEmpty, !inspectLayers, !countVideoFrames, source == nil,
           fullRPU || options.sampleSeconds == nil {
            // dovi_tool identifies its input format by the case-sensitive extension.
            let rawVideo = input.pathExtension == "hevc" && hasDolbyVision
            let profile8Matroska = input.pathExtension == "mkv" && asset?.tracks.video?.dvProfile == 8
            if rawVideo || profile8Matroska && tools.readsMatroskaRPU(input) {
                return [RPUService.extractionCommand(input: input.path, output: rpu, tools: tools)]
            }
        }
        let videoInput = source ?? input
        let pair = source == nil ? dualTrackDV7 : nil
        // A completed Full output already has the requested sample boundaries.
        let seconds = source == nil ? options.sampleSeconds : nil
        let colorFilter = source == nil ? hevcColorFilter : nil
        let onlyEL = inspectLayers && rpu == nil && hevc[.base] == nil && hevc[.combined] == nil
        let filterBase = pair == nil && rpu != nil && hevc[.base] != nil && canFilterBaseWithRPU
        let separatesLayers = pair == nil && (hevc[.base] != nil || hevc[.enhancement] != nil) && ((layered ?? enhancementLayer) == true || onlyEL)
        let splitsMKV = separatesLayers && source == nil && isDV7MKV
        let demux = separatesLayers && !splitsMKV && !filterBase
        if rpu == nil, !inspectLayers, tracks.isEmpty, seconds == nil, videoInput.pathExtension.lowercased() == "hevc" {
            if hevc.count == 1, let full = hevc[.combined] {
                return [ToolCommand(URL(fileURLWithPath: "/bin/cp"), ["-c", videoInput.path, full.path])]
            }
            if demux, hevc[.combined] == nil, videoInput.pathExtension == "hevc" {
                return [demuxCommand(source: videoInput.path, outputs: hevc, tools: tools)]
            }
        }
        var args = ["-v", "error", "-nostdin"] + (rpu != nil || inspectLayers || countVideoFrames ? FFmpegProgress.arguments : ["-stats"]) + ["-i", videoInput.path]
        var consumer: ToolCommand?
        if inspectLayers {
            args += ["-map", "0:V:0"]
            if let seconds { args += ["-t", String(seconds)] }
            args += ["-c:v", "copy", "-bsf:v", "filter_units=pass_types=63", "-f", "hevc", "-y", "/dev/null"]
        }
        // Keep full RPU before shorter HEVC outputs when recording source frame counts.
        if let rpu {
            args += videoOutputArguments(output: "pipe:1", sampleSeconds: fullRPU ? nil : seconds,
                                         bitstreamFilter: rpuPipeFilter(full: fullRPU, source: source), index: pair?.enhancement)
            consumer = RPUService.extractionCommand(input: "-", output: rpu, tools: tools)
        }
        for layer in HEVCLayer.allCases {
            if let output = hevc[layer], layer == .combined || splitsMKV || !demux && (!inspectLayers || layer != .enhancement) {
                let filter: String? = switch layer {
                case .base where splitsMKV: "dovi_split=mode=bl"
                case .enhancement where splitsMKV: "dovi_split=mode=el_rpu"
                case .base where filterBase: (colorFilter ?? "hevc_mp4toannexb") + ",filter_units=remove_types=62|63"
                case .enhancement where pair != nil: nil
                default: colorFilter
                }
                args += videoOutputArguments(output: output.path, sampleSeconds: seconds, bitstreamFilter: filter,
                                             index: layer == .enhancement ? pair?.enhancement : pair?.base)
            }
        }
        if demux {
            args += videoOutputArguments(output: "pipe:1", sampleSeconds: seconds, bitstreamFilter: colorFilter)
            consumer = demuxCommand(source: "-", outputs: hevc, tools: tools)
        }
        // FFmpeg starts TS at its earliest selected stream. Read the video too, so that subtitles keep their movie time.
        if hevc.isEmpty, rpu == nil, !inspectLayers, ["ts", "m2ts"].contains(input.pathExtension.lowercased()),
           asset?.tracks.video != nil, tracks.contains(where: { $0.0.kind == .topsubs }) {
            args += ["-map", "0:V:0", "-c:v", "copy"] + (seconds.map { ["-t", String($0)] } ?? []) + ["-f", "null", "-"]
        }
        args += trackOutputArguments(tracks, outputs: outputs)
        return [ToolCommand(tools["ffmpeg"], args)] + (consumer.map { [$0] } ?? [])
    }
    func demuxCommand(source: String, outputs: [HEVCLayer: URL], tools: Tools) -> ToolCommand {
        let base = outputs[.base].map { ["-b", $0.path] } ?? ["--el-only"]
        return ToolCommand(tools["dovi_tool"], ["demux"] + base + ["-e", outputs[.enhancement]?.path ?? "/dev/null", source])
    }
    func pictureCommand(seconds: Double, output: URL, video: VideoDetails?, tools: Tools) -> ToolCommand {
        let seek = input.pathExtension.lowercased() == "hevc" ? [] : ["-ss", String(seconds)]
        let filters = video.flatMap(options.toneMap.filter(for:)).map { ["-vf", $0] } ?? []
        let map = (dualTrackDV7 ?? video?.dualTrackDV7).map { "0:\($0.base)" } ?? "0:V:0"
        return ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin"] + seek + ["-i", input.path, "-map", map, "-map_metadata", "-1", "-map_chapters", "-1"] + filters + ["-frames:v", "1", "-compression_level", "3", "-update", "1", output.path])
    }
    private func videoOutputArguments(output: String, sampleSeconds: Double?, bitstreamFilter: String? = nil, index: Int? = nil) -> [String] {
        var args = ["-map", index.map { "0:\($0)" } ?? "0:V:0"]
        if let seconds = sampleSeconds { args += ["-t", String(seconds)] }
        if let bitstreamFilter { args += ["-bsf:v", bitstreamFilter] }
        return args + ["-c:v", "copy", "-f", "hevc", output]
    }
    private func trackOutputArguments(_ items: [(Item, Track)], outputs: [URL]) -> [String] {
        var args: [String] = []
        for ((item, track), output) in zip(items, outputs) {
            args += ["-map", "0:\(track.index)", "-map_metadata", "-1", "-map_chapters", "-1"]
            if item.kind.supportsSample, let seconds = options.sampleSeconds { args += ["-t", String(seconds)] }
            args += item.kind == .mp3 ? ["-c:a", "libmp3lame", "-q:a", "2"] : ["-c:s", item.kind == .srt && track.codec == "mov_text" ? "srt" : "copy"]
            args.append(output.path)
        }
        return args
    }
}
