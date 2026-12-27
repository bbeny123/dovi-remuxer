import Foundation
import Synchronization
import DoviRemuxerCore

func checkHEVCExports(_ root: URL, source: URL) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner()
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
    try expect(source.pathExtension.lowercased() == "mkv" && asset.tracks.first { $0.kind == .video }?.dvProfile == 7,
               "HEVC checks need a DV7 MKV sample")
    let full = root.appendingPathComponent("reference.hevc"), referenceRPU = root.appendingPathComponent("reference.bin")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:v:0", "-t", "0.5", "-c:v", "copy", "-f", "hevc", full.path]), job: "HEVC reference", stage: "Sample")
    _ = try runner.run(ToolCommand(tools["dovi_tool"], ["extract-rpu", "-o", referenceRPU.path, full.path]), job: "HEVC reference", stage: "RPU")
    let base = root.appendingPathComponent("hevc-selections")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    try checkFFmpegRequirement(base, tools: tools)
    let bl = base.appendingPathComponent("reference.BL.hevc"), el = base.appendingPathComponent("reference.EL.hevc")
    _ = try runner.run(ToolCommand(tools["dovi_tool"], ["demux", "-b", bl.path, "-e", el.path, full.path]), job: "HEVC reference", stage: "demux")
    try checkP7LayerFreeHybrid(base, bl: bl, full: full, rpu: referenceRPU, tools: tools, runner: runner)
    try checkRawHEVCPictures(base, source: full, tools: tools, runner: runner)
    let references: [HEVCLayer: URL] = [.combined: full, .base: bl, .enhancement: el]
    let split: Set<HEVCLayer> = [.base, .enhancement], every = Set(HEVCLayer.allCases)
    for (index, layers) in [[.combined], [.base], [.enhancement], split, every].enumerated() {
        var config = Configuration(); config.tempDirectory = base.appendingPathComponent("temp-\(index)").path
        config.findRPUAtSource = false; config.findRPUInOutput = false
        let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        var options = ExportOptions(configuration: config)
        options.kinds = [.hevc]; options.layers = layers; options.sampleSeconds = 0.5
        options.outputDirectory = base.appendingPathComponent("outputs-\(index)")
        let plan = try ExportPlan(input: source, asset: asset, options: options)
        let events = Mutex<[LogEvent]>([])
        let files = try plan.task(tools: tools, service: service).run(runner) { event in events.withLock { $0.append(event) } }
        try expect(files.count == layers.count && Set(files).count == layers.count, "each selected HEVC variant has a distinct output")
        for item in plan.items {
            try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(references[item.layer!]!), "selected HEVC variant matches independent ffmpeg/dovi_tool export")
        }
        try expect(events.withLock { $0.filter { $0.level == .command && $0.stage == "Stream export" }.count } == 1 && plan.commands(tools: tools).count == 1,
                   "any combination of full HEVC/BL/EL shares one source read in execution and preview")
        let command = events.withLock { $0.first { $0.level == .command && $0.stage == "Stream export" }!.message }
        try expect(command.contains("dovi_split=mode=bl") == layers.contains(.base)
                   && command.contains("dovi_split=mode=el_rpu") == layers.contains(.enhancement)
                   && !command.contains(" demux "), "DV7 MKV splits requested layers directly in FFmpeg")
        let stamps = try files.map(FileStamp.init)
        events.withLock { $0.removeAll() }
        _ = try plan.task(tools: tools, service: service).run(runner) { event in events.withLock { $0.append(event) } }
        try expect(try files.map(FileStamp.init) == stamps && events.withLock { !$0.contains { $0.level == .command } }, "all HEVC selections resume without reading or rewriting media")
    }
    let jointChoices: [(String, Bool, HEVCLayer?, Set<HEVCLayer>)] = [
        ("joint", false, nil, every), ("cached-rpu", true, nil, every), ("completed-full", false, .combined, every),
        ("layers-rpu", false, nil, split), ("completed-el", false, .enhancement, [.enhancement]),
        ("unselected-full", false, .combined, [.enhancement]), ("unselected-el", false, .enhancement, []),
        ("sample-bl-rpu", false, nil, [.base]), ("sample-full-bl-rpu", false, nil, [.combined, .base])
    ]
    for (name, cachedRPU, completedLayer, layers) in jointChoices {
        var config = Configuration(); config.tempDirectory = base.appendingPathComponent(name + "-temp").path
        config.findRPUAtSource = false; config.findRPUInOutput = false
        let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        var options = ExportOptions(configuration: config)
        options.kinds = layers.isEmpty ? [.rpu] : [.hevc, .rpu]; options.layers = layers; options.sampleSeconds = 0.5
        options.outputDirectory = base.appendingPathComponent(name)
        if cachedRPU { _ = try service.extract(source, sampleSeconds: 0.5, runner: runner) }
        let retained: FileStamp?
        if let completedLayer {
            var single = options; single.kinds = [.hevc]; single.layers = [completedLayer]
            let layerPlan = try ExportPlan(input: source, asset: asset, options: single)
            _ = try layerPlan.task(tools: tools, service: service).run(runner, { _ in })
            retained = try FileStamp(layerPlan.items[0].output)
        } else { retained = nil }
        let plan = try ExportPlan(input: source, asset: asset, options: options)
        let events = Mutex<[LogEvent]>([])
        let files = try plan.task(tools: tools, service: service).run(runner) { event in events.withLock { $0.append(event) } }
        try expect(files.count == layers.count + 1, "HEVC variants can be exported together with RPU: \(name)")
        for item in plan.items {
            let reference = item.kind == .rpu ? referenceRPU : references[item.layer!]!
            try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(reference), "joint variant/RPU export preserves independent bytes: \(name)")
        }
        if let retained {
            try expect(try FileStamp(URL(fileURLWithPath: retained.path)) == retained && events.withLock { !$0.contains { $0.level == .command && $0.message.contains(source.path) } },
                       "adding layers/RPU reuses the completed HEVC without rereading the original container")
        }
        if cachedRPU {
            try expect(events.withLock { $0.filter { $0.level == .command && $0.stage == "Stream export" }.count } == 1 && !events.withLock { $0.contains { $0.level == .command && $0.stage == "HEVC layers" } },
                       "cached RPU avoids a second pass for HEVC layer demux")
        }
        if layers.contains(.base), !layers.contains(.enhancement) {
            let commands = events.withLock { $0.filter { $0.level == .command }.map(\.message) }
            let preview = plan.commands(tools: tools)
            try expect(commands.filter { $0.contains(source.path) }.count == 1 && !commands.contains { $0.contains(" demux ") }
                       && preview.count == 1 && preview[0].contains("dovi_split=mode=bl") && preview[0].contains("extract-rpu"),
                       "DV7 MKV samples write BL and extract RPU in one media read: \(name)")
        } else if name == "joint" || completedLayer == .combined || !layers.contains(.combined) {
            let el = layers.isEmpty ? retained!.path : plan.items.first { $0.layer == .enhancement }!.output.path
            let commands = events.withLock { $0.filter { $0.level == .command }.map(\.message) }
            try expect(commands.filter { $0.contains(tools["ffmpeg"].path) && $0.contains(source.path) }.count == (retained == nil ? 1 : 0)
                       && commands.contains { $0.contains("extract-rpu") && $0.contains(el) },
                       "P7 extracts the exact RPU from its EL without rereading the source")
            if completedLayer == .combined, let retained {
                try expect(commands.filter { $0.contains(retained.path) }.count == 1,
                           "A completed Full HEVC is read once when adding EL and RPU")
            } else if layers.contains(.enhancement) {
                let full = plan.items.first { $0.layer == .combined }?.output.path
                try expect(!commands.contains { command in
                    command.contains("demux") && full.map { command.contains($0) } == true
                }, "Fresh P7 demux consumes the original stream without reopening the published Full HEVC")
                try expect(plan.commands(tools: tools).last?.contains(el) == true,
                           "The command preview extracts RPU from EL")
            }
        }
    }
    try checkFullP7LayersAndRPU(base, full: full, bl: bl, el: el, referenceRPU: referenceRPU, tools: tools, runner: runner)
    try checkDualTrackSamples(base, bl: bl, el: el, referenceRPU: referenceRPU, tools: tools, runner: runner)
    try checkFullRawHEVCExports(base, input: full, references: references, referenceRPU: referenceRPU, tools: tools, runner: runner)
    try checkKnownP7LayeredSamples(base, full: full, tools: tools, runner: runner)
    try checkUnsignalledHEVCExports(base, full: full, references: references, referenceRPU: referenceRPU, tools: tools, runner: runner)
    try checkExportWithoutRPU(base, source: source, tools: tools, runner: runner)
    try checkExportContainerColors(base, tools: tools, runner: runner)
    var config = Configuration(); config.tempDirectory = base.appendingPathComponent("plain-temp").path
    let plain = base.appendingPathComponent("plain.hevc")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=24", "-frames:v", "24", "-c:v", "libx265", "-x265-params", "log-level=error", plain.path]), job: "HEVC fixture", stage: "encode")
    let plainAsset = try Inspector(tools: tools, temp: config.tempURL).inspect(plain, runner: runner)
    var options = ExportOptions(configuration: config)
    options.kinds = [.hevc]; options.layers = Set(HEVCLayer.allCases); options.outputDirectory = base.appendingPathComponent("plain-output")
    let plan = try ExportPlan(input: plain, asset: plainAsset, options: options)
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    var elOnly = options; elOnly.layers = [.enhancement]; elOnly.outputDirectory = base.appendingPathComponent("plain-el-only")
    let elFiles = try ExportPlan(input: plain, asset: plainAsset, options: elOnly).task(tools: tools, service: service).run(runner, { _ in })
    try expect(elFiles.isEmpty, "An unresolved EL-only export completes without a file when the full source has no EL")
    let files = try plan.task(tools: tools, service: service).run(runner, { _ in })
    try expect(files == [plan.items.first { $0.layer == .combined }!.output] && plan.outputs.filter { $0 != files[0] }.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
               "ordinary HEVC skips both the duplicate BL and unavailable EL at Run")
    try expect(try FileChecksum.sha256(files[0]) == FileChecksum.sha256(plain), "Full preserves the single-layer stream")
    options.kinds.insert(.rpu); options.outputDirectory = base.appendingPathComponent("plain-joint")
    let plainJoint = try ExportPlan(input: plain, asset: plainAsset, options: options)
    let plainEvents = Mutex<[LogEvent]>([])
    let plainFiles = try plainJoint.task(tools: tools, service: service).run(runner) { event in plainEvents.withLock { $0.append(event) } }
    try expect(try plainFiles == [plainJoint.items.first { $0.layer == .combined }!.output] && FileChecksum.sha256(plainFiles[0]) == FileChecksum.sha256(plain)
               && plainEvents.withLock { $0.filter { $0.level == .command && $0.message.contains(tools["ffmpeg"].path) && $0.message.contains(plain.path) }.count } == 1,
               "Ordinary Full HEVC skips the duplicate BL when RPU is also requested")
    try expect(plainJoint.commands(tools: tools).filter { $0.contains(tools["ffmpeg"].path) }.count == 1,
               "Command preview shows the joint Full HEVC and RPU pass")
    let plainRaw = base.appendingPathComponent("plain-count.hevc")
    try FileManager.default.copyItem(at: plain, to: plainRaw)
    let plainRawAsset = try Inspector(tools: tools, temp: config.tempURL).inspect(plainRaw, runner: runner)
    var standalone = options; standalone.kinds = [.rpu]
    let plainRPU = try ExportPlan(input: plainRaw, asset: plainRawAsset, options: standalone)
    let plainRPUOutputs = try plainRPU.task(tools: tools, service: service).run(runner, { _ in })
    try expect(try plainRPUOutputs.isEmpty && service.videoFrameCount(plainRaw, runner: runner) == 24,
               "Raw HEVC without DV keeps the independent video frame count when RPU export finds none")
    let dv8 = base.appendingPathComponent("single-layer-dv8.hevc"), dv8RPU = base.appendingPathComponent("reference-dv8.bin")
    _ = try runner.run(ToolCommand(tools["dovi_tool"], ["-m", "2", "convert", "--discard", "-o", dv8.path, full.path]), job: "HEVC fixture", stage: "DV8")
    _ = try runner.run(ToolCommand(tools["dovi_tool"], ["extract-rpu", "-o", dv8RPU.path, dv8.path]), job: "HEVC reference", stage: "RPU")
    try checkOriginalRPUSidecarProfile(base, video: full, original: referenceRPU, dv8RPU: dv8RPU, tools: tools, runner: runner)
    let dv8Asset = try Inspector(tools: tools, temp: config.tempURL).inspect(dv8, sampleDV: true, runner: runner)
    try expect(dv8Asset.tracks.first { $0.kind == .video }?.dvProfile == 8, "single-layer Dolby Vision fixture is P8")
    for layers: Set<HEVCLayer> in [[.combined, .base], [.base], []] {
        options.kinds = layers.isEmpty ? [.rpu] : [.hevc, .rpu]; options.layers = layers
        options.outputDirectory = base.appendingPathComponent("dv8-output-\(layers.count)")
        options.tempDirectory = base.appendingPathComponent("dv8-work-\(layers.count)")
        let dv8Plan = try ExportPlan(input: dv8, asset: dv8Asset, options: options)
        let caseService = RPUService(tools: tools, temp: options.tempDirectory, configuration: config)
        let events = Mutex<[LogEvent]>([])
        let files = try dv8Plan.task(tools: tools, service: caseService).run(runner) { event in events.withLock { $0.append(event) } }
        for item in dv8Plan.items {
            try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(item.kind == .rpu ? dv8RPU : dv8), "single-layer DV export preserves video and RPU bytes")
        }
        let commands = events.withLock { $0.filter { $0.level == .command && $0.message.contains(dv8.path) }.map(\.message) }
        let expectedLayers = layers.contains(.combined) ? Set([HEVCLayer.combined]) : layers
        try expect(files.count == expectedLayers.count + 1 && Set(dv8Plan.items.compactMap(\.layer)) == expectedLayers
                   && commands.count == 1 && dv8Plan.commands(tools: tools).count == 1,
                   "single-layer DV shares an input read for any selected HEVC output and RPU")
        try expect(commands[0].contains(tools["ffmpeg"].path) == !layers.isEmpty && commands[0].contains("extract-rpu")
                   && dv8Plan.commands(tools: tools)[0].contains(tools["ffmpeg"].path) == !layers.isEmpty,
                   "standalone full RPU reads raw HEVC directly and joint export retains the ffmpeg pipe")
    }
    try checkDV8MatroskaRPU(base, video: dv8, reference: dv8RPU, tools: tools, runner: runner)
    options.kinds = [.hevc, .rpu]; options.layers = []
    let noHEVC = try ExportPlan(input: plain, asset: plainAsset, options: options)
    try expect(noHEVC.items.allSatisfy { $0.kind != .hevc } && noHEVC.skipped.contains { $0.contains("no output variants") }, "An empty HEVC selection skips only HEVC without rejecting other exports")
    print("✓ All HEVC/BL/EL combinations, joint RPU, checkpoint reuse and ordinary HEVC passed.")
}

private func checkDV8MatroskaRPU(_ root: URL, video: URL, reference: URL, tools: Tools, runner: ToolRunner) throws {
    let mkv = root.appendingPathComponent("DV8 native.mkv"), uppercase = root.appendingPathComponent("DV8 uppercase.MKV")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", mkv.path, "--default-duration", "0:24000/1001fps", "=" + video.path]),
                       job: "DV8 RPU", stage: "Fixture")
    try FileManager.default.copyItem(at: mkv, to: uppercase)
    let help = try runner.run(ToolCommand(tools["dovi_tool"], ["extract-rpu", "--help"]), job: "DV8 RPU", stage: "Fixture", capture: true)
    let nativeSupported = String(decoding: help, as: UTF8.self).contains("--track-number")
    var generateConfig = Configuration()
    generateConfig.tempDirectory = root.appendingPathComponent("dv8-generate-temp").path
    let generateService = RPUService(tools: tools, temp: generateConfig.tempURL, configuration: generateConfig)
    for (input, usesFFmpeg) in [(mkv, !nativeSupported), (uppercase, true)] {
        var options = GenerateOptions(input: input, configuration: generateConfig)
        options.output = .rpu
        let plan = try GeneratePlan(source: input, options: options)
        let events = Mutex<[String]>([])
        let rpu = try plan.extractRPU(service: generateService, runner: runner) { event in
            if event.level == .command, event.stage == LogStage.rpuExtraction { events.withLock { $0.append(event.message) } }
        }
        let commands = events.withLock { $0 }
        try expect(try Data(contentsOf: rpu) == Data(contentsOf: reference), "Generate preserves the full DV8 Matroska RPU bytes")
        try expect(commands.count == 1 && commands[0].contains(input.path)
                   && commands[0].contains(tools["ffmpeg"].path) == usesFFmpeg,
                   "Generate uses direct extraction for supported DV8 Matroska and the pipe for uppercase extensions")
    }

    var config = Configuration()
    config.tempDirectory = root.appendingPathComponent("dv8-matroska-temp").path
    let inspector = Inspector(tools: tools, temp: config.tempURL)
    let cases: [(name: String, input: URL, hevc: Bool, sample: Double?, usesFFmpeg: Bool)] = [
        ("standalone", mkv, false, nil, !nativeSupported),
        ("joint", mkv, true, nil, true),
        ("sample", mkv, false, 0.2, true),
        ("uppercase", uppercase, false, nil, true)
    ]
    for (name, input, hevc, sample, usesFFmpeg) in cases {
        let asset = try inspector.inspect(input, runner: runner)
        try expect(asset.tracks.first { $0.kind == .video }?.dvProfile == 8, "The Matroska fixture advertises DV8")
        var options = ExportOptions(configuration: config)
        options.kinds = hevc ? [.hevc, .rpu] : [.rpu]
        options.layers = [.combined]; options.sampleSeconds = sample
        options.tempDirectory = config.tempURL.appendingPathComponent(name)
        options.outputDirectory = root.appendingPathComponent("dv8-matroska-" + name)
        let plan = try ExportPlan(input: input, asset: asset, options: options)
        let service = RPUService(tools: tools, temp: options.tempDirectory, configuration: config)
        let events = Mutex<[String]>([])
        let files = try plan.task(tools: tools, service: service).run(runner) { event in
            if event.level == .command, event.source == input, event.message.contains("extract-rpu") {
                events.withLock { $0.append(event.message) }
            }
        }
        let commands = events.withLock { $0 }, preview = plan.commands(tools: tools)
        try expect(commands.count == 1 && preview.count == 1 && commands[0].contains(tools["ffmpeg"].path) == usesFFmpeg
                   && preview[0].contains(tools["ffmpeg"].path) == usesFFmpeg,
                   "DV8 Matroska \(name) uses the intended command in Export and its preview")
        guard files.count == (hevc ? 2 : 1), let rpu = files.first(where: { $0.pathExtension == "bin" }) else {
            throw DoviRemuxerError("DV8 Matroska \(name) did not write the selected files.")
        }
        if sample != nil {
            try expect(try service.summary(rpu, runner: runner).frames < service.summary(reference, runner: runner).frames,
                       "DV8 Matroska RPU samples retain their duration limit")
        } else {
            try expect(try Data(contentsOf: rpu) == Data(contentsOf: reference), "DV8 Matroska \(name) preserves the full RPU bytes")
        }
    }

    var options = ExportOptions(configuration: config)
    options.createSubfolder = false
    options.tempDirectory = config.tempURL.appendingPathComponent("moved")
    options.outputDirectory = root.appendingPathComponent("dv8-relocated-export")
    options.kinds = [.hevc]; options.layers = [.combined]
    let asset = try inspector.inspect(mkv, runner: runner)
    let service = RPUService(tools: tools, temp: options.tempDirectory, configuration: config)
    let full = try ExportPlan(input: mkv, asset: asset, options: options).task(tools: tools, service: service).run(runner) { _ in }[0]
    let besideSource = mkv.deletingLastPathComponent()
    let movedFull = besideSource.appendingPathComponent(full.lastPathComponent)
    try FileManager.default.moveItem(at: full, to: movedFull)

    options.kinds = [.rpu]
    let reads = Mutex<[String]>([])
    let original = try ExportPlan(input: mkv, asset: asset, options: options).task(tools: tools, service: service).run(runner) { event in
        if event.level == .command, event.message.contains("extract-rpu") { reads.withLock { $0.append(event.message) } }
    }[0]
    try expect(try Data(contentsOf: original) == Data(contentsOf: reference)
               && reads.withLock { $0.count == 1 && $0[0].contains(movedFull.path) },
               "Export reads the Original RPU from the verified Full HEVC beside the source")
    let movedRPU = besideSource.appendingPathComponent(original.lastPathComponent)
    try FileManager.default.moveItem(at: original, to: movedRPU)
    let stamps = try [movedFull, movedRPU].map(FileStamp.init)

    let originalDirectory = options.outputDirectory
    options.outputDirectory = root.appendingPathComponent("dv8-relocated-bl")
    options.kinds = [.hevc]; options.layers = [.base]
    let layerCommands = Mutex<[LogEvent]>([])
    let bl = try ExportPlan(input: mkv, asset: asset, options: options).task(tools: tools, service: service).run(runner) { event in
        if event.level == .command { layerCommands.withLock { $0.append(event) } }
    }[0]
    try expect(try FileChecksum.sha256(bl) == FileChecksum.sha256(movedFull)
               && layerCommands.withLock { $0.isEmpty }, "BL in a different folder comes from the moved single-layer Full")

    options.kinds = [.hevc, .rpu]
    options.layers = [.combined]
    options.outputDirectory = originalDirectory
    let reexport = try ExportPlan(input: mkv, asset: asset, options: options).task(tools: tools, service: service).run(runner) { _ in }
    try expect(Set(reexport) == Set([full, original]), "Both outputs can be re-exported to their original directory")

    options.outputDirectory = besideSource
    let beside = try ExportPlan(input: mkv, asset: asset, options: options)
    try expect(beside.reusableOutputs(in: Set(beside.outputs), configuration: config) == Set(beside.outputs),
               "Export preflight still accepts both verified moved outputs after re-exporting to the original directory")
    let coldTools = try Tools(configuration: config)
    let coldService = RPUService(tools: coldTools, temp: options.tempDirectory, configuration: config)
    let commands = Mutex(0)
    let outputs = try beside.task(tools: coldTools, service: coldService).run(runner) { event in
        if event.level == .command { commands.withLock { $0 += 1 } }
    }
    try expect(try Set(outputs) == Set(beside.outputs) && [movedFull, movedRPU].map(FileStamp.init) == stamps && commands.withLock { $0 == 0 },
               "Export reuses both moved outputs at their new location without opening the video")
    try checkMovedExtraction(uppercase, in: root, tools: tools, runner: runner)
}

private func checkMovedExtraction(_ source: URL, in root: URL, tools: Tools, runner: ToolRunner) throws {
    var config = Configuration()
    config.createSubfolder = false
    config.rpuLocation = .output
    config.tempDirectory = root.appendingPathComponent("dv8-moved-extraction-temp").path
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner)
    var options = ExportOptions(configuration: config)
    let originalDirectory = root.appendingPathComponent("dv8-moved-extraction-output")
    try FileManager.default.createDirectory(at: originalDirectory, withIntermediateDirectories: true)
    let original = try service.extract(source, outputDirectory: originalDirectory, runner: runner)
    let besideSource = source.deletingLastPathComponent()
    let moved = besideSource.appendingPathComponent(original.lastPathComponent)
    try FileManager.default.moveItem(at: original, to: moved)
    let movedStamp = try FileStamp(moved)

    options.kinds = [.rpu]; options.outputDirectory = originalDirectory
    let republished = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner) { _ in }
    try expect(try republished.map { try FileStamp($0).path } == [original.resolvingSymlinksInPath().path]
               && FileStamp(original).identity != movedStamp.identity,
               "Export creates a separate RPU under the path originally used by extraction")

    options.outputDirectory = besideSource
    let beside = try ExportPlan(input: source, asset: asset, options: options)
    try expect(beside.reusableOutputs(in: [moved], configuration: config) == [moved],
               "A new file at the previous path does not hide a verified moved extraction")
    let reused = try beside.task(tools: tools, service: service).run(runner) { _ in }
    try expect(try reused.map(FileStamp.init) == [movedStamp], "Export beside source preserves the moved extraction")
}

private func checkFFmpegRequirement(_ root: URL, tools: Tools) throws {
    try tools.validateFFmpegTools()
    for (name, displayName) in [("ffmpeg", "FFmpeg"), ("ffprobe", "ffprobe")] {
        let older = root.appendingPathComponent("older-\(name)")
        try "#!/bin/sh\nprintf '\(name) version 9.0.2\\nlibavformat 63. 0.100 / 63. 0.100\\n'\n"
            .write(to: older, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: older.path)
        var config = Configuration(); config.tools[name] = older.path
        do {
            try Tools(configuration: config).validateFFmpegTools()
            throw DoviRemuxerError("An older \(name) was accepted")
        } catch let error as DoviRemuxerError {
            try expect(error.message.contains("\(displayName) 9.1 or later") && error.message.contains("9.0.2"),
                       "Validation identifies the outdated tool and its installed version")
        }
    }
    var config = Configuration(); config.tools["ffprobe"] = tools["ffmpeg"].path
    do {
        try Tools(configuration: config).validateFFmpegTools()
        throw DoviRemuxerError("FFmpeg was accepted as ffprobe")
    } catch let error as DoviRemuxerError {
        try expect(error.message.contains("release build of ffprobe"), "A recent ffmpeg cannot be used as ffprobe")
    }
}

private func checkOriginalRPUSidecarProfile(_ root: URL, video: URL, original: URL, dv8RPU: URL, tools: Tools, runner: ToolRunner) throws {
    let source = root.appendingPathComponent("sidecar-profile.mkv")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", source.path, "--default-duration", "0:24000/1001fps", video.path]),
                       job: "HEVC fixture", stage: "DV7 container")
    let sidecar = root.appendingPathComponent(try TemporaryStorage.originalName(source))
    let editor = root.appendingPathComponent("sidecar-editor.json")
    try Data(#"{"active_area":{"presets":[{"id":0,"top":123,"bottom":456,"left":7,"right":8}],"edits":{"all":0}}}"#.utf8).write(to: editor)
    _ = try runner.run(ToolCommand(tools["dovi_tool"], ["editor", "-i", dv8RPU.path, "-j", editor.path, "-o", sidecar.path]),
                       job: "HEVC fixture", stage: "DV8 sidecar")
    let stale = try FileStamp(sidecar)
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("sidecar-profile-temp").path
    config.rpuLocation = .source; config.findRPUAtSource = true; config.findRPUInOutput = false
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, sampleDV: true, runner: runner)
    try expect(asset.tracks.first { $0.kind == .video }?.dvProfile == 7, "The sidecar fixture has a known DV7 source profile")
    var options = ExportOptions(configuration: config)
    options.kinds = [.rpu]; options.outputDirectory = root.appendingPathComponent("sidecar-profile-rpu")
    let rpu = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner, { _ in })[0]
    try expect(try FileChecksum.sha256(rpu) == FileChecksum.sha256(original), "Export extracts DV7 RPU from the movie when the matching sidecar is DV8")

    options.kinds = [.l5, .cuts]; options.outputDirectory = root.appendingPathComponent("sidecar-profile-metadata")
    let metadata = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner, { _ in })
    let l5 = metadata.first { $0.pathExtension == "json" }!, cuts = metadata.first { $0.pathExtension == "txt" }!
    try expect(try Data(contentsOf: l5) == service.activeArea(original, runner: runner).data()
               && SceneCuts.read(cuts) == service.cuts(original, runner: runner)
               && FileStamp(sidecar) == stale, "Metadata comes from the source RPU and preserves the mismatched file beside it")

    try Data(contentsOf: original).write(to: sidecar, options: .atomic)
    options.outputDirectory = root.appendingPathComponent("sidecar-metadata-refresh")
    let cutsPlan = try ExportPlan(input: source, asset: asset, options: options)
    let originalOutputs = try cutsPlan.task(tools: tools, service: service).run(runner, { _ in })
    let originalCutFile = originalOutputs.first { $0.pathExtension == "txt" }!
    let originalCutData = try Data(contentsOf: originalCutFile)
    let addCut = try !service.cuts(original, runner: runner).frames.contains(1)
    let revised = try service.edit(original, json: Data(#"{"scene_cuts":{"1-1":\#(addCut)}}"#.utf8), runner: runner)
    try Data(contentsOf: revised).write(to: sidecar, options: .atomic)
    try expect(cutsPlan.reusableOutputs(in: Set(originalOutputs), configuration: config).isEmpty,
               "Export preflight detects that the RPU-derived outputs belong to the previous Original")
    do {
        _ = try cutsPlan.task(tools: tools, service: service).run(runner, { _ in })
        throw DoviRemuxerError("Export accepted stale metadata after an Original RPU change")
    } catch let error as DoviRemuxerError {
        try expect(error.message.contains("would overwrite"), "Export preserves the old metadata at an occupied destination")
    }
    options.outputDirectory = root.appendingPathComponent("sidecar-metadata-updated")
    let updated = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner, { _ in })
    try expect(try Data(contentsOf: originalCutFile) == originalCutData
               && SceneCuts.read(updated.first { $0.pathExtension == "txt" }!) == service.cuts(revised, runner: runner)
               && SceneCuts.read(originalCutFile) != service.cuts(revised, runner: runner),
               "Export uses the changed Original cuts for a new destination and preserves existing exports")
    try Data(contentsOf: original).write(to: sidecar, options: .atomic)
    options.kinds = [.rpu]; options.outputDirectory = root.appendingPathComponent("sidecar-profile-reuse")
    let commands = Mutex<[String]>([])
    let reused = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner) { event in
        if event.level == .command { commands.withLock { $0.append(event.message) } }
    }[0]
    try expect(try FileChecksum.sha256(reused) == FileChecksum.sha256(original)
               && commands.withLock { $0.count == 1 && $0[0].contains("info -s") },
               "A matching sidecar is reused after its normal summary read without extracting RPU again")
    let published = try FileStamp(reused)
    config.findRPUInOutput = true
    let reloaded = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    options.kinds.insert(.cuts)
    let joint = try ExportPlan(input: source, asset: asset, options: options)
    try expect(joint.reusableOutputs(in: [reused], configuration: config) == [reused],
               "The full RPU copy can resume with its unchanged external Original")
    try Data(contentsOf: revised).write(to: sidecar, options: .atomic)
    try expect(joint.reusableOutputs(in: [reused], configuration: config).isEmpty,
               "Changing the Original invalidates an existing full RPU copy during preflight")
    do {
        _ = try joint.task(tools: tools, service: reloaded).run(runner, { _ in })
        throw DoviRemuxerError("Export accepted the previous RPU after an Original RPU change")
    } catch let error as DoviRemuxerError {
        try expect(error.message.contains("would overwrite"), "The previous RPU copy is protected from overwrite")
    }
    let cutsOutput = joint.items.first { $0.kind == .cuts }!.output
    try expect(!FileManager.default.fileExists(atPath: cutsOutput.path), "The failed joint export does not publish Cuts")
    options.kinds = [.cuts]
    let cutsOnly = try ExportPlan(input: source, asset: asset, options: options)
    _ = try cutsOnly.task(tools: tools, service: reloaded).run(runner, { _ in })
    try expect(try FileStamp(reused) == published && SceneCuts.read(cutsOutput) == reloaded.cuts(revised, runner: runner),
               "A past RPU copy in the output directory does not shadow updated source metadata")
}

private func checkExportWithoutRPU(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    let combined = root.appendingPathComponent("export-no-dv-dual.hevc"), bl = root.appendingPathComponent("export-no-dv-bl.hevc")
    let audio = root.appendingPathComponent("export-no-dv-audio.m4a"), input = root.appendingPathComponent("export-no-dv.mkv")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:V:0", "-t", "4",
        "-c:v", "copy", "-f", "hevc", combined.path]), job: "HEVC fixture", stage: "Sample")
    _ = try runner.run(ToolCommand(tools["dovi_tool"], ["demux", "-b", bl.path, "-e", "/dev/null", combined.path]), job: "HEVC fixture", stage: "BL")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "sine=duration=4",
        "-c:a", "aac", audio.path]), job: "HEVC fixture", stage: "Audio")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", input.path, "--default-duration", "0:24000/1001fps", bl.path, audio.path],
        allowedExitCodes: [0, 1]), job: "HEVC fixture", stage: "HDR10 without RPU")
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("export-no-dv-temp").path
    config.findRPUAtSource = false; config.findRPUInOutput = false
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(input, runner: runner)
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    var options = ExportOptions(configuration: config)
    options.kinds = [.hevc, .rpu, .mp3, .cuts]; options.layers = [.combined]; options.audioLanguages.all = true
    options.outputDirectory = root.appendingPathComponent("export-no-dv-outputs")
    let plan = try ExportPlan(input: input, asset: asset, options: options)
    let exportCommands = Mutex<[String]>([])
    let task = try plan.task(tools: tools, service: service)
    let results = try task.run(runner) { event in
        if event.level == .command { exportCommands.withLock { $0.append(event.message) } }
    }
    try expect(Set(results) == Set(plan.items.filter { $0.kind == .hevc || $0.kind == .mp3 }.map(\.output)) && service.hasNoRPU(input),
               "An HDR10 source without RPU still publishes HEVC and audio, skipping RPU and cuts")
    try expect(exportCommands.withLock { $0.count == 2 && $0[0].contains("-t 2.0") && $0[0].contains("filter_units=pass_types=62")
        && !$0.contains { $0.contains("extract-rpu") } },
               "Only a bounded RPU probe reads HDR10 in addition to the requested media export")
    let stamps = try results.map(FileStamp.init)
    exportCommands.withLock { $0.removeAll() }
    let resumed = try task.run(runner) { event in
        if event.level == .command { exportCommands.withLock { $0.append(event.message) } }
    }
    try expect(try Set(resumed.map(FileStamp.init)) == Set(stamps) && exportCommands.withLock { $0.isEmpty },
               "Resuming HDR10 reuses the bounded absence result as well as completed outputs")
    for item in plan.items where results.contains(item.output) {
        let reference = root.appendingPathComponent("reference-no-dv-" + item.output.lastPathComponent)
        let stream = item.kind == .hevc ? ["-map", "0:V:0", "-c:v", "copy"]
            : ["-map", "0:a:0", "-map_metadata", "-1", "-map_chapters", "-1", "-c:a", "libmp3lame", "-q:a", "2"]
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", input.path] + stream + [reference.path]), job: "Export reference", stage: "HDR10 without RPU")
        try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(reference), "Absence of RPU never publishes a partial HEVC or MP3")
    }

    options.kinds = [.hevc]; options.layers = [.enhancement]
    options.outputDirectory = root.appendingPathComponent("export-no-dv-layers")
    let events = Mutex<[LogEvent]>([])
    let log: LogSink = { event in events.withLock { $0.append(event) } }
    let elOnly = try ExportPlan(input: input, asset: asset, options: options)
    let layers = try elOnly.task(tools: tools, service: service).run(runner, log)
    let commands = events.withLock { $0.filter { $0.level == .command } }
    try expect(layers.isEmpty && commands.count == 1 && commands[0].message.contains("-t 2")
               && events.withLock { $0.contains { $0.level == .warning && $0.message.contains("no enhancement layer") } },
               "EL-only on HDR10 completes with a warning and a bounded read")

    options.layers.insert(.base)
    events.withLock { $0.removeAll() }
    let blPlan = try ExportPlan(input: input, asset: asset, options: options)
    let baseLayers = try blPlan.task(tools: tools, service: service).run(runner, log)
    let full = plan.items.first { $0.kind == .hevc }!.output
    let blCommands = events.withLock { $0.filter { $0.level == .command } }
    try expect(try baseLayers.count == 1 && FileChecksum.sha256(baseLayers[0]) == FileChecksum.sha256(full)
               && blCommands.isEmpty,
               "An EL-free HDR10 source exports identical BL bytes from the published Full without reopening the container")
}

private func checkDualTrackSamples(_ root: URL, bl: URL, el: URL, referenceRPU: URL, tools: Tools, runner: ToolRunner) throws {
    let input = root.appendingPathComponent("Blu-ray dual-track.m2ts")
    let tracks = root.appendingPathComponent("Blu-ray tracks.mkv")
    let subtitles = root.appendingPathComponent("Blu-ray subtitles.sup")
    try pgsFixture().write(to: subtitles)
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["--quiet", "-o", tracks.path,
        "--default-duration", "0:24000/1001fps", "=" + bl.path, "--default-duration", "0:24000/1001fps", "=" + el.path]),
        job: "HEVC fixture", stage: "Blu-ray track timestamps")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", tracks.path,
        "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=2", "-i", subtitles.path,
        "-map", "0:v:0", "-map", "0:v:1", "-map", "1:a", "-map", "2:s",
        "-c", "copy", "-c:a", "ac3", "-streamid", "0:4113", "-streamid", "1:4117",
        "-mpegts_m2ts_mode", "1", input.path]), job: "HEVC fixture", stage: "Blu-ray transport")
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("dual-track-sample-temp").path
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(input, runner: runner)
    try expect(asset.tracks.filter { $0.kind == .video }.map(\.dvProfile) == [7], "HDMV groups BL and EL without an explicit Dolby descriptor")
    try checkDualTrackCopiedCommands(root, asset: asset, tracks: tracks, tools: tools, runner: runner)
    try checkDualTrackRemuxDiskSpace(root, asset: asset, tools: tools, runner: runner)
    try checkDualTrackReusedLayers(root, asset: asset, referenceRPU: referenceRPU, tools: tools, runner: runner)
    try checkInterruptedDualTrackExport(root.appendingPathComponent("interrupted-dual-track"), asset: asset, bl: bl, referenceRPU: referenceRPU, tools: tools, runner: runner)
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let extracted = try service.extract(input, runner: runner)
    try expect(try FileChecksum.sha256(extracted) == FileChecksum.sha256(referenceRPU), "RPU extraction uses the separate EL in an HDMV source")
    var options = ExportOptions(configuration: config)
    options.outputDirectory = root.appendingPathComponent("dual-track-sample-output")
    options.kinds = [.hevc, .rpu, .topsubs, .mp3]; options.layers = [.combined]; options.sampleSeconds = 1.5
    options.audioLanguages.all = true; options.topsubsLanguages.all = true; options.maximumY = 600; options.topsubsOutput = .imagesAndSUP
    do {
        _ = try ExportPlan(input: input, asset: asset, options: options)
        throw DoviRemuxerError("Dual-track HEVC sample should be blocked")
    } catch let error as DoviRemuxerError {
        try expect(error.message == "HEVC samples are unavailable for dual-track Dolby Vision", "The Sample error identifies HEVC")
    }
    options.layers = []
    let plan = try ExportPlan(input: input, asset: asset, options: options)
    let files = try plan.task(tools: tools, service: service).run(runner, { _ in })
    try expect(Set(plan.items.map(\.kind)) == [.rpu, .topsubs, .mp3] && plan.items.allSatisfy { files.contains($0.output) },
               "Dual-track Sample exports RPU, Topsubs and MP3 when no HEVC variant is selected")
    let rpu = plan.items.first { $0.kind == .rpu }!.output
    try expect(try FileChecksum.sha256(rpu) == FileChecksum.sha256(referenceRPU), "Sample Export retains the original EL RPU")
}

private func checkDualTrackCopiedCommands(_ root: URL, asset: MediaAsset, tracks: URL, tools: Tools, runner: ToolRunner) throws {
    let otherFolder = root.appendingPathComponent("Second source's files")
    try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
    let other = otherFolder.appendingPathComponent(asset.url.lastPathComponent)
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", tracks.path, "-map", "0:v", "-t", "0.25", "-c:v", "copy",
        "-mpegts_m2ts_mode", "1", "-streamid", "0:4113", "-streamid", "1:4117", other.path]), job: "Copied commands", stage: "Shorter source")
    var config = Configuration()
    config.tempDirectory = root.appendingPathComponent("Copied commands' working files").path
    config.findRPUAtSource = false; config.findRPUInOutput = false
    var options = ExportOptions(configuration: config)
    options.kinds = [.hevc, .rpu]; options.layers = [.combined, .base]; options.outputDirectory = nil; options.createSubfolder = false
    let secondAsset = try Inspector(tools: tools, temp: config.tempURL).inspect(other, runner: runner)
    var plans: [ExportPlan] = [], expected: [[String]] = []
    for (index, source) in [asset, secondAsset].enumerated() {
        let plan = try ExportPlan(input: source.url, asset: source, options: options)
        plans.append(plan)
        var referenceOptions = options
        referenceOptions.outputDirectory = root.appendingPathComponent("Expected commands \(index)")
        let reference = try ExportPlan(input: source.url, asset: source, options: referenceOptions)
        _ = try reference.task(tools: tools, service: RPUService(tools: tools, temp: config.tempURL, configuration: config)).run(runner) { _ in }
        expected.append(try reference.items.map { try FileChecksum.sha256($0.output) })
    }
    func shell(_ commands: [String]) throws {
        _ = try runner.run(ToolCommand(URL(fileURLWithPath: "/bin/bash"), ["-c", commands.joined(separator: "\n\n")]),
                           job: "Copied commands", stage: "Shell")
    }
    func scratchIsEmpty() throws -> Bool {
        try !FileManager.default.contentsOfDirectory(atPath: config.tempURL.path).contains { $0.hasPrefix(".dovi-export.") || $0.hasSuffix(".hevc") }
    }
    let copied = plans.map { $0.commands(tools: tools) }
    try shell(copied.flatMap { $0 })
    let results = try plans.map { try $0.items.map { try FileChecksum.sha256($0.output) } }
    try expect(try expected[0] != expected[1] && results == expected && scratchIsEmpty(),
               "Copied dual-track Full, BL and RPU commands use independent layers for files with the same name and clean up temporary HEVC")

    // An existing explicit BL export makes FFmpeg fail even though the input still exists.
    let full = plans[1].items.first { $0.layer == .combined }!.output
    try FileManager.default.removeItem(at: full)
    do {
        try shell(copied[1])
        throw DoviRemuxerError("Expected copied dual-track extraction to fail for an existing BL output")
    } catch is ToolFailure {
        try expect(try !FileManager.default.fileExists(atPath: full.path) && scratchIsEmpty(),
                   "Failed copied extraction skips mux and cleans up temporary layers")
    }
}

private func checkDualTrackRemuxDiskSpace(_ root: URL, asset: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    var config = Configuration()
    config.tempDirectory = root.appendingPathComponent("Dual-track remux working").path
    var draft = BatchRules(configuration: config).request(for: asset, subtitles: [])
    draft.options.format = .mkv; draft.options.rpu.enabled = false
    draft.options.createSubfolder = true
    draft.options.outputDirectory = root.appendingPathComponent("Dual-track remux output")
    let plan = try draft.plan(), initial = try plan.diskAllocations()
    try expect(initial.count == 3, "A new dual-track Remux needs room for the separate layers, joined HEVC and final MKV")
    let submitted = try draft.identifyForMKV(tools: tools, runner: runner)
    func stopAtMux(_ request: RemuxRequest) throws {
        let interrupted = ToolRunner()
        do {
            try RemuxJob(tools: tools, runner: interrupted).run(request) { event in
                if event.stage == LogStage.mux && event.level == .stage && event.message == "Starting mkvmerge." { interrupted.cancel() }
            }
            throw DoviRemuxerError("Expected interruption after joining dual-track video")
        } catch is CancellationError {}
    }
    try stopAtMux(submitted)
    try expect(try plan.diskAllocations() == Array(initial.suffix(1)) && submitted.plan().diskAllocations() == Array(initial.suffix(1)),
               "Once verified BL+EL HEVC exists, both the draft preview and submitted plan need room only for the final MKV")
    var renamed = submitted
    renamed.options.filename = "Renamed DV7"
    renamed.options.title = "New DV7 title"
    let remaining = try renamed.plan().diskAllocations()
    let renamedDirectory = draft.options.outputDirectory.appendingPathComponent("New DV7 title")
    try expect(remaining.count == 1 && remaining[0].directory.path == renamedDirectory.path && remaining[0].bytes == initial.last?.bytes,
               "The new name and title require space only for the final MKV in its renamed subfolder")
    let original = try submitted.cachedWorkingFiles(tools: tools)[.baseHEVC]!
    try stopAtMux(renamed)
    let linked = try renamed.cachedWorkingFiles(tools: tools)[.baseHEVC]!
    try expect(original.identity != nil && linked.identity == original.identity && linked.path != original.path,
               "The renamed task links the verified joined HEVC into its own workspace")
    let resumed = try RemuxJob(tools: tools, runner: runner).run(renamed)
    let result = try Inspector(tools: tools, temp: root).inspect(resumed.output, runner: runner)
    try expect(resumed.output.lastPathComponent == "Renamed DV7.mkv" && result.title == "New DV7 title"
               && FileManager.default.fileExists(atPath: original.path) && !FileManager.default.fileExists(atPath: linked.path),
               "The renamed task publishes its own MKV and preserves the original task's checkpoint")
}

private func checkDualTrackReusedLayers(_ root: URL, asset: MediaAsset, referenceRPU: URL, tools: Tools, runner: ToolRunner) throws {
    let input = asset.url
    var config = Configuration()
    config.tempDirectory = root.appendingPathComponent("dual-track-layer-temp").path
    config.findRPUAtSource = false; config.findRPUInOutput = false
    let layerService = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    var options = ExportOptions(configuration: config)
    options.outputDirectory = root.appendingPathComponent("dual-track-layer-output")
    options.kinds = [.hevc]; options.layers = [.base, .enhancement]
    let split = try ExportPlan(input: input, asset: asset, options: options)
    let layers = try split.task(tools: tools, service: layerService).run(runner) { _ in }
    let el = layers.first { $0.lastPathComponent.hasSuffix(".EL.hevc") }!
    let movedEL = input.deletingLastPathComponent().appendingPathComponent(el.lastPathComponent)
    try FileManager.default.moveItem(at: el, to: movedEL)
    defer { try? FileManager.default.removeItem(at: movedEL) }
    options.outputDirectory = root.appendingPathComponent("dual-track-join-output")
    options.kinds = [.hevc, .rpu]; options.layers = [.combined]
    let join = try ExportPlan(input: input, asset: asset, options: options)
    let full = join.items.first { $0.layer == .combined }!.output
    try expect(join.diskAllocations().map(\.directory.path) == [full.deletingLastPathComponent().path],
               "A Full export from verified BL and EL needs space only for its output")
    let commands = Mutex<[LogEvent]>([])
    let joined = try join.task(tools: tools, service: layerService).run(runner) { event in
        if event.level == .command { commands.withLock { $0.append(event) } }
    }
    let joinedRPU = join.items.first { $0.kind == .rpu }!.output
    try expect(try Set(joined) == Set(join.outputs) && FileChecksum.sha256(joinedRPU) == FileChecksum.sha256(referenceRPU)
               && layerService.videoFrameCount(input, runner: runner) == layerService.summary(joinedRPU, runner: runner).frames
               && commands.withLock { !$0.contains { $0.tool == "ffmpeg" } },
               "Full and RPU reuse verified BL in another directory and EL beside the source without reopening the transport stream")
}

private func dualTrackFullExport(_ root: URL, asset: MediaAsset, tools: Tools) throws -> JobTask {
    let config = Configuration()
    var options = ExportOptions(configuration: config)
    options.outputDirectory = root.appendingPathComponent("output")
    options.tempDirectory = root.appendingPathComponent("working")
    options.kinds = [.hevc]; options.layers = [.combined]
    let service = RPUService(tools: tools, temp: options.tempDirectory, configuration: config)
    return try ExportPlan(input: asset.url, asset: asset, options: options).task(tools: tools, service: service)
}

func interruptDualTrackExport(root: URL, input: URL) throws -> Never {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 20)
    let asset = try Inspector(tools: tools, temp: root).inspect(input, runner: runner)
    _ = try dualTrackFullExport(root, asset: asset, tools: tools).run(runner) { event in
        if event.level == .command, event.tool == tools["dovi_tool"].lastPathComponent,
           event.message.contains(" mux ") { _exit(91) }
    }
    throw DoviRemuxerError("The export completed before it could be interrupted")
}

private func checkInterruptedDualTrackExport(_ root: URL, asset: MediaAsset, bl: URL, referenceRPU: URL, tools: Tools, runner: ToolRunner) throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--interrupt-dual-track-export", root.path, asset.url.path]
    try child.run(); child.waitUntilExit()
    try expect(child.terminationStatus == 91, "The child stopped after extracting both layers")
    let workspace = try TemporaryStorage.operationDirectory(asset.url, kind: "export", root: root.appendingPathComponent("working"))
    func layerFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: workspace, includingPropertiesForKeys: nil).filter { $0.pathExtension == "hevc" }
    }
    try expect(try layerFiles().count == 2, "An interrupted Full HEVC export leaves both layer files")
    let outputs = try dualTrackFullExport(root, asset: asset, tools: tools).run(runner) { _ in }
    try expect(try outputs.count == 1 && layerFiles().isEmpty, "Retry publishes Full HEVC and removes both abandoned layers")
    let rpu = try RPUService(tools: tools, temp: root).extract(outputs[0], runner: runner)
    try expect(try FileChecksum.sha256(rpu) == FileChecksum.sha256(referenceRPU)
               && decodedHEVCChecksum(outputs[0], tools: tools, runner: runner) == decodedHEVCChecksum(bl, tools: tools, runner: runner),
               "Full HEVC joined from two tracks keeps the RPU and every picture")
}

private func checkFullP7LayersAndRPU(_ root: URL, full: URL, bl: URL, el: URL, referenceRPU: URL, tools: Tools, runner: ToolRunner) throws {
    let input = root.appendingPathComponent("joint-p7-base.mkv")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", input.path, full.path], allowedExitCodes: [0, 1]),
        job: "HEVC fixture", stage: "P7 container")
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("joint-p7-resume-temp").path
    config.findRPUAtSource = false; config.findRPUInOutput = false
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(input, runner: runner)
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    var options = ExportOptions(configuration: config)
    options.kinds = [.hevc]; options.layers = [.combined]
    let resumeDirectory = root.appendingPathComponent("joint-p7-resume")
    options.outputDirectory = resumeDirectory
    let expectedRPU = try FileChecksum.sha256(referenceRPU), expectedBL = try decodedHEVCChecksum(bl, tools: tools, runner: runner)
    var standalone = options
    standalone.kinds = [.rpu]; standalone.outputDirectory = root.appendingPathComponent("full-p7-rpu")
    let rpuPlan = try ExportPlan(input: input, asset: asset, options: standalone), rpuEvents = Mutex<[LogEvent]>([])
    let rpuFiles = try rpuPlan.task(tools: tools, service: service).run(runner) { event in rpuEvents.withLock { $0.append(event) } }
    try expect(try rpuFiles.count == 1 && FileChecksum.sha256(rpuFiles[0]) == expectedRPU
               && rpuEvents.withLock { $0.contains { $0.level == .command && $0.message.contains("dovi_split=mode=el_rpu") } }
               && rpuPlan.commands(tools: tools).first?.contains("dovi_split=mode=el_rpu") == true,
               "Full DV7 RPU retains exact original bytes through the smaller EL/RPU pipe")
    let fullPlan = try ExportPlan(input: input, asset: asset, options: options)
    let retainedFull = try fullPlan.task(tools: tools, service: service).run(runner, { _ in })[0]
    let retainedStamp = try FileStamp(retainedFull), expectedFull = try FileChecksum.sha256(retainedFull)
    let cases: [(name: String, layers: Set<HEVCLayer>, reuseFull: Bool)] = [
        ("base", [.base], false), ("full", [.combined, .base], false), ("el", [.enhancement], false),
        ("all", Set(HEVCLayer.allCases), false), ("resume", [.base], true)
    ]
    options.kinds = [.hevc, .rpu]
    var verifiedBL: String?
    for (name, layers, reuseFull) in cases {
        options.layers = layers
        options.outputDirectory = reuseFull ? resumeDirectory : root.appendingPathComponent("joint-p7-\(name)-output")
        options.tempDirectory = reuseFull ? config.tempURL : root.appendingPathComponent("joint-p7-\(name)-temp")
        let plan = try ExportPlan(input: input, asset: asset, options: options)
        let caseService = RPUService(tools: tools, temp: options.tempDirectory, configuration: config)
        let task = try plan.task(tools: tools, service: caseService)
        let events = Mutex<[LogEvent]>([])
        let results = try task.run(runner) { event in events.withLock { $0.append(event) } }
        let commands = events.withLock { $0.filter { $0.level == .command }.map(\.message) }
        let video = reuseFull ? retainedFull : input
        try expect(Set(results) == Set(plan.outputs) && commands.filter { $0.contains(video.path) }.count == 1
                   && (reuseFull || !commands.contains { $0.contains(" demux ") }) && plan.commands(tools: tools).count == 1,
                   "Full DV7 layers and RPU share one media read in execution and preview: \(name), \(commands)")
        if reuseFull {
            try expect(try FileStamp(retainedFull) == retainedStamp
                       && !commands.contains { $0.contains(input.path) || $0.contains("extract-rpu") },
                       "Adding BL and RPU reuses the Full stream and Original RPU without reopening the container")
        }
        if let output = plan.items.first(where: { $0.layer == .combined })?.output {
            try expect(try FileChecksum.sha256(output) == expectedFull, "Joint export preserves Full HEVC bytes")
        }
        let exportedRPU = plan.items.first { $0.kind == .rpu }!.output
        try expect(try FileChecksum.sha256(exportedRPU) == expectedRPU, "Joint layer export preserves the original RPU bytes: \(name)")
        if let exportedEL = plan.items.first(where: { $0.layer == .enhancement })?.output {
            try expect(try FileChecksum.sha256(exportedEL) == FileChecksum.sha256(el)
                       && commands.filter { $0.contains("extract-rpu") }.allSatisfy { $0.contains(input.path) && $0.hasSuffix(" -") }
                       && commands.contains { $0.contains(input.path) && $0.contains("dovi_split=mode=el_rpu") && $0.contains("extract-rpu") },
                       "Fresh DV7 EL and RPU are identical to the separate outputs and need no read of published EL: \(name)")
        }
        if let exportedBL = plan.items.first(where: { $0.layer == .base })?.output {
            // Decode each distinct stream once.
            let checksum = try FileChecksum.sha256(exportedBL)
            if checksum != verifiedBL {
                try expect(try decodedHEVCChecksum(exportedBL, tools: tools, runner: runner) == expectedBL, "Joint BL and RPU retain the base-layer picture: \(name)")
                verifiedBL = checksum
            }
            let dvUnits = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", exportedBL.path, "-map", "0:V:0", "-c:v", "copy",
                "-bsf:v", "filter_units=pass_types=62|63", "-f", "hevc", "pipe:1"]), job: "Export checks", stage: "BL units", capture: true)
            try expect(dvUnits.isEmpty, "Joint BL and RPU exclude both EL and RPU from the base layer: \(name)")
        }
        let stamps = try results.map(FileStamp.init)
        events.withLock { $0.removeAll() }
        _ = try task.run(runner) { event in events.withLock { $0.append(event) } }
        try expect(try results.map(FileStamp.init) == stamps && events.withLock { !$0.contains { $0.level == .command } },
                   "Joint layers and RPU resume without rereading the source: \(name)")
    }

    options.tempDirectory = root.appendingPathComponent("moved-p7-layers-temp")
    options.outputDirectory = root.appendingPathComponent("moved-p7-layers-out")
    options.kinds = [.hevc]
    options.layers = [.base, .enhancement]
    let layerPlan = try ExportPlan(input: input, asset: asset, options: options)
    let layerService = RPUService(tools: tools, temp: options.tempDirectory, configuration: config)
    let layers = try layerPlan.task(tools: tools, service: layerService).run(runner) { _ in }
    let moved = try layers.map { layer in
        let destination = input.deletingLastPathComponent().appendingPathComponent(layer.lastPathComponent)
        try FileManager.default.moveItem(at: layer, to: destination)
        return destination
    }
    standalone.outputDirectory = root.appendingPathComponent("rpu-from-existing-el")
    standalone.tempDirectory = options.tempDirectory
    let elsewhere = try ExportPlan(input: input, asset: asset, options: standalone)
    let commands = Mutex<[String]>([])
    let copiedRPU = try elsewhere.task(tools: tools, service: layerService).run(runner) { event in
        if event.level == .command { commands.withLock { $0.append(event.message) } }
    }[0]
    let movedEL = moved.first { $0.lastPathComponent.hasSuffix(".EL.hevc") }!
    try expect(try FileChecksum.sha256(copiedRPU) == expectedRPU && commands.withLock { events in
        events.contains { $0.contains("extract-rpu") && $0.contains(movedEL.path) }
            && !events.contains { $0.contains(tools["ffmpeg"].path) }
    }, "RPU export to a new directory uses the verified EL moved beside the source: \(commands.withLock { $0 })")

    var generation = GenerateOptions(input: input, configuration: config)
    generation.remux.tempDirectory = options.tempDirectory
    let plan = try GeneratePlan(source: input, asset: asset, options: generation)
    try expect(Set(plan.exportedFELLayers()?.files.map(\.path) ?? []) == Set(moved.map(\.path)),
               "Generate uses both verified layers after they move beside the unchanged source")
    let stamp = try FileStamp(movedEL)
    let replacement = movedEL.appendingPathExtension("copy")
    try FileManager.default.copyItem(at: movedEL, to: replacement)
    try FileManager.default.removeItem(at: movedEL)
    try FileManager.default.moveItem(at: replacement, to: movedEL)
    let copied = try FileStamp(movedEL)
    try expect(copied.size == stamp.size && copied.modified == stamp.modified && copied.identity != stamp.identity,
               "The copied EL has the same length and date and a different file identity")
    try expect(plan.exportedFELLayers() == nil, "A substitute cannot replace a published EL")
    options.outputDirectory = input.deletingLastPathComponent()
    options.createSubfolder = false
    let beside = try ExportPlan(input: input, asset: asset, options: options)
    try expect(beside.reusableOutputs(in: Set(moved), configuration: config) == Set(moved).subtracting([movedEL]),
               "Export preflight accepts the moved BL and rejects a replaced EL")
}

private func decodedHEVCChecksum(_ file: URL, tools: Tools, runner: ToolRunner) throws -> Data {
    try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-xerror", "-i", file.path, "-map", "0:V:0", "-pix_fmt", "yuv420p10le",
        "-f", "hash", "-hash", "sha256", "-"]), job: "Export checks", stage: "Decoded samples", capture: true)
}

private func checkExportContainerColors(_ root: URL, tools: Tools, runner: ToolRunner) throws {
    let plain = root.appendingPathComponent("untagged-hevc.mp4")
    let mp4 = root.appendingPathComponent("container-color.mp4"), mkv = root.appendingPathComponent("container-color.mkv")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=64x48:rate=2:duration=1",
        "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-x265-params", "pools=none:frame-threads=1:log-level=error", "-tag:v", "hvc1", plain.path]),
        job: "HEVC fixture", stage: "Untagged HEVC")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", plain.path, "-c:v", "copy", "-tag:v", "hvc1",
        "-movflags", "+write_colr", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", mp4.path]),
        job: "HEVC fixture", stage: "MP4 color record")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", mkv.path, "--color-primaries", "0:9", "--color-transfer-characteristics", "0:16",
        "--color-matrix-coefficients", "0:9", plain.path], allowedExitCodes: [0, 1]), job: "HEVC fixture", stage: "MKV color record")
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("export-container-color-temp").path
    let inspector = Inspector(tools: tools, temp: config.tempURL)
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    var options = ExportOptions(configuration: config)
    options.kinds = [.hevc]; options.outputDirectory = root.appendingPathComponent("export-container-color-outputs")
    for input in [mp4, mkv] {
        let container = input.pathExtension.uppercased()
        options.layers = input == mp4 ? [.combined, .base] : [.base]
        let asset = try inspector.inspect(input, runner: runner)
        let plan = try ExportPlan(input: input, asset: asset, options: options)
        let results = try plan.task(tools: tools, service: service).run(runner, { _ in })
        let expected = try decodedHEVCChecksum(input, tools: tools, runner: runner)
        try expect(results.count == 1, "\(container) exports one copy of single-layer HEVC")
        for output in results {
            let probe = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-show_entries", "stream=color_space,color_transfer,color_primaries",
                "-of", "json", output.path]), job: "Export checks", stage: "Raw HEVC color", capture: true)
            let json = try JSONSerialization.jsonObject(with: probe) as? [String: [[String: String]]]
            try expect(json?["streams"]?.first == ["color_primaries": "bt2020", "color_transfer": "smpte2084", "color_space": "bt2020nc"],
                       "\(container) color record survives as HEVC VUI")
            try expect(try decodedHEVCChecksum(output, tools: tools, runner: runner) == expected,
                       "Copying \(container) color metadata leaves decoded samples identical")
        }
    }
}

private func checkFullRawHEVCExports(_ root: URL, input: URL, references: [HEVCLayer: URL], referenceRPU: URL, tools: Tools, runner: ToolRunner) throws {
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("full-raw-temp").path
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(input, sampleDV: true, runner: runner)
    let cases: [(Set<HEVCLayer>, String)] = [
        ([.combined], "/bin/cp"), ([.base, .enhancement], tools["dovi_tool"].path), ([.enhancement], tools["dovi_tool"].path)
    ]
    for (index, (layers, executable)) in cases.enumerated() {
        var options = ExportOptions(configuration: config)
        options.kinds = [.hevc]; options.layers = layers
        options.outputDirectory = root.appendingPathComponent("full-raw-\(index)")
        let plan = try ExportPlan(input: input, asset: asset, options: options)
        let events = Mutex<[LogEvent]>([])
        let files = try plan.task(tools: tools, service: service).run(runner) { event in events.withLock { $0.append(event) } }
        let commands = events.withLock { $0.filter { $0.level == .command }.map(\.message) }
        try expect(files.count == layers.count && commands.count == 1 && commands[0].contains(executable)
                   && !commands[0].contains(tools["ffmpeg"].path) && plan.commands(tools: tools).first?.contains(executable) == true,
                   "Full raw HEVC can be copied or demuxed directly in one command")
        if layers == [.enhancement] {
            try expect(commands[0].contains("--el-only") && !commands[0].contains("/dev/null"),
                       "Direct EL export skips writing the base layer")
        }
        for item in plan.items {
            try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(references[item.layer!]!),
                       "Direct raw HEVC export preserves the original video bytes")
        }
    }
    let uppercase = root.appendingPathComponent("Upper raw.HEVC")
    try FileManager.default.copyItem(at: input, to: uppercase)
    let inspected = try Inspector(tools: tools, temp: config.tempURL).inspect(uppercase, sampleDV: true, runner: runner)
    var options = ExportOptions(configuration: config)
    options.layers = [.base, .enhancement]
    options.outputDirectory = root.appendingPathComponent("full-raw-uppercase")
    for kind in [ExportKind.rpu, .hevc] {
        options.kinds = [kind]
        let plan = try ExportPlan(input: uppercase, asset: inspected, options: options)
        try expect(plan.commands(tools: tools).first?.contains("pipe:1 | ") == true,
                   "The uppercase HEVC command preview uses the same stream-copy fallback as the job")
        let files = try plan.task(tools: tools, service: service).run(runner) { _ in }
        try expect(files.count == plan.items.count && files.count == (kind == .rpu ? 1 : 2),
                   "An uppercase HEVC filename still exports RPU and both DV7 layers")
        for item in plan.items {
            let reference = item.layer.flatMap { references[$0] } ?? referenceRPU
            try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(reference),
                       "Uppercase HEVC fallback preserves the requested bytes")
        }
    }
}

private func checkUnsignalledHEVCExports(_ root: URL, full: URL, references: [HEVCLayer: URL], referenceRPU: URL, tools: Tools, runner: ToolRunner) throws {
    let input = root.appendingPathComponent("unsignalled.hevc")
    try FileManager.default.copyItem(at: full, to: input)
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("unsignalled-temp").path
    config.findRPUAtSource = false; config.findRPUInOutput = false
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    var asset = try Inspector(tools: tools, temp: config.tempURL).inspect(input, runner: runner)
    // Raw P7 need not advertise its profile through passive metadata.
    let video = asset.tracks.firstIndex { $0.kind == .video }!
    asset.tracks[video].dvProfile = nil; asset.tracks[video].dvUncertain = true
    for (name, layers, rpu) in [("base", Set([HEVCLayer.base]), false), ("enhancement", Set([HEVCLayer.enhancement]), false), ("joint", Set(HEVCLayer.allCases), true)] {
        var options = ExportOptions(configuration: config)
        options.kinds = rpu ? [.hevc, .rpu] : [.hevc]; options.layers = layers; options.sampleSeconds = 0.5
        options.outputDirectory = root.appendingPathComponent("unsignalled-" + name)
        let plan = try ExportPlan(input: input, asset: asset, options: options)
        let task = try plan.task(tools: tools, service: service)
        let events = Mutex<[LogEvent]>([])
        let files = try task.run(runner) { event in events.withLock { $0.append(event) } }
        try expect(files.count == layers.count + (rpu ? 1 : 0) && Set(files).isSubset(of: Set(task.outputs)),
                   "Unknown-profile layer outputs are reserved before Run and all requested P7 layers are exported")
        for item in plan.items {
            let reference = item.kind == .rpu ? referenceRPU : references[item.layer!]!
            try expect(try FileChecksum.sha256(item.output) == FileChecksum.sha256(reference), "Runtime profile confirmation preserves the requested HEVC layer/RPU bytes")
        }
        let stamps = try files.map(FileStamp.init)
        _ = try AppDataStorage.clean(includeRecovery: false)
        events.withLock { $0.removeAll() }
        _ = try task.run(runner) { event in events.withLock { $0.append(event) } }
        try expect(try files.map(FileStamp.init) == stamps && events.withLock { !$0.contains { $0.level == .command } },
                   "Confirmed unknown-profile exports resume without rereading media even after metadata-cache cleanup")
    }
    try checkRPUFreeLayerDetection(root, full: full, baseLayer: references[.base]!, referenceRPU: referenceRPU, tools: tools, runner: runner)
}

private func checkRPUFreeLayerDetection(_ root: URL, full: URL, baseLayer: URL, referenceRPU: URL, tools: Tools, runner: ToolRunner) throws {
    let noRPU = root.appendingPathComponent("no-rpu.hevc"), late = root.appendingPathComponent("late-el.hevc")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", full.path, "-c:v", "copy", "-bsf:v", "filter_units=remove_types=62", noRPU.path]), job: "HEVC fixture", stage: "Remove RPU")
    var prefixed = Data()
    let prefix = try Data(contentsOf: baseLayer)
    for _ in 0..<8 { prefixed.append(prefix) }
    prefixed.append(try Data(contentsOf: full)); try prefixed.write(to: late)

    for input in [noRPU, late] {
        var config = Configuration(); config.tempDirectory = root.appendingPathComponent(input.lastPathComponent + "-temp").path
        config.findRPUAtSource = false; config.findRPUInOutput = false
        let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        let bl = input.appendingPathExtension("reference.BL.hevc"), el = input.appendingPathExtension("reference.EL.hevc")
        if input == noRPU {
            _ = try runner.run(ToolCommand(tools["dovi_tool"], ["demux", "-b", bl.path, "-e", el.path, input.path]), job: "HEVC reference", stage: "Demux")
        }
        var asset = try Inspector(tools: tools, temp: config.tempURL).inspect(input, runner: runner)
        if input == late, let video = asset.tracks.firstIndex(where: { $0.kind == .video }) {
            asset.tracks[video].dvProfile = nil
            asset.tracks[video].dvSignalled = true
            asset.tracks[video].dvUncertain = true
        }
        var options = ExportOptions(configuration: config)
        options.kinds = [.hevc]; options.layers = [.base, .enhancement]
        options.outputDirectory = root.appendingPathComponent(input.lastPathComponent + "-outputs")
        let plan = try ExportPlan(input: input, asset: asset, options: options)
        let events = Mutex<[LogEvent]>([]), task = try plan.task(tools: tools, service: service)
        if input == late {
            do {
                _ = try task.run(runner) { event in events.withLock { $0.append(event) } }
                throw DoviRemuxerError("A mixed BL-only/EL stream must not be published as BL")
            } catch is ToolFailure { }
            let checkedBeyondPrefix = events.withLock { $0.contains {
                $0.level == .command && $0.stage == "Stream export" && $0.message.contains("filter_units=pass_types=63")
            } }
            try expect(checkedBeyondPrefix && plan.outputs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
                       "A stream signalling DV still checks beyond an EL-free prefix before publishing BL")
            try checkLayerFreeSample(root, input: input, config: config, referenceRPU: referenceRPU, tools: tools, runner: runner)
            continue
        }
        let files = try task.run(runner) { event in events.withLock { $0.append(event) } }
        try expect(try files.count == 2 && FileChecksum.sha256(files[0]) == FileChecksum.sha256(bl) && FileChecksum.sha256(files[1]) == FileChecksum.sha256(el),
                   "EL is detected and demuxed even when the stream contains no RPU")
        let scans = events.withLock { $0.filter { $0.level == .command && $0.message.contains("filter_units=pass_types=63") }.count }
        try expect(scans == 1, "A positive bounded EL prefix avoids a separate full-source classification scan")
        _ = try AppDataStorage.clean(includeRecovery: false)
        events.withLock { $0.removeAll() }
        _ = try task.run(runner) { event in events.withLock { $0.append(event) } }
        try expect(events.withLock { !$0.contains { $0.level == .command } }, "Layer-scan results and completed exports survive resume without media reads")
    }
}

private func checkLayerFreeSample(_ root: URL, input: URL, config: Configuration, referenceRPU: URL, tools: Tools, runner: ToolRunner) throws {
    var config = config; config.findRPUAtSource = true
    let original = input.deletingLastPathComponent().appendingPathComponent(try TemporaryStorage.originalName(input))
    try FileManager.default.copyItem(at: referenceRPU, to: original)
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let existing = try service.existingOriginal(input, runner: runner)
    try expect(try existing != nil && service.summary(existing!, runner: runner).profile == 7, "An EL-free sample may have a cached full P7 RPU")
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(input, runner: runner)
    let reference = root.appendingPathComponent("layer-free-sample.hevc")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", input.path, "-map", "0:v:0", "-t", "0.5", "-c:v", "copy", "-f", "hevc", reference.path]), job: "HEVC reference", stage: "Sample")
    let selections: [Set<HEVCLayer>] = [[.base, .enhancement], [.enhancement]]
    for layers in selections {
        var options = ExportOptions(configuration: config)
        options.kinds = [.hevc]; options.layers = layers; options.sampleSeconds = layers.contains(.base) ? 0.5 : 0.4
        options.outputDirectory = root.appendingPathComponent("layer-free-sample-\(layers.count)")
        let task = try ExportPlan(input: input, asset: asset, options: options).task(tools: tools, service: service)
        let events = Mutex<[LogEvent]>([])
        let files = try task.run(runner) { event in events.withLock { $0.append(event) } }
        try expect(files.count == (layers.contains(.base) ? 1 : 0), "An EL-free sample omits EL even when the complete source has later EL")
        if let file = files.first { try expect(try FileChecksum.sha256(file) == FileChecksum.sha256(reference), "The BL sample preserves its exact stream-copy bytes") }
        let reads = events.withLock { $0.filter { $0.level == .command && $0.message.contains(tools["ffmpeg"].path) } }
        try expect((layers != selections[0] || !reads.isEmpty) && reads.allSatisfy { $0.message.contains("-t ") },
                   "All source reads for short HEVC samples are bounded")
    }
    var options = ExportOptions(configuration: config)
    options.kinds = [.hevc]; options.layers = [.base, .enhancement]; options.sampleSeconds = 0.3
    options.outputDirectory = root.appendingPathComponent("cancelled-layer-sample")
    let plan = try ExportPlan(input: input, asset: asset, options: options), cancelled = ToolRunner()
    do {
        _ = try plan.task(tools: tools, service: service).run(cancelled) { event in
            if event.level == .command && event.stage == "Stream export" { cancelled.cancel() }
        }
        throw DoviRemuxerError("Layer inspection cancellation must propagate")
    } catch is CancellationError { }
    try expect(plan.outputs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "Cancelling layer detection never publishes candidate HEVC")
    try checkKnownP7LayerFreeSamples(root, input: input, config: config, referenceRPU: referenceRPU, tools: tools, runner: runner)
}
