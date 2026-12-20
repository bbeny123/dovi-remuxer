import Foundation

extension HybridPlan {
    public func diskAllocations(reused: Set<WorkingFileKind> = [], cachedVideo: FileStamp? = nil, losesEL: Bool? = nil) throws -> [DiskAllocation] {
        guard resolvedOutput != .rpu else { return [] }
        let destination = try outputURL(), output = destination.deletingLastPathComponent()
        let size = DiskSpace.videoSize(base, asset: asset, sample: options.remux.sampleSeconds)
        func directory(_ kind: WorkingFileKind) throws -> URL { try options.remux.workingFiles.directory(kind, source: base, output: output, temp: options.remux.tempDirectory) }
        var files: [DiskAllocation] = []
        let videoReady = reused.contains(.hybridHEVC) || reused.contains(.muxMKV)
        let profile = asset?.tracks.first(where: { $0.kind == .video })?.dvProfile
        let stripsEL = losesEL ?? (profile == nil || profile == 7)
        if !videoReady, !reused.contains(.baseHEVC), base.pathExtension.lowercased() != "hevc" || options.remux.sampleSeconds != nil || stripsEL {
            files.append(try DiskAllocation("Base HEVC", directory: directory(.baseHEVC), bytes: size, start: 3, end: 5))
        }
        if !videoReady { files.append(try DiskAllocation("Hybrid HEVC", directory: resolvedOutput == .hevc ? output : directory(.hybridHEVC), bytes: size, start: 4, end: resolvedOutput == .hevc ? nil : 6)) }
        if resolvedOutput == .mp4, !reused.contains(.muxMKV) { files.append(try DiskAllocation("Mux MKV", directory: directory(.muxMKV), bytes: size, start: 5, end: 7)) }
        if [.mkv, .mp4].contains(resolvedOutput) {
            let muxSize = DiskSpace.muxSize([base] + tracks.filter(\.selected).map(\.source),
                                            assets: [asset, donorAsset].compactMap { $0 }, sample: options.remux.sampleSeconds)
            files.append(DiskAllocation("Final output", directory: output, bytes: muxSize, start: 6))
        } else if videoReady {
            let reusesDestination = !reused.contains(.muxMKV) && cachedVideo?.path == destination.resolvingSymlinksInPath().path
            if !reusesDestination {
                // Candidate readability is checked at Run; its size is still an estimate.
                let reusedSize = cachedVideo.map { DiskBytes(estimated: Double($0.size)) } ?? size
                files.append(DiskAllocation("Final HEVC", directory: output, bytes: reusedSize, start: 6))
            }
        }
        return files
    }
}

extension GeneratePlan {
    public func diskAllocations(reused: Set<WorkingFileKind> = [], cachedVideo: FileStamp? = nil, renderingFEL: Bool = false) throws -> [DiskAllocation] {
        guard source.pathExtension.lowercased() != "mov" else { return [] }
        let output = try outputURL().deletingLastPathComponent()
        let videoOutput = [.hevc, .mkv, .mp4].contains(resolvedOutput)
        let ready = reused.contains(.generatedRPU) || reused.contains(.finalRPU)
            || videoOutput && !reused.intersection([.muxMKV, .hybridHEVC]).isEmpty
        let renderProRes = options.newProResID != nil || options.prores == nil && !reused.contains(.prores)
        var files: [DiskAllocation] = []
        if !ready, renderProRes {
            let directory = try options.remux.workingFiles.directory(.prores, source: source, output: output, temp: options.remux.tempDirectory)
            files.append(DiskAllocation("ProRes", directory: directory, bytes: DiskSpace.proresSize(source, asset: asset, fps: options.fps, profile: options.profile ?? options.encoder.defaultProfile), start: 1))
            if options.reconstructFEL, renderingFEL || asset?.tracks.first(where: { $0.kind == .video })?.dvProfile == 7, !reused.contains(.felLayers) {
                let layers = try options.remux.workingFiles.directory(.felLayers, source: source, output: output, temp: options.remux.tempDirectory)
                files.append(DiskAllocation("BL + EL", directory: layers, bytes: DiskSpace.videoSize(source, asset: asset, sample: nil), start: 0, end: options.transferLevels || resolvedOutput == .rpu ? 2 : 5))
            }
        }
        if resolvedOutput != .rpu {
            var readyFiles = reused
            if !ready, renderProRes, renderingFEL, !options.transferLevels { readyFiles.insert(.baseHEVC) }
            files += try hybridPlan(generatedRPU: nil, fix: options.fix).diskAllocations(reused: readyFiles, cachedVideo: cachedVideo)
        }
        return files
    }
}

extension RemuxPlan {
    public func diskAllocations() throws -> [DiskAllocation] {
        let video = request.chosen.first { $0.kind == .video }!
        let source = video.source
        let asset = request.assets.first { $0.url == source }
        let output = self.output.deletingLastPathComponent(), options = request.options
        let size = if let pair = video.dualTrackDV7,
            let base = asset?.dualTrackLayerSizes[pair.base],
            let enhancement = asset?.dualTrackLayerSizes[pair.enhancement] {
            DiskBytes(estimated: base + enhancement)
        } else {
            DiskSpace.videoSize(source, asset: asset, sample: options.sampleSeconds)
        }
        var files: [DiskAllocation] = []
        if fixesRPU {
            for (kind, start, end) in [(WorkingFileKind.baseHEVC, 0, 2), (.hybridHEVC, 1, format == .mp4 ? 3 : 4)] {
                let directory = try options.workingFiles.directory(kind, source: source, output: output, temp: options.tempDirectory)
                files.append(DiskAllocation(kind.title, directory: directory, bytes: size, start: start, end: end))
            }
        } else if rebuildsMKVVideo, !joinsDV7 || (try? request.cachedWorkingFiles(includingMuxWith: nil)[.baseHEVC]) == nil {
            let directory = try options.workingFiles.directory(.baseHEVC, source: source, output: output, temp: options.tempDirectory)
            files.append(DiskAllocation(WorkingFileKind.baseHEVC.title, directory: directory, bytes: size, start: 0, end: 4))
            if joinsDV7 { files.append(DiskAllocation(localized("HEVC layers"), directory: directory, bytes: size, start: 0, end: 2)) }
        }
        if format == .mp4, fixesRPU || rawVideoForMP4 != nil {
            let directory = try options.workingFiles.directory(.muxMKV, source: source, output: output, temp: options.tempDirectory)
            files.append(DiskAllocation("Mux MKV", directory: directory, bytes: size, start: 2, end: 4))
        }
        let muxSize = DiskSpace.muxSize(request.chosen.map(\.source), assets: request.assets, sample: options.sampleSeconds)
        files.append(DiskAllocation("Final output", directory: output, bytes: muxSize, start: 3))
        return files
    }
}

extension ExportPlan {
    package static func hevcDiskAllocation(_ input: URL, directory: URL, layers: Set<HEVCLayer>,
                                          asset: MediaAsset? = nil, sample: Double? = nil) -> DiskAllocation? {
        guard !layers.isEmpty else { return nil }
        let split = layers.contains(.base) && layers.contains(.enhancement)
        let copies = Double(layers.count - (split ? 1 : 0))
        let size = DiskSpace.videoSize(input, asset: asset, sample: sample)
        return DiskAllocation(ExportKind.hevc.title, directory: directory,
                              bytes: DiskBytes(minimum: size.minimum * copies, estimated: size.estimated * copies), start: 0)
    }

    public func diskAllocations(reusing reused: Set<URL> = []) -> [DiskAllocation] {
        let pending = items.filter { !reused.contains($0.output) }
        let layers = Set(pending.compactMap(\.layer))
        var files: [DiskAllocation] = []
        if !layers.isEmpty, let pair = dualTrackDV7 {
            files += dualTrackDiskAllocations(for: layers, pair: pair)
        } else if let hevc = Self.hevcDiskAllocation(input, directory: outputDirectory, layers: layers, asset: asset, sample: options.sampleSeconds) {
            files.append(hevc)
        }
        for item in pending where item.kind == .mp3 {
            let bytes = DiskBytes(estimated: min(DiskSpace.inputSize([input]), (options.sampleSeconds ?? asset?.duration ?? 14_400) * 320_000 / 8))
            files.append(DiskAllocation(item.kind.title, directory: item.output.deletingLastPathComponent(), bytes: bytes, start: 0))
        }
        return files
    }

    private func dualTrackDiskAllocations(for pending: Set<HEVCLayer>, pair: DualTrackDV7) -> [DiskAllocation] {
        let split: Set<HEVCLayer> = [.base, .enhancement]
        let joinsFull = pending.contains(.combined)
        let checkpoints = split.map { hevcCheckpoint($0, sampleSeconds: nil) }
        let besideSource = input.resolvingSymlinksInPath().deletingLastPathComponent()
        let published: [URL: FileStamp] = if joinsFull,
            let folder = try? TemporaryStorage.operationDirectory(input, kind: "export", root: options.tempDirectory) {
            TaskWorkspace.publishedFiles(in: folder, input: input, matching: checkpoints, movedTo: besideSource)
        } else { [:] }
        let sourceSize = DiskSpace.inputSize([input])
        func estimate(_ layers: Set<HEVCLayer>) -> Double {
            let sizes = layers.compactMap { layer -> Double? in
                let path = hevcOutput(layer, sampleSeconds: nil)
                return published[path].map { Double($0.size) } ?? asset?.dualTrackLayerSizes[layer == .base ? pair.base : pair.enhancement]
            }
            let sum = sizes.reduce(0, +)
            // Some transport streams have no bitrate per layer. Use a single source-sized estimate for the group.
            return sizes.count == layers.count ? sum : max(sum, sourceSize)
        }
        let outputSize = estimate(pending.intersection(split)) + (joinsFull ? estimate(split) : 0)
        var files = [DiskAllocation(ExportKind.hevc.title, directory: outputDirectory, bytes: DiskBytes(estimated: outputSize), start: 0)]
        if joinsFull {
            let exported = Set(items.compactMap(\.layer))
            let temporary = split.subtracting(exported).filter { published[hevcOutput($0, sampleSeconds: nil)] == nil }
            if !temporary.isEmpty {
                files.append(DiskAllocation(localized("HEVC layers"), directory: options.tempDirectory,
                                            bytes: DiskBytes(estimated: estimate(temporary)), start: 0, end: 2))
            }
        }
        return files
    }
}
