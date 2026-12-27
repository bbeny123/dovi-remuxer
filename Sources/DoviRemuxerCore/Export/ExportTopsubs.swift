import Foundation

extension ExportJob {
    func removeEmptySUP(_ file: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: file.path), try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == 0 {
            try manager.removeItem(at: file)
        }
    }

    func topsubs(_ item: ExportPlan.Item, extracted: FileStamp?, workspace: TaskWorkspace) throws -> [URL] {
        let input = plan.input, options = plan.options
        var sup = extracted
        if item.track == nil {
            let checkpoint = try plan.checkpoint(for: item)
            let optional: Set<Int> = options.sampleSeconds == nil ? [] : [0]
            sup = try workspace.stageFiles(checkpoint.name, inputs: [input], settings: [checkpoint.settings], outputs: [item.output], optional: optional) { _, files in
                if let seconds = options.sampleSeconds {
                    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-copyts", "-i", input.path, "-map", "0:s:0", "-t", String(seconds), "-c:s", "copy", files[0].path]), job: input.lastPathComponent, stage: "SUP", source: input, log: log)
                    try removeEmptySUP(files[0])
                } else { try FileManager.default.copyItem(at: input, to: files[0]) }
            }.first
        }
        if options.sampleSeconds != nil, (sup?.size ?? 0) == 0 {
            workspace.emit("Topsubs", .warning, localized("No PGS subtitles in sample"))
            return []
        }
        guard let sup else { throw DoviRemuxerError(localized("Working file changed before reuse.")) }
        var results = item.track == nil && options.topsubsOutput != .images ? [item.output] : []
        guard let folder = item.images else { return results }
        let supFile = URL(fileURLWithPath: sup.path)
        let count = try workspace.withInputs([sup]) {
            guard try FileStamp(item.output) == sup else { throw DoviRemuxerError(localized("Working file changed before reuse.")) }
            // SUP moves between the output and the working directory, so its stamp cannot identify the images.
            let inputs = [input]
            let index = folder.appendingPathComponent(TopsubsIndex.filename)
            if try workspace.completed("Topsubs index", inputs: inputs, outputs: [index]),
               let saved = try? TopsubsIndex.read(folder) {
                let images = saved.images.map { folder.appendingPathComponent($0.file) }
                if try images.allSatisfy({ try workspace.completed("Topsubs PNG", inputs: inputs, outputs: [$0]) }) {
                    workspace.emit("Topsubs", .reused, localized("Reusing completed stage."))
                    results += images + [index]
                    return images.count
                }
            }
            var images: [TopsubsIndex.Image] = []
            let count = try PGS.images(supFile, maximumY: options.maximumY, checkCancellation: runner.checkCancellation) { image in
                let name = item.output.deletingPathExtension().lastPathComponent + "." + String(format: "%05d", image.index) + "_Y\(image.y)_" + ExportPlan.filenameTime(image.seconds) + ".png"
                let output = folder.appendingPathComponent(name)
                try workspace.stage("Topsubs PNG", inputs: inputs, outputs: [output]) { files in try image.png.write(to: files[0]) }
                results.append(output)
                // ffmpeg's ordinary container demux already rebases timestamps to playback zero.
                // A standalone SUP retains its own PTS; neither path needs an FPS conversion.
                images.append(TopsubsIndex.Image(id: image.index, file: name, milliseconds: Int64((image.seconds * 1000).rounded())))
            }
            try workspace.stage("Topsubs index", inputs: inputs, outputs: [index]) { files in
                try TopsubsIndex(source: input.lastPathComponent, images: images).data().write(to: files[0])
            }
            results.append(index)
            return count
        }
        guard try FileStamp(item.output) == sup else { throw DoviRemuxerError(localized("Working file changed before reuse.")) }
        workspace.emit("Topsubs", count == 0 ? .warning : .success, localized("Found \(count) images with Y ≤ \(options.maximumY)."))
        return results
    }
}
