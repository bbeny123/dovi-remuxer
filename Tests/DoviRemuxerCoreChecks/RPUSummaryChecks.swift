import Foundation
import DoviRemuxerCore
import Synchronization

func checkL6Summaries() throws {
    func read(_ text: String) throws -> RPUL6 {
        try RPUL6(summary: RPUSummary(text: "Frames: 172627\nProfile: 8\n" + text))
    }
    let absent = try read("L5 offsets: top=0, bottom=0, left=0, right=0")
    try expect(absent.isEmpty && !absent.variable && !absent.hasZeroContentLight, "Summary without L6 has no invented values")
    let constant = try read("L6 metadata: Mastering display: 6.5535/65535 nits. MaxCLL: 1000 nits, MaxFALL: 400 nits")
    try expect(!constant.isEmpty && !constant.variable && !constant.hasZeroContentLight
               && constant.value == L6Metadata(minimum: 65535, maximum: 65535, cll: 1000, fall: 400),
               "Single-line summary preserves the full L6 mastering precision and range")
    let variable = try read("""
        L6 metadata
        Mastering display: 0.0000/1000 nits. MaxCLL: 0 nits, MaxFALL: 400 nits
        Mastering display: 0.0001/1000 nits. MaxCLL: 1500 nits, MaxFALL: 0 nits
        Mastering display: 0.0050/4000 nits. MaxCLL: 3000 nits, MaxFALL: 600 nits
        L5 offsets: top=280, bottom=280, left=0, right=0
        """)
    try expect(variable.variable && variable.hasZeroContentLight
               && variable.value == L6Metadata(minimum: 1, maximum: 1000, cll: 3000, fall: 600),
               "Distinct summary tuples retain zero detection, independent maxima and a coherent first mastering pair")
    for invalid in ["L6 metadata", "L6 metadata: incomplete",
                    "L6 metadata: Mastering display: 7.0000/1000 nits. MaxCLL: 1000 nits, MaxFALL: 400 nits",
                    "L6 metadata: Mastering display: 0.0001/65536 nits. MaxCLL: 1000 nits, MaxFALL: 400 nits"] {
        if case .success = Result(catching: { try read(invalid) }) {
            throw DoviRemuxerError("Malformed or out-of-range L6 summary accepted")
        }
    }
    print("✓ L6 summaries: missing/constant/variable metadata, zero detection, precision, coherent mastering and independent maxima.")
}

func checkRPUSummaryCache(_ root: URL, tools: Tools, rpu: URL) throws {
    try checkConcurrentRPUInfo(root, tools: tools, rpu: rpu)
    try checkRPUCancellation(root, tools: tools, rpu: rpu)
    let manager = FileManager.default, runner = ToolRunner(timeout: 20)
    let temp = root.appendingPathComponent("summary-temp"), input = root.appendingPathComponent("summary-input.bin")
    let service = RPUService(tools: tools, temp: temp)
    let full = try service.sync(rpu, baseFrames: 12, shift: 0, runner: runner)
    try manager.copyItem(at: full, to: input)
    let binary = URL(fileURLWithPath: CommandLine.arguments[0])
    func probe() throws -> String {
        String(decoding: try runner.run(ToolCommand(binary, ["--rpu-summary-probe", input.path, temp.path]),
            job: "summary", stage: "restart", capture: true), as: UTF8.self)
    }
    let cold = try probe()
    try expect(cold.contains("info -s") && cold.contains("Frames: 12"), "first summary parses real RPU")
    let folder = try AppDataStorage.directory(source: input, kind: "rpu-info")
    let cache = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first!
    let stamp = try FileStamp(cache)
    let warm = try probe()
    try expect(!warm.contains("info -s") && warm.contains("Frames: 12") && (try FileStamp(cache)) == stamp,
               "a fresh process reuses the saved summary without parsing RPU or rewriting JSON")
    try Data("{partial".utf8).write(to: cache)
    try expect(try probe().contains("info -s") && !probe().contains("info -s"), "corrupt summary is regenerated and then reused")
    var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: cache)) as! [String: Any]
    saved["key"] = "stale identity"
    try JSONSerialization.data(withJSONObject: saved).write(to: cache)
    try expect(try probe().contains("info -s"), "a mismatched summary identity is rejected")

    let changed = try service.sync(full, baseFrames: 7, shift: 0, runner: runner)
    try Data(contentsOf: changed).write(to: input, options: .atomic)
    let replaced = try probe()
    try expect(replaced.contains("info -s") && replaced.contains("Frames: 7"), "replacing an RPU invalidates the persisted summary")
    let events = Mutex<[LogEvent]>([])
    let log: LogSink = { event in events.withLock { $0.append(event) } }
    let result = try service.normalized(full, trimStart: 1, trimEnd: 1, runner: runner, log: log)
    try expect(events.withLock { $0.filter { $0.level == .command && $0.stage == LogStage.metadata && $0.message.contains(" info -s ") }.count } == 1,
               "editor output is parsed once for validation, without reparsing after publishing")
    events.withLock { $0.removeAll() }
    let fresh = RPUService(tools: tools, temp: temp)
    try expect(try fresh.summary(result, runner: runner, log: log).frames == 10
               && events.withLock { $0.isEmpty }, "published editor output retains its summary across services")
    let pair = [RPUComparisonInput(full), RPUComparisonInput(changed, shift: 0)]
    _ = try service.compare(pair, trimStart: 1, trimEnd: 1, runner: runner)
    events.withLock { $0.removeAll() }
    _ = try fresh.compare(pair, trimStart: 1, trimEnd: 1, runner: runner, log: log)
    try expect(events.withLock { !$0.contains { $0.level == .command } }, "warm comparison reuses every stage and summary without dovi_tool commands")
    let cancelled = ToolRunner(); cancelled.cancel()
    try checkComparisonFreshness(root: root, service: service, original: full, replacement: changed, runner: runner)
    do { _ = try fresh.summary(result, runner: cancelled); throw DoviRemuxerError("Cancelled summary accepted") }
    catch is CancellationError { }
    _ = try TemporaryStorage.clean(temp)
    try expect(manager.fileExists(atPath: folder.path) && manager.fileExists(atPath: input.path), "Working cleanup preserves independent App data summaries and external RPU")
    print("✓ RPU summaries persist across processes, validate identities, recover corrupt JSON and reuse editor/comparison outputs.")
}

private func checkConcurrentRPUInfo(_ root: URL, tools: Tools, rpu: URL) throws {
    for frame in [false, true] {
        let input = root.appendingPathComponent(frame ? "concurrent-frame.bin" : "concurrent-summary.bin")
        try FileManager.default.copyItem(at: rpu, to: input)
        let first = RPUService(tools: tools, temp: root.appendingPathComponent("first"))
        let second = RPUService(tools: tools, temp: root.appendingPathComponent("second"))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let firstDone = DispatchSemaphore(value: 0), secondDone = DispatchSemaphore(value: 0)
        let results = Mutex<[Result<String, Error>]>([]), calls = Mutex(0)
        let log: LogSink = { if $0.level == .command { calls.withLock { $0 += 1 } } }
        @Sendable func read(_ service: RPUService, gated: Bool) throws -> String {
            let capture: LogSink = { event in
                log(event)
                if gated, event.level == .command { entered.signal(); _ = release.wait(timeout: .now() + 5) }
            }
            let runner = ToolRunner(timeout: 10)
            return try frame ? service.frame(input, index: 0, runner: runner, log: capture)
                : service.summary(input, runner: runner, log: capture).text
        }
        DispatchQueue.global().async {
            let result = Result { try read(first, gated: true) }
            results.withLock { $0.append(result) }; firstDone.signal()
        }
        defer { release.signal() }
        try expect(entered.wait(timeout: .now() + 5) == .success, "The first real dovi_tool info query has started")
        DispatchQueue.global().async {
            let result = Result { try read(second, gated: false) }
            results.withLock { $0.append(result) }; secondDone.signal()
        }
        try expect(secondDone.wait(timeout: .now() + 0.15) == .timedOut,
                   "A second RPU service waits for the existing summary/frame read")
        release.signal()
        try expect(firstDone.wait(timeout: .now() + 10) == .success && secondDone.wait(timeout: .now() + 10) == .success,
                   "Concurrent RPU info consumers finish")
        let texts = try results.withLock { try $0.map { try $0.get() } }
        try expect(texts.count == 2 && texts[0] == texts[1] && calls.withLock { $0 == 1 },
                   "Separate RPU services and working directories share one real dovi_tool summary/frame command")
    }
    print("✓ Concurrent RPU info: one summary/frame command across services and working directories.")
}
