import Foundation
import DoviRemuxerCore

func checkRemuxTruncatedSource(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner()
    let original = root.appendingPathComponent("Complete.mp4")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x72:rate=24:duration=5",
        "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=5", "-c:v", "libx264", "-c:a", "aac",
        "-movflags", "+faststart", original.path])
    let matroska = root.appendingPathComponent("Complete.mkv")
    try runner.media(tools["mkvmerge"], ["-o", matroska.path, original.path])
    var config = Configuration(); config.tempDirectory = root.path
    var rules = BatchRules(configuration: config)
    rules.outputDirectory = root.appendingPathComponent("truncated-out")
    let job = RemuxJob(tools: tools, runner: runner)
    for source in [original, matroska] {
        let suffix = source.pathExtension
        let truncated = root.appendingPathComponent("Truncated." + suffix)
        let bytes = try Data(contentsOf: source)
        // FFmpeg reports a packet cut in half, but not a file that ends between packets.
        let packets = try runner.media(tools["ffprobe"], ["-v", "error", "-show_entries", "packet=pos,size", "-of", "csv=p=0", source.path])
        let ends = String(decoding: packets, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line -> Int? in
            let values = line.split(separator: ",").compactMap { Int($0) }
            return values.count == 2 ? values[0] + values[1] : nil
        }.sorted()
        try bytes.prefix(suffix == "mp4" ? ends[ends.count / 2] : bytes.count / 2).write(to: truncated)
        let asset = try Inspector(tools: tools, temp: root).inspect(truncated, runner: runner)
        try expect((asset.duration ?? 0) > 4.9 && asset.tracks.count == 2, "Truncated \(suffix) still has readable track and duration headers")
        for format in [OutputFormat.mp4, .mkv] {
            rules.format = format
            let request = rules.request(for: asset, subtitles: [])
            let plan = try request.plan()
            do {
                _ = try job.run(request)
                throw NSError(domain: "\(format.rawValue) published a truncated movie", code: 1)
            } catch let error as DoviRemuxerError {
                let expected = suffix == "mkv" ? "before its declared segment size" : "before its declared data size"
                try expect(error.message.contains(expected), "Remux reports the incomplete \(suffix) input")
            }
            let directory = plan.output.deletingLastPathComponent().path
            try expect(!FileManager.default.fileExists(atPath: directory) || FileManager.default.contentsOfDirectory(atPath: directory).isEmpty,
                       "\(format.rawValue) leaves neither partial nor published movie after an aborted read")
        }
    }
}

/// A streamed Matroska declares no size, so only FFmpeg notices that it ends early, and it still exits with code 0.
func checkIncompleteReads(_ root: URL) throws {
    let folder = root.appendingPathComponent("incomplete"), manager = FileManager.default
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner()
    var config = Configuration(); config.tempDirectory = folder.appendingPathComponent("temp").path; config.createSubfolder = false
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let raw = folder.appendingPathComponent("HDR10.hevc")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x128:rate=24:duration=2",
        "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
        "-x265-params", "pools=1:frame-threads=1:log-level=error", raw.path])
    let rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 48, shift: 0, runner: runner)
    let dolbyVision = folder.appendingPathComponent("DV.hevc")
    try runner.media(tools["dovi_tool"], ["inject-rpu", "-i", raw.path, "-r", rpu.path, "-o", dolbyVision.path])
    func rejects(_ message: String, _ work: () throws -> Void) throws {
        do { try work() } catch let error as DoviRemuxerError where error.message == localized("An input could not be read completely.") { return }
        throw DoviRemuxerError(message)
    }
    for (video, hasRPU) in [(raw, false), (dolbyVision, true)] {
        let name = video.deletingPathExtension().lastPathComponent
        let complete = folder.appendingPathComponent(name + " complete.mkv"), cut = folder.appendingPathComponent(name + " cut.mkv")
        // mkvmerge signals the DV profile, which lets dovi_tool read a Matroska directly.
        let signalled = folder.appendingPathComponent(name + ".mkv")
        try runner.media(tools["mkvmerge"], ["-o", signalled.path, "--default-duration", "0:24fps", video.path])
        try runner.media(tools["ffmpeg"], ["-v", "error", "-i", signalled.path, "-c", "copy", "-strict", "-2", "-live", "1", complete.path])
        if hasRPU {
            try expect(try service.summary(service.extract(complete, runner: runner), runner: runner).frames == 48, "A complete streamed Matroska keeps its RPU")
        }
        let bytes = try Data(contentsOf: complete)
        try bytes.prefix(bytes.count * 2 / 3).write(to: cut)
        let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(cut, runner: runner)
        try expect((asset.tracks.video?.dvProfile == 8) == hasRPU, "\(name): the container signals its DV profile")
        try rejects("\(name): a shortened RPU was accepted") { _ = try service.extract(cut, runner: runner) }
        try expect(!service.hasNoRPU(cut), "\(name): an incomplete read does not record a missing RPU")
        let output = folder.appendingPathComponent(name + " output")
        try rejects("\(name): Export published a shortened HEVC") {
            var options = ExportOptions(configuration: config)
            options.kinds = [.hevc]; options.layers = [.combined]; options.outputDirectory = output
            _ = try ExportPlan(input: cut, asset: asset, options: options).task(tools: tools, service: service).run(runner, { _ in })
        }
        try rejects("\(name): Hybrid published a shortened movie") {
            var remux = RemuxOptions(input: cut, configuration: config); remux.outputDirectory = output
            var options = HybridOptions(remux: remux)
            options.output = .hevc; options.useDonorRPU = !hasRPU; options.fix.l5Mode = .keep; options.fix.fixL6 = false
            let plan = try HybridPlan(base: cut, donor: hasRPU ? nil : rpu, asset: asset, options: options)
            _ = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()
        }
        let files = manager.enumerator(at: output, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        try expect(!files.contains { $0.pathExtension == "hevc" }, "\(name): an incomplete read publishes no video")
    }
    print("✓ Export, Hybrid and RPU extraction reject an input that FFmpeg reads only partly.")
}

func checkRemuxInputChanges(_ root: URL, asset: MediaAsset, tools: Tools) throws {
    for phase in ["identify", "validate"] {
        let folder = root.appendingPathComponent("changed-srt-" + phase)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let subtitle = folder.appendingPathComponent("Input.pol.srt"), replacement = folder.appendingPathComponent("replacement.srt")
        let before = "1\n00:00:00,250 --> 00:00:00,800\nOriginal text\n"
        let after = "1\n00:00:00,250 --> 00:00:00,800\nReplacement subtitle revision\n"
        try before.write(to: subtitle, atomically: true, encoding: .utf8)
        try after.write(to: replacement, atomically: true, encoding: .utf8)
        let armed = folder.appendingPathComponent("armed")
        try Data().write(to: armed)
        let tool = phase == "identify" ? "mkvmerge" : "ffprobe"
        let wrapper = folder.appendingPathComponent(tool)
        let marker = phase == "identify" ? "-J" : "*.partial.mkv"
        let remove = ToolCommand(URL(fileURLWithPath: "/bin/rm"), [armed.path]).shellDescription
        let replace = ToolCommand(URL(fileURLWithPath: "/bin/cp"), [replacement.path, subtitle.path]).shellDescription
        let exists = ToolCommand(URL(fileURLWithPath: "/bin/test"), ["-f", armed.path]).shellDescription
        try """
        #!/bin/sh
        set -e
        for argument in "$@"; do
            case "$argument" in
                \(marker)) if \(exists); then \(remove); \(replace); fi ;;
            esac
        done
        exec \(ToolCommand(tools[tool], []).shellDescription) "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        var config = Configuration()
        config.tools[tool] = wrapper.path
        config.tempDirectory = folder.appendingPathComponent("working").path
        config.createSubfolder = false
        var options = RemuxOptions(input: asset.url, configuration: config)
        options.format = .mkv; options.filename = "Result"; options.outputDirectory = folder.appendingPathComponent("output")
        var video = asset.tracks.first { $0.kind == .video }!
        video.selected = true
        let request = RemuxRequest(asset: asset, tracks: [video, Subtitles.track(at: subtitle)], options: options)
        let plan = try request.plan(), runner = ToolRunner(), wrapped = try Tools(configuration: config)
        if phase == "validate" {
            // The mux had already read the old revision, so the job finishes and copies the current file.
            _ = try RemuxJob(tools: wrapped, runner: runner).run(request)
            let embedded = try runner.media(tools["ffmpeg"], ["-v", "error", "-i", plan.output.path, "-map", "0:s:0", "-f", "srt", "-"])
            let files = try FileManager.default.contentsOfDirectory(atPath: plan.output.deletingLastPathComponent().path)
            try expect(!FileManager.default.fileExists(atPath: armed.path), "The real tool wrapper replaced the SRT at " + phase)
            try expect(try SRTDocument(String(decoding: embedded, as: UTF8.self)) == SRTDocument(before)
                       && Data(contentsOf: plan.subtitles[0].destination) == Data(after.utf8) && !files.contains { $0.contains(".partial") },
                       "An SRT replaced after the mux neither stops the job nor leaves a hidden partial")
            continue
        }
        do {
            _ = try RemuxJob(tools: wrapped, runner: runner).run(request)
            throw NSError(domain: "Remux accepted an SRT replaced during " + phase, code: 1)
        } catch let error as DoviRemuxerError {
            try expect(error.message == "Input files changed during remux.", "Remux rejects the changed SRT during " + phase)
        }
        try expect(!FileManager.default.fileExists(atPath: armed.path), "The real tool wrapper replaced the SRT at " + phase)
        try expect(!FileManager.default.fileExists(atPath: plan.output.path) && !FileManager.default.fileExists(atPath: plan.subtitles[0].destination.path),
                   "Changed inputs publish neither movie nor sidecar")

        _ = try RemuxJob(tools: wrapped, runner: runner).run(request)
        let embedded = try runner.media(tools["ffmpeg"], ["-v", "error", "-i", plan.output.path, "-map", "0:s:0", "-f", "srt", "-"])
        let copied = try Data(contentsOf: plan.subtitles[0].destination)
        try expect(try SRTDocument(String(decoding: embedded, as: UTF8.self)) == SRTDocument(after) && copied == Data(after.utf8),
                   "A fresh retry embeds and copies the same new subtitle revision")
        let completed = try FileStamp(plan.output)
        _ = try RemuxJob(tools: wrapped, runner: runner).run(request)
        try expect(try FileStamp(plan.output) == completed, "An unchanged completed remux remains reusable")
    }
    print("✓ Remux input revisions: changed SRT is rejected before the mux, a later change keeps the finished movie; clean retries and recovery preserve exact subtitles.")
}

func checkRemuxRPUInputReuse(_ root: URL, request original: RemuxRequest, job: RemuxJob) throws {
    let subtitle = root.appendingPathComponent("reuse.pol.srt")
    try "1\n00:00:00,250 --> 00:00:00,800\nOriginal text\n".write(to: subtitle, atomically: true, encoding: .utf8)
    var request = original
    request.tracks.append(Subtitles.track(at: subtitle))
    request.options.filename = "Reuse changed SRT"
    request.options.outputDirectory = root.appendingPathComponent("reuse-output")
    request.options.copyExternalSRT = false
    let plan = try job.run(request), completed = try FileStamp(plan.output)
    let after = Data("1\n00:00:00,250 --> 00:00:00,800\nReplacement subtitle revision\n".utf8)
    do {
        _ = try job.run(request) { event in
            if event.stage == "Fix RPU remux" && event.level == .reused { try? after.write(to: subtitle, options: .atomic) }
        }
        throw NSError(domain: "Fix RPU accepted an SRT replaced during completed-stage recovery", code: 1)
    } catch let error as DoviRemuxerError {
        try expect(error.message.contains("Input") && error.message.contains("changed"), "A reused Fix RPU job still validates its original inputs")
    }
    try expect(try Data(contentsOf: subtitle) == after && FileStamp(plan.output) == completed,
               "The recovery test replaces SRT after cache lookup without rewriting the completed movie")
}

func checkRemuxAttachmentRecovery(_ root: URL, request original: RemuxRequest, job: RemuxJob, tools: Tools) throws {
    let runner = ToolRunner(), inspector = Inspector(tools: tools, temp: root)
    let first = root.appendingPathComponent("first.txt"), second = root.appendingPathComponent("second.txt")
    try Data("First attachment".utf8).write(to: first)
    try Data("Second attachment".utf8).write(to: second)
    let donor = root.appendingPathComponent("Attachment donor.mkv")
    try runner.media(tools["mkvmerge"], ["-o", donor.path, "--attachment-mime-type", "text/plain", "--attach-file", first.path,
        "--attachment-mime-type", "text/plain", "--attach-file", second.path, original.asset.url.path])
    let asset = try inspector.inspect(donor, runner: runner)
    try expect(asset.attachments.map(\.name) == ["first.txt", "second.txt"], "Real Donor exposes two distinct attachment choices")
    for fixes in [false, true] {
        var request = original
        request.options.rpu.enabled = fixes; request.options.rpu.saveRPU = false
        request.options.outputDirectory = root.appendingPathComponent("attachment-recovery-\(fixes)")
        request.additionalAssets = [asset]
        request.additionalAssets[0].attachments[1].selected = false
        let plan = try job.run(request), stamp = try FileStamp(plan.output)
        try expect(try inspector.inspect(plan.output, runner: runner).attachments.map(\.name) == ["first.txt"], "Initial remux includes only the selected Donor attachment")
        try plan.checkExistingOutput()
        _ = try job.run(request)
        try expect(try FileStamp(plan.output) == stamp, "Unchanged attachment selection reuses the completed movie")

        request.additionalAssets[0].attachments[0].selected = false
        request.additionalAssets[0].attachments[1].selected = true
        do { try request.plan().checkExistingOutput(); throw NSError(domain: "Changed Donor attachments accepted by recovery preflight", code: 1) }
        catch is RemuxConflict {}
        var rejected = false
        do { _ = try job.run(request) }
        catch is RemuxConflict { rejected = true }
        catch let error as DoviRemuxerError where error.message.contains("would overwrite") || error.message.hasPrefix("File already exists:") { rejected = true }
        try expect(rejected && (try FileStamp(plan.output)) == stamp, "Changed attachment selection cannot reuse or overwrite the old movie, with or without Fix RPU")
        request.options.outputDirectory = root.appendingPathComponent("attachment-fresh-\(fixes)")
        let fresh = try job.run(request)
        try expect(try inspector.inspect(fresh.output, runner: runner).attachments.map(\.name) == ["second.txt"], "A fresh output uses the newly selected Donor attachment")
    }
    print("✓ Remux attachment recovery: all-asset selections bind preflight, mux receipts and Fix RPU reuse.")
}
