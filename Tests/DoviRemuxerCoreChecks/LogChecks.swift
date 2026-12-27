import Foundation
import Synchronization
import DoviRemuxerCore

func checkLogs() throws {
    var estimate = ProgressEstimate()
    try expect(estimate.update(0.1, at: 0)?.1 == nil, "ETA waits for a stable rate")
    try expect(estimate.update(0.4, at: 6)?.1 == 12, "ETA estimates remaining work from observed throughput")
    try expect(estimate.update(0.3, at: 7) == nil, "Stale progress cannot rewind a stage")
    let overshoot = estimate.update(1.01, at: 8)
    try expect(overshoot?.0 == 99 && overshoot?.1 == 0, "Estimated progress stays at 99% and zero ETA until process success")
    var window = ProgressEstimate()
    _ = window.update(0.01, at: 0)
    _ = window.update(0.40, at: 10)
    try expect(window.update(0.60, at: 30)?.1 == 40, "ETA forgets old bursts after 20 seconds")
    let tick = StageProgress(stage: "Test", phase: nil, percent: 60, remaining: 40)
    try expect(tick.remainingSeconds(at: tick.measuredAt + 3) == 37 && tick.remainingSeconds(at: tick.measuredAt + 45) == 0,
               "ETA counts down between updates and stops at zero")
    let progress = Mutex<[Int]>([])
    func sample(_ tool: String, _ args: [String], _ line: String) -> Bool {
        let tracker = PipelineProgress(commands: [ToolCommand(URL(fileURLWithPath: "/bin/" + tool), args)], stage: "Test", duration: 100) { value in
            if let percent = value?.percent { progress.withLock { $0.append(percent) } }
        }
        defer { tracker.finish() }
        return tracker.consume(tool: tool, message: line)
    }
    try expect(sample("cm_analyze", ["-f", "20-39"], "Frame 29 complete. Last frame: 0.008 seconds. ETA: 0:00:00.114"), "Consume transient absolute CM frame counters")
    try expect(!sample("cm_analyze", ["-f", "20-39"], "Frame 29 failed"), "Keep CM errors")
    try expect(!sample("ffmpeg", [], "out_time_us=25000000"), "Keep FFmpeg verification records")
    _ = sample("mkvmerge", [], "Progress: 72%")
    try expect(progress.withLock { $0 } == [50, 25, 72], "Stage progress uses frame ranges, output time and native mux percentages")
    let a = URL(fileURLWithPath: "/a/Movie.mkv"), b = URL(fileURLWithPath: "/b/Movie.mkv")
    let events = [
        LogEvent(job: "Movie.mkv", stage: LogStage.metadata, source: a, level: .command,
                 message: "$ /opt/homebrew/bin/ffprobe /a/Movie.mkv", tool: "ffprobe", displayMessage: "$ ffprobe /a/Movie.mkv"),
        LogEvent(job: "Movie.mkv", stage: LogStage.metadata, source: a, level: .tool, message: "First line\nSecond line", tool: "ffprobe"),
        LogEvent(job: "Movie.mkv", stage: LogStage.metadata, source: a, level: .warning, message: "Check the source"),
        LogEvent(job: "Movie.mkv", stage: LogStage.metadata, source: a, level: .command, message: "$ ffprobe again", tool: "ffprobe"),
        LogEvent(job: "Movie.mkv", stage: LogStage.metadata, source: a, level: .command, message: "$ mediainfo /a/Movie.mkv", tool: "mediainfo"),
        LogEvent(job: "Movie.mkv", stage: LogStage.metadata, source: a, level: .error, message: "Read failed")
    ]
    let rows = LogLayout.rows(events)
    try expect(rows.filter(\.startsStage).count == 1 && rows.filter(\.startsSource).count == 1,
               "adjacent tools and application messages share one stage and source heading")
    try expect(rows.map(\.id) == events.map(\.id), "grouping preserves event order and scroll anchors")
    let expected = """
    Metadata
      Movie.mkv
      $ /opt/homebrew/bin/ffprobe /a/Movie.mkv
      First line
      Second line
      ⚠ Check the source
      $ ffprobe again
      $ mediainfo /a/Movie.mkv
      ✕ Read failed
    """
    try expect(LogLayout.text(events) == expected, "copied logs retain stage, input, full commands, output and severity without redundant tool headings")
    let otherSource = LogEvent(job: "Movie.mkv", stage: LogStage.metadata, source: b, level: .command, message: "other source", tool: "ffprobe")
    let otherStage = LogEvent(job: "Movie.mkv", stage: LogStage.rpuExtraction, source: a, level: .command, message: "extraction", tool: "ffmpeg")
    let interleaved = LogLayout.rows([events[0], otherSource, events[0], otherStage])
    try expect(interleaved.allSatisfy(\.startsSource) && interleaved.map(\.startsStage) == [true, false, false, true],
               "intervening sources get new input headings; only an actual stage change repeats the main heading")
    try expect(LogLayout.text([events[0], otherSource, otherStage]) == """
    Metadata
      Movie.mkv
      $ /opt/homebrew/bin/ffprobe /a/Movie.mkv

      Movie.mkv
      other source

    RPU extraction
      Movie.mkv
      extraction
    """, "copy preserves chronological file and stage transitions, including identically named inputs")
    let restored = try JSONDecoder().decode(LogEvent.self, from: JSONEncoder().encode(events[0]))
    try expect(restored.id == events[0].id && restored.source == a && restored.message == events[0].message
               && restored.displayMessage == events[0].displayMessage, "archived events retain source identity and both command representations")
    try expect(LogLayout.text([]).isEmpty, "an empty log copies as empty text")

    let ffmpeg = [
        LogEvent(job: "Movie.mkv", stage: "L5", level: .command, message: "$ ffmpeg -i /movie.mkv | dovi_tool extract-rpu", tool: "ffmpeg | dovi_tool"),
        LogEvent(job: "Movie.mkv", stage: "L5", level: .tool, message: "[info] Input #0, matroska, from '/movie.mkv':", tool: "ffmpeg"),
        LogEvent(job: "Movie.mkv", stage: "L5", level: .tool, message: "[hevc @ 0x78b9271180] [warning] Multiple Dolby Vision RPUs found in one AU. Skipping previous.", tool: "ffmpeg"),
        LogEvent(job: "Movie.mkv", stage: "L5", level: .tool, message: "[Parsed_showinfo_0 @ 0x1234] [info] n: 0 pts: 1000 pts_time:1", tool: "ffmpeg"),
        LogEvent(job: "Movie.mkv", stage: "L5", level: .tool, message: "[info] frame= 1 fps=0.0 size=5KiB time=00:00:01.00 speed=1x", tool: "ffmpeg"),
        LogEvent(job: "Movie.mkv", stage: "L5", level: .tool, message: "[hevc @ 0x1234] [error] Invalid NAL unit", tool: "ffmpeg"),
        LogEvent(job: "Movie.mkv", stage: "L5", level: .tool, message: "[hevc @ 0x1234] Invalid input /folder/[info]/movie.mkv", tool: "ffmpeg"),
        LogEvent(job: "Movie.mkv", stage: "L5", level: .warning, message: "L5 needs review"),
        LogEvent(job: "Movie.mkv", stage: "L5", level: .success, message: "Finished"),
        LogEvent(job: "Movie.mkv", stage: "L5", level: .tool, message: "[warning] RPU diagnostic", tool: "dovi_tool")
    ]
    try expect(ffmpeg.filter(FFmpegLogOutput.compact.includes).map(\.id) == Array(ffmpeg[4...]).map(\.id),
               "Compact hides FFmpeg commands, metadata, showinfo and RPU warnings, preserving progress, tagged and untagged errors, app status and other tools")
    try expect(ffmpeg.filter(FFmpegLogOutput.detailed.includes).map(\.id) == ffmpeg.map(\.id), "Detailed restores every collected event without altering its contents")
    try expect(LogLayout.text(ffmpeg).contains("Multiple Dolby Vision RPUs") && LogLayout.text(ffmpeg).contains("$ ffmpeg"), "Full logs retain hidden diagnostics and commands")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ffmpeg-log-check-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let configURL = folder.appendingPathComponent("config.json")
    var config = Configuration()
    try expect(config.ffmpegLogOutput == .compact, "FFmpeg log output defaults to Compact")
    config.ffmpegLogOutput = .detailed
    config.resumeLogFollowAtBottom = false
    try config.save(to: configURL)
    let script = folder.appendingPathComponent("custom-tool")
    try "#!/bin/sh\necho 'Frame 29 complete'\necho '[info] details'\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    for role in ["cm_analyze", "ffmpeg"] {
        let customRunner = ToolRunner(duration: nil, toolPaths: [role: script]) { _ in }
        let records = Mutex<[LogEvent]>([])
        _ = try customRunner.run(ToolCommand(script, ["-f", "20-39"]), job: "Test", stage: "Test") { event in
            records.withLock { $0.append(event) }
        }
        let raw = records.withLock { $0 }
        let detail = role == "cm_analyze" ? "Frame 29 complete" : "[info] details"
        try expect(raw.filter(FFmpegLogOutput.detailed.includes).contains { $0.message == detail }
                   && !raw.filter(FFmpegLogOutput.compact.includes).contains { $0.message == detail || role == "ffmpeg" && $0.level == .command },
                   "Detailed retains frame output and Compact recognizes custom executable names")
    }
    let custom = folder.appendingPathComponent("custom-injector")
    let input = folder.appendingPathComponent("test.hevc"), output = folder.appendingPathComponent("result.hevc")
    try Data(repeating: 0, count: 100).write(to: input)
    try """
    #!/bin/sh
    exec 4<"$4"
    dd bs=1 count=25 <&4 >/dev/null 2>/dev/null
    echo "Processing input video for frame order info..."
    sleep 0.2
    head -c 50 "$4" > "$3"
    echo "Rewriting file with interleaved RPU NALs..."
    sleep 0.2
    head -c 25 "$4" >> "$3"
    sleep 3
    """.write(to: custom, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: custom.path)
    let updates = Mutex<[StageProgress?]>([])
    let injection = ToolRunner(timeout: 10, duration: nil, toolPaths: ["dovi_tool": custom]) { value in
        updates.withLock { $0.append(value) }
    }
    _ = try injection.run(ToolCommand(custom, ["inject-rpu", "-o", output.path, input.path]), job: "Test", stage: "Inject")
    let phases = updates.withLock { $0 }
    try expect(phases.contains { $0?.phase == "1/2" && $0?.percent == 25 }
               && phases.contains { $0?.phase == "2/2" && $0?.percent == 50 } && phases.contains { $0?.phase == "2/2" && $0?.percent == 75 } && phases.last! == nil,
               "Custom injector reports both phases, estimates output growth and clears progress")
    let restoredConfig = try Configuration.load(from: configURL)
    try expect(restoredConfig.ffmpegLogOutput == .detailed, "The FFmpeg log mode persists in JSON")
    try expect(restoredConfig.pauseLogFollowOnScroll && !restoredConfig.resumeLogFollowAtBottom,
               "The two scroll-follow preferences can be saved independently")
    try #"{"ffmpeg_log_output":"compact"}"#.write(to: configURL, atomically: true, encoding: .utf8)
    let oldConfig = try Configuration.load(from: configURL)
    try expect(oldConfig.pauseLogFollowOnScroll && oldConfig.resumeLogFollowAtBottom,
               "Existing configurations default to pausing and resuming Follow on scroll")
    try #"{"ffmpeg_log_output":"invalid"}"#.write(to: configURL, atomically: true, encoding: .utf8)
    do { _ = try Configuration.load(from: configURL); throw DoviRemuxerError("Invalid FFmpeg log mode accepted") }
    catch { try expect(error.localizedDescription != "Invalid FFmpeg log mode accepted", "Invalid FFmpeg log modes are rejected") }

    let tools = try Tools(configuration: Configuration())
    let collected = Mutex<[LogEvent]>([])
    let sink: LogSink = { event in collected.withLock { $0.append(event) } }
    let runner = ToolRunner(timeout: 10)
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-hide_banner", "-loglevel", "level+info", "-stats", "-f", "lavfi", "-i", "color=size=16x16:rate=1", "-frames:v", "1", "-f", "null", "-"]), job: "Log check", stage: "FFmpeg", log: sink)
    let real = collected.withLock { $0 }, visible = real.filter(FFmpegLogOutput.compact.includes)
    try expect(real.contains { $0.level == .tool && $0.message.contains("Input #0") }, "Detailed retains actual FFmpeg input metadata")
    try expect(visible.contains { $0.message.contains("frame=") && $0.message.contains("time=") }
               && !visible.contains { $0.message.contains("Input #0") || $0.message.contains("Output #0") || $0.message.contains("Stream #") },
               "Actual FFmpeg stats remain visible while stream metadata is hidden")
    collected.withLock { $0.removeAll() }
    do {
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", folder.appendingPathComponent("missing.mkv").path, "-f", "null", "-"]), job: "Log check", stage: "FFmpeg", log: sink)
        throw DoviRemuxerError("Missing input accepted")
    } catch is ToolFailure { }
    try expect(collected.withLock { $0 }.filter(FFmpegLogOutput.compact.includes).contains { $0.level == .tool && $0.message.contains("No such file") }, "Actual untagged FFmpeg errors remain visible in Compact")
    print("✓ FFmpeg Compact/Detailed logs, real progress/errors, grouping, archives and persisted settings passed.")
}
