import Foundation
import DoviRemuxerCore

/// The tool must not outlive a crashed app, and its guard must not outlive the tool.
private func checkToolLifetime() throws {
    let helper = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("dovi_remuxer_process")
    func start(_ seconds: String) throws -> (app: Process, tool: pid_t) {
        let app = Process(), output = Pipe()
        app.executableURL = URL(fileURLWithPath: "/bin/sh")
        app.arguments = ["-c", #""$1" /bin/sleep "$2" & echo $!; wait"#, "sh", helper.path, seconds]
        app.standardOutput = output
        try app.run()
        guard let line = String(data: output.fileHandleForReading.availableData, encoding: .utf8),
              let tool = pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw DoviRemuxerError("Missing tool process") }
        return (app, tool)
    }
    func groupEnds(_ tool: pid_t) -> Bool {
        for _ in 0..<100 { if kill(-tool, 0) != 0 { return true }; usleep(20_000) }
        return false
    }
    let crashed = try start("30")
    usleep(300_000)
    try expect(kill(-crashed.tool, 0) == 0, "The tool runs while its app is alive")
    kill(crashed.app.processIdentifier, SIGKILL)
    let ended = groupEnds(crashed.tool)
    if !ended { kill(-crashed.tool, SIGKILL) }
    try expect(ended, "A killed app takes its running tool with it")
    let finished = try start("0.2")
    finished.app.waitUntilExit()
    try expect(finished.app.terminationStatus == 0 && groupEnds(finished.tool), "Nothing stays behind after a tool ends normally")
}

private func checkSlowFFmpeg() throws {
    let tool = FileManager.default.temporaryDirectory.appendingPathComponent("slow-ffmpeg-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tool) }
    try "#!/bin/sh\nexec /bin/sleep 20\n".write(to: tool, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
    var config = Configuration(); config.tools["ffmpeg"] = tool.path
    do { try Tools(configuration: config).validateFFmpegTools(); throw DoviRemuxerError("A stalled FFmpeg was accepted") }
    catch let error as DoviRemuxerError {
        try expect(error.message == "FFmpeg did not respond in time.", "A stalled FFmpeg is not reported as a wrong version: \(error.message)")
    }
}

private func checkStubbornTool() throws {
    let runner = ToolRunner(timeout: 20), start = Date()
    do {
        _ = try runner.run(ToolCommand(URL(fileURLWithPath: "/bin/sh"), ["-c", "trap '' INT TERM; echo ready; while :; do /bin/sleep 0.1; done"]),
                           job: "Stubborn tool", stage: "Wait") { event in
            if event.level == .tool, event.message == "ready" { runner.cancel() }
        }
        throw DoviRemuxerError("A tool that ignores Stop ended by itself")
    } catch is CancellationError {}
    try expect(Date().timeIntervalSince(start) < 10, "Stop kills a tool that ignores the first signals")
}

func checkToolDeadlines() throws {
    try checkToolLifetime()
    try checkStubbornTool()
    try checkSlowFFmpeg()
    do {
        _ = try ToolRunner(timeout: 5).pipeline([ToolCommand(URL(fileURLWithPath: "/usr/bin/yes"), []), ToolCommand(URL(fileURLWithPath: "/usr/bin/false"), [])],
                                                job: "Failure check", stage: "Pipe")
        throw DoviRemuxerError("A failed pipeline was accepted")
    } catch let error as ToolFailure {
        try expect(error.localizedDescription.contains("yes (13), false (1)"), "A pipeline error names every failed tool")
    }
    let shell = URL(fileURLWithPath: "/bin/sh")
    do {
        _ = try ToolRunner(timeout: 5).pipeline([
            ToolCommand(shell, ["-c", "echo 'Error writing: Broken pipe' >&2; echo '[out#0/hevc @ 0x1] Error muxing a packet' >&2; exit 1"]),
            ToolCommand(URL(fileURLWithPath: "/bin/bash"), ["-c", "echo '[out#0 @ 0x1] Error muxing: No space left on device' >&2; echo 'Error closing file' >&2; exit 1"])
        ], job: "Failure check", stage: "Pipe")
        throw DoviRemuxerError("A failed pipeline was accepted")
    } catch let error as ToolFailure {
        try expect(error.localizedDescription.hasSuffix(". Error muxing: No space left on device"),
                   "A tool error ends with its cause, not with the broken pipe that follows: \(error.localizedDescription)")
    }
    let release = FileManager.default.temporaryDirectory.appendingPathComponent("live-output-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: release) }
    _ = try ToolRunner(timeout: 5).run(ToolCommand(URL(fileURLWithPath: "/bin/sh"), ["-c",
        #"printf 'live output\n'; while [ ! -e "$1" ]; do /bin/sleep 0.02; done"#, "live-output", release.path]),
        job: "Live output check", stage: "Wait") { event in
        if event.level == .tool, event.message == "live output" { try? Data().write(to: release) }
    }
    func sleep(_ seconds: String, runner: ToolRunner) throws {
        _ = try runner.run(ToolCommand(URL(fileURLWithPath: "/bin/sleep"), [seconds]), job: "Deadline check", stage: "Wait")
    }
    let healthy = ToolRunner()
    try healthy.renewTimeout(0.5)
    try sleep("0.1", runner: healthy)
    try healthy.renewTimeout(1.5)
    try sleep("0.6", runner: healthy)
    try healthy.checkCancellation()

    try healthy.renewTimeout(0.1)
    try healthy.clearTimeout()
    try sleep("0.2", runner: healthy)
    try healthy.checkCancellation()

    do {
        try healthy.withChildRunner(timeout: 0.15) { try sleep("5", runner: $0) }
        throw DoviRemuxerError("Child deadline did not stop the process")
    } catch let error as DoviRemuxerError {
        try expect(error.message == "Analysis timed out.", "Only the slow item times out")
    }
    try healthy.withChildRunner(timeout: 2) { try sleep("0.1", runner: $0) }
    do {
        try healthy.withChildRunner(timeout: 2) { child in
            healthy.cancel()
            try child.checkCancellation()
            throw DoviRemuxerError("Stop did not reach the active item")
        }
    } catch is CancellationError {}

    let start = Date()
    do {
        // The shell leaves a grandchild that holds the pipe open.
        _ = try ToolRunner(timeout: 0.15).pipeline([
            ToolCommand(URL(fileURLWithPath: "/bin/sh"), ["-c", "sleep 10 & wait"]), ToolCommand(URL(fileURLWithPath: "/bin/cat"), [])
        ], job: "Deadline check", stage: "Pipe", capture: true)
        throw DoviRemuxerError("A stalled pipeline was accepted")
    } catch let error as DoviRemuxerError {
        try expect(error.message == "Analysis timed out.", "The deadline ends a whole pipeline: \(error.message)")
    }
    let expired = ToolRunner(timeout: 5)
    try expired.renewTimeout(0.15)
    do { try sleep("5", runner: expired); throw DoviRemuxerError("Renewed deadline did not stop the process") }
    catch let error as DoviRemuxerError {
        try expect(error.message == "Analysis timed out." && Date().timeIntervalSince(start) < 4, "The current renewed deadline still terminates real work")
    }
    do { try expired.renewTimeout(5); throw DoviRemuxerError("Renewal cleared an expired deadline") }
    catch let error as DoviRemuxerError {
        try expect(error.message == "Analysis timed out.", "A previous timeout remains terminal after renewal")
    }
    do { try expired.clearTimeout(); throw DoviRemuxerError("Clearing the timer revived an expired operation") }
    catch let error as DoviRemuxerError {
        try expect(error.message == "Analysis timed out.", "Clearing a deadline preserves an existing timeout")
    }
    let cancelled = ToolRunner()
    cancelled.cancel()
    do { try cancelled.clearTimeout(); throw DoviRemuxerError("Clearing the timer revived a cancelled operation") }
    catch is CancellationError {}
    do { try cancelled.renewTimeout(5); throw DoviRemuxerError("Renewal cleared Stop") }
    catch is CancellationError {}
    do { try sleep("5", runner: cancelled); throw DoviRemuxerError("A cancelled runner started new work") }
    catch is CancellationError {}

    let starting = ToolRunner(timeout: 5)
    let startup = Date()
    do {
        _ = try starting.pipeline([
            ToolCommand(URL(fileURLWithPath: "/bin/sleep"), ["5"]),
            ToolCommand(URL(fileURLWithPath: "/usr/bin/wc"), ["-c"])
        ], job: "Startup cancellation", stage: "Wait", capture: true) { event in
            if event.level == .command { starting.cancel() }
        }
        throw DoviRemuxerError("A pipeline ignored Stop during startup")
    } catch is CancellationError {}
    try expect(Date().timeIntervalSince(startup) < 3, "Stop during pipeline startup closes pipes and finishes its readers promptly")
    print("✓ Tool deadlines renew per operation; old deadlines cannot kill later work or clear Stop/timeout.")
}
