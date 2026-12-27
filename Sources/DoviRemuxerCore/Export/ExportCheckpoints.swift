import Foundation

extension ExportPlan {
    private static func hevcSettings(_ layer: HEVCLayer, sampleSeconds: Double?, colorFilter: String?, dualTrack: Bool = false) -> String {
        ExportOptions.sampleScope(seconds: sampleSeconds) + "|" + layer.rawValue + (colorFilter.map { "|" + $0 } ?? "")
            + (dualTrack ? "|dual-track" : "")
    }

    func hevcCheckpoint(_ layer: HEVCLayer, sampleSeconds: Double?) -> (name: String, settings: String, output: URL) {
        let settings = Self.hevcSettings(layer, sampleSeconds: sampleSeconds, colorFilter: hevcColorFilter, dualTrack: dualTrackDV7 != nil)
        return ("Streams", settings, hevcOutput(layer, sampleSeconds: sampleSeconds))
    }

    static func publishedFullHEVC(_ layer: HEVCLayer, from input: URL, temp: URL, colorFilter: String?) -> FileStamp? {
        guard let folder = try? TemporaryStorage.operationDirectory(input, kind: "export", root: temp) else { return nil }
        let settings = hevcSettings(layer, sampleSeconds: nil, colorFilter: colorFilter)
        let besideSource = input.resolvingSymlinksInPath().deletingLastPathComponent()
        return TaskWorkspace.cachedFiles("Streams", inputs: [input], settings: settings, folder: folder, movedTo: besideSource).first
    }

    func originalRPULookup(configuration: Configuration) -> (inputs: [FileStamp], excludedExports: Set<FileStamp>) {
        guard ["mkv", "mp4", "ts", "m2ts", "hevc"].contains(input.pathExtension.lowercased()),
              items.contains(where: { [.cuts, .edl, .l5].contains($0.kind) || $0.kind == .rpu && options.sampleSeconds == nil })
        else { return ([], []) }
        // Previously exported copies must not shadow the Original they were copied from.
        let exports = RPUService.publishedRPUExports(from: input, temp: options.tempDirectory)
        let excluded = Set(exports.compactMap { $0.value ? nil : $0.key })
        let originals = RPUService.originalRPUInputs([input], outputDirectory: outputDirectory, temp: options.tempDirectory,
                                                     configuration: configuration, excluding: excluded)
        return (originals, excluded)
    }

    static func originalRPUKey(_ originals: [FileStamp]) -> String {
        originals.isEmpty ? "" : "|original-" + FileStamp.hash(originals.map(\.key).joined())
    }

    func checkpoint(for item: Item, originalRPUKey: String = "") throws -> (name: String, settings: String) {
        switch item.kind {
        case .hevc:
            let checkpoint = hevcCheckpoint(item.layer!, sampleSeconds: options.sampleSeconds)
            return (checkpoint.name, checkpoint.settings)
        case .rpu:
            let scope = options.sampleScope
            if options.sampleSeconds != nil, input.isRPU {
                return ("Streams", scope + "|fps-\(try MediaTime.fps(options.fps))")
            }
            return ("Streams", scope == "full" ? scope + originalRPUKey : scope)
        case .srt, .mp3, .topsubs:
            let scope = item.kind.supportsSample ? options.sampleScope : "full"
            return (item.track == nil ? "SUP" : "Tracks", scope)
        case .cuts:
            return (item.kind.rawValue, (input.pathExtension.lowercased() == "edl" ? options.fps : "") + originalRPUKey)
        case .edl:
            let version = ["txt", "edl"].contains(input.pathExtension.lowercased()) ? "" : "|rpu-bounds"
            return (item.kind.rawValue, options.fps + version + originalRPUKey)
        case .png:
            let layer = if dualTrackDV7 == nil { "" } else { options.toneMap == .none ? "|BL" : "|BL-2" }
            return (item.kind.rawValue, "\(item.seconds!)|\(options.toneMap.rawValue)" + layer)
        case .l5:
            return (item.kind.rawValue, originalRPUKey)
        }
    }

    func publishedOriginalRPU(for item: Item) -> FileStamp? {
        guard item.kind == .rpu, options.sampleSeconds == nil,
              FileManager.default.fileExists(atPath: item.output.path),
              let folder = try? TemporaryStorage.operationDirectory(input, kind: "rpu-full", root: options.tempDirectory) else { return nil }
        let output = item.output.resolvingSymlinksInPath().path
        let besideSource = input.resolvingSymlinksInPath().deletingLastPathComponent()
        return TaskWorkspace.cachedFiles("RPU", inputs: [input], settings: "full", folder: folder, movedTo: besideSource)
            .first { $0.path == output }
    }

    func relocatableStreams(in outputs: Set<URL>, originalRPUKey: String) -> [TaskWorkspace.ExportCheckpoint] {
        guard options.sampleSeconds == nil else { return [] }
        return items.compactMap { item in
            guard outputs.contains(item.output), item.kind == .hevc || item.kind == .rpu && originalRPUKey.isEmpty,
                  let checkpoint = try? checkpoint(for: item, originalRPUKey: originalRPUKey) else { return nil }
            return (checkpoint.name, checkpoint.settings, item.output, item.kind == .rpu)
        }
    }

    package func reusableOutputs(in existing: Set<URL>, configuration: Configuration = Configuration()) -> Set<URL> {
        guard !existing.isEmpty,
              let folder = try? TemporaryStorage.operationDirectory(input, kind: "export", root: options.tempDirectory) else { return [] }
        let rpuKey = Self.originalRPUKey(originalRPULookup(configuration: configuration).inputs)
        let checkpoints = items.compactMap { item -> (name: String, settings: String, output: URL)? in
            guard existing.contains(item.output), let checkpoint = try? checkpoint(for: item, originalRPUKey: rpuKey) else { return nil }
            return (checkpoint.name, checkpoint.settings, item.output)
        }
        var reusable = Set(TaskWorkspace.publishedFiles(in: folder, input: input, matching: checkpoints, includingPendingPublication: true).keys)
        let moved = relocatableStreams(in: existing.subtracting(reusable), originalRPUKey: rpuKey)
        reusable.formUnion(TaskWorkspace.relocatedExports(in: folder, input: input, matching: moved).keys)
        if rpuKey.isEmpty, let item = items.first(where: { $0.kind == .rpu }), existing.contains(item.output), !reusable.contains(item.output),
           publishedOriginalRPU(for: item) != nil {
            reusable.insert(item.output)
        }
        for images in items.compactMap(\.images) where existing.contains(images) {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: images.path).filter({ !$0.hasPrefix(".") }) else { continue }
            // Without a finished index, a recorded image shows that this export was interrupted.
            let expected = files.contains(TopsubsIndex.filename) ? [("Topsubs index", "", images.appendingPathComponent(TopsubsIndex.filename))]
                : files.map { ("Topsubs PNG", "", images.appendingPathComponent($0)) }
            if files.isEmpty || !TaskWorkspace.publishedFiles(in: folder, input: input, matching: expected, includingPendingPublication: true).isEmpty {
                reusable.insert(images)
            }
        }
        return reusable
    }
}
