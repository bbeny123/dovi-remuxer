import Foundation
import DoviRemuxerCore

func checkToolDeadlines() throws {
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

    let expired = ToolRunner(timeout: 5), start = Date()
    try expired.renewTimeout(0.15)
    do { try sleep("5", runner: expired); throw DoviRemuxerError("Renewed deadline did not stop the process") }
    catch let error as DoviRemuxerError {
        try expect(error.message == "Analysis timed out." && Date().timeIntervalSince(start) < 3, "The current renewed deadline still terminates real work")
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
