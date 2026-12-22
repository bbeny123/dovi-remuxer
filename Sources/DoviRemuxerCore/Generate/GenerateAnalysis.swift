import Foundation

extension GenerateJob {
    func analyze(_ prepared: GeneratePrepared, movie: URL, rate: String, workspace: TaskWorkspace, recipe: String) throws -> FileStamp {
        guard let mastering = prepared.mastering else { throw DoviRemuxerError(localized("Mastering display metadata is incomplete. Choose an MDL preset before analysis.")) }
        let segments = try prepared.analysisL5.segments(frames: prepared.frames)
        var parts: [FileStamp] = []
        for (index, segment) in segments.enumerated() {
            try runner.checkCancellation()
            let area = segment.area, range = segment.frames
            let frames = range.lowerBound..<(range.upperBound + 1)
            // A preceding cut would duplicate the seam. The upper endpoint closes the final shot.
            let cutRange = frames.lowerBound...frames.upperBound
            let cutsText = try SceneCuts(prepared.cuts.frames.filter(cutRange.contains)).txt
            let signature = "cm-v1|\(try FileStamp(movie).key)|\(range)|\(area)|\(mastering.rawValue)|\(prepared.fps)|\(plan.options.tuning)|\(cutsText)"
            let xml = workspace.artifact("Analysis \(range.lowerBound)-\(range.upperBound)", settings: signature, extension: "xml")
            let files = try workspace.stage("cm_analyze \(range.lowerBound)–\(range.upperBound)", inputs: [movie], settings: signature, outputs: [xml]) { staging in
                let cuts = workspace.artifact("Cuts \(range.lowerBound)", settings: signature, extension: "txt")
                try cutsText.write(to: cuts, atomically: true, encoding: .utf8)
                let args = ["-s", cuts.path, "-m", String(mastering.rawValue), "-r", rate, "--source-format", "pq bt2020", "-f", "\(range.lowerBound)-\(range.upperBound)",
                            "--letterbox", String(area.left), String(area.right), String(area.top), String(area.bottom), "--analysis-tuning", String(plan.options.tuning), movie.path, staging[0].path]
                _ = try runner.run(ToolCommand(tools["cm_analyze"], args), job: plan.source.lastPathComponent, stage: segments.count == 1 ? "cm_analyze" : "cm_analyze (\(index + 1)/\(segments.count))", source: plan.source, log: log)
                try GenerateXML.validate(staging[0], frames: frames)
            }
            parts += files
        }
        let analysisKey = parts.map(\.key).joined(separator: "|")
        let analysis: FileStamp
        if parts.count == 1 {
            analysis = parts[0]
        } else {
            let partFiles = parts.map { URL(fileURLWithPath: $0.path) }
            let xml = workspace.artifact("Analysis complete", settings: analysisKey, extension: "xml")
            analysis = try workspace.withInputs(parts) {
                try workspace.stage("Merge XML", inputs: partFiles, outputs: [xml]) { staging in
                    try GenerateXML.merge(partFiles, output: staging[0], frames: prepared.frames)
                }[0]
            }
        }
        let analysisXML = URL(fileURLWithPath: analysis.path)
        let rpuKey = parts.count == 1 ? analysisKey + "|direct-xml" : analysisKey
        let xmlRPU = workspace.artifact("XML RPU", settings: rpuKey, extension: "bin")
        let generated = try workspace.withInputs([analysis]) {
            if configuration.generateXMLInOutput {
                let output = try plan.xmlOutput()
                var copied = false
                try workspace.stage("Generate XML", inputs: [plan.source], settings: recipe, outputs: [output]) {
                    try FileManager.default.copyItem(at: analysisXML, to: $0[0])
                    copied = true
                }
                if !copied, !FileManager.default.contentsEqual(atPath: analysisXML.path, andPath: output.path) {
                    throw DoviRemuxerError(localized("Output changed: \(output.path)"))
                }
            }
            return try workspace.stage("Generate RPU", inputs: [analysisXML], outputs: [xmlRPU]) { staging in
                _ = try runner.run(ToolCommand(tools["dovi_tool"], ["generate", "--xml", analysisXML.path, "-o", staging[0].path]), job: plan.source.lastPathComponent, stage: localized("Generate RPU"), source: plan.source, log: log)
                guard try service.summary(staging[0], runner: runner, log: log).frames == prepared.frames else { throw DoviRemuxerError(localized("Generated RPU does not contain the full frame count.")) }
            }
        }
        let generatedRPU = URL(fileURLWithPath: generated[0].path)
        let analysisRPU = try workspace.withInputs(generated) {
            // MDF's global aspect ratio cannot represent variable margins. Zero L5 can already be present in XML output.
            if segments.count == 1, segments[0].area == ActiveArea(),
               service.cachedSummary(generatedRPU)?.text.split(separator: "\n").contains("L5 offsets: top=0, bottom=0, left=0, right=0") == true {
                return generated[0]
            }
            let area = try JSONSerialization.jsonObject(with: prepared.analysisL5.data())
            return try service.editedFile(generatedRPU, json: JSONSerialization.data(withJSONObject: ["active_area": area]), runner: runner, log: log)
        }
        let store = try plan.workingStore()
        let output = try store.path(.generatedRPU, recipe: recipe)
        let sourceRPU = URL(fileURLWithPath: analysisRPU.path)
        let stamps = try workspace.withInputs([analysisRPU]) {
            try workspace.stage("Generated RPU", inputs: [sourceRPU], settings: recipe, outputs: [output]) { try FileManager.default.copyItem(at: sourceRPU, to: $0[0]) }
        }
        try store.remember(.generatedRPU, recipe: recipe, files: stamps, owned: true, metadata: WorkingFileMetadata(profile: 8, frames: prepared.frames, automaticShift: plan.options.donorSync == .auto ? prepared.donorShift : nil, baseProfile: prepared.summary?.profile, l5: prepared.outputL5, fps: rate))
        return stamps[0]
    }
}
