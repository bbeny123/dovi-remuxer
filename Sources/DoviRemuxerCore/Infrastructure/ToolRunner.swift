import Foundation
import Darwin

public struct ToolFailure: LocalizedError {
    public let command: ToolCommand
    public let exitCode: Int32
    public let stage: String
    public var errorDescription: String? {
        localized("\(command.executable.lastPathComponent) exited with code \(exitCode). See the log for stage \(stage).")
    }
}

public struct ToolCommand: Sendable {
    public let executable: URL
    public let arguments: [String]
    public let workingDirectory: URL?
    public var allowedExitCodes: Set<Int32> = [0]
    public init(_ executable: URL, _ arguments: [String], workingDirectory: URL? = nil, allowedExitCodes: Set<Int32> = [0]) {
        self.executable = executable; self.arguments = arguments
        self.workingDirectory = workingDirectory; self.allowedExitCodes = allowedExitCodes
    }
    public var shellDescription: String { format(executable: executable.path) }
    public var shortShellDescription: String { format(executable: executable.lastPathComponent) }
    func shellDescription(expandingArguments expansions: [String: String]) -> String {
        format(executable: executable.path, expansions: expansions)
    }
    private func format(executable: String, expansions: [String: String] = [:]) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
        func quoted(_ value: String) -> String {
            if !value.isEmpty && value.unicodeScalars.allSatisfy({ safe.contains($0) }) { return value }
            return "'" + value.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'"
        }
        let command = ([quoted(executable)] + arguments.map { expansions[$0] ?? quoted($0) }).joined(separator: " ")
        guard let workingDirectory else { return command }
        return "(cd \(quoted(workingDirectory.path)) && \(command))"
    }
}

// Process and cancellation are shared with the UI; all mutable state is locked.
public final class ToolRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [Process] = []
    private var cancelled = false
    private var timedOut = false
    private var timeoutWork: DispatchWorkItem?
    private var timeoutGeneration = 0
    private var stopWork: [DispatchWorkItem] = []
    private var waitingTasks: [UUID: @Sendable () -> Void] = [:]
    public init(timeout: TimeInterval? = nil) {
        if let timeout { scheduleTimeout(timeout) }
    }
    /// Renew the budget for the next operation without clearing Stop or a previous timeout.
    public func renewTimeout(_ timeout: TimeInterval) throws {
        scheduleTimeout(timeout)
        try checkCancellation()
    }
    /// Waiting on shared work has no deadline; the worker owns its per-operation budget.
    public func clearTimeout() throws {
        lock.withLock {
            timeoutWork?.cancel(); timeoutWork = nil
            timeoutGeneration &+= 1
        }
        try checkCancellation()
    }
    private func scheduleTimeout(_ timeout: TimeInterval) {
        lock.withLock {
            guard !cancelled else { return }
            timeoutWork?.cancel()
            timeoutGeneration &+= 1
            let generation = timeoutGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let (current, waiters) = self.lock.withLock {
                    guard generation == self.timeoutGeneration else { return ([Process](), [@Sendable () -> Void]()) }
                    self.timedOut = true
                    return self.stopRunningWork()
                }
                for cancel in waiters { cancel() }
                for process in current { Self.signalGroup(process, SIGKILL) }
            }
            timeoutWork = work
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, timeout), execute: work)
        }
    }
    deinit { timeoutWork?.cancel(); stopWork.forEach { $0.cancel() } }
    private static func signalGroup(_ process: Process, _ number: Int32) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        // The helper may be killed immediately before it has created the group.
        if kill(-pid, number) != 0, process.isRunning { kill(pid, number) }
    }
    public func cancel() {
        let (current, waiters) = lock.withLock { stopRunningWork() }
        for cancel in waiters { cancel() }
        for p in current { Self.signalGroup(p, SIGINT) }
        for (delay, number) in [(1.0, SIGTERM), (3.0, SIGKILL)] {
            let work = DispatchWorkItem { for p in current { Self.signalGroup(p, number) } }
            let schedule = lock.withLock {
                guard !processes.isEmpty, processes.first === current.first else { return false }
                stopWork.append(work); return true
            }
            if schedule { DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: work) }
        }
    }
    // Called with the lock held. Cancel tasks after releasing it.
    private func stopRunningWork() -> ([Process], [@Sendable () -> Void]) {
        cancelled = true
        let waiters = Array(waitingTasks.values)
        waitingTasks.removeAll()
        return (processes, waiters)
    }

    /// Cancel this consumer's wait without taking ownership of the shared producer.
    package func waitFor<Value: Sendable>(_ task: Task<Value, Error>) async throws -> Value {
        let id = UUID()
        let registered = lock.withLock {
            guard !cancelled else { return false }
            waitingTasks[id] = { task.cancel() }
            return true
        }
        if !registered { task.cancel() }
        defer { _ = lock.withLock { waitingTasks.removeValue(forKey: id) } }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: { task.cancel() }
        try checkCancellation()
        try Task.checkCancellation()
        return try result.get()
    }

    public func checkCancellation() throws {
        let state = lock.withLock { (cancelled, timedOut) }
        if state.1 { throw DoviRemuxerError(localized("Analysis timed out.")) }
        if state.0 { throw CancellationError() }
    }
    public func run(_ command: ToolCommand, job: String, stage: String, source: URL? = nil, capture: Bool = false,
                    log: @escaping LogSink = { _ in }) throws -> Data {
        try pipeline([command], job: job, stage: stage, source: source, capture: capture, log: log)
    }

    public func pipeline(_ commands: [ToolCommand], job: String, stage: String, source: URL? = nil, capture: Bool = false,
                         log: @escaping LogSink = { _ in }) throws -> Data {
        try checkCancellation()
        guard !commands.isEmpty else { throw DoviRemuxerError(localized("Empty command set.")) }
        let helper = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("dovi_remuxer_process")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw DoviRemuxerError(localized("dovi_remuxer_process helper is missing. Build the application with Tools/build.sh.")) }
        let children = commands.map { _ in Process() }
        let links = (0..<max(0, children.count - 1)).map { _ in Pipe() }
        let output = Pipe()
        let errors = children.map { _ in Pipe() }
        let captureBuffer = ProcessCapture()
        let readers = DispatchGroup()
        // Finder may provide no UTF-8 locale; MediaInfo would then emit non-UTF-8 JSON.
        let environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "en_US.UTF-8"]) { _, utf8 in utf8 }
        for (i, p) in children.enumerated() {
            p.executableURL = helper; p.arguments = [commands[i].executable.path] + commands[i].arguments
            p.currentDirectoryURL = commands[i].workingDirectory
            p.environment = environment
            p.standardInput = i == 0 ? FileHandle.nullDevice : links[i - 1].fileHandleForReading
            p.standardOutput = i == children.count - 1 ? output.fileHandleForWriting : links[i].fileHandleForWriting
            p.standardError = errors[i].fileHandleForWriting
        }
        lock.withLock { processes = children }
        defer {
            let stopping = lock.withLock {
                processes = []; stopWork.forEach { $0.cancel() }; stopWork = []
                return cancelled
            }
            if stopping { for process in children { Self.signalGroup(process, SIGKILL) } }
        }
        func read(_ handle: FileHandle, tool: String, collect: Bool) {
            readers.enter()
            DispatchQueue.global().async {
                defer { readers.leave() }
                var pending = Data()
                var buffer = [UInt8](repeating: 0, count: 65536)
                // FileHandle.read(upToCount:) can wait for a full buffer on a pipe.
                // POSIX read returns the available bytes so short progress lines arrive immediately.
                while true {
                    let count = Darwin.read(handle.fileDescriptor, &buffer, 65536)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { break }
                    let data = Data(buffer.prefix(count))
                    if collect { captureBuffer.append(data); continue }
                    pending.append(data)
                    while let newline = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                        let line = String(decoding: pending[..<newline], as: UTF8.self)
                        pending.removeSubrange(...newline)
                        if !line.isEmpty { log(LogEvent(job: job, stage: stage, source: source, level: .tool, message: line, tool: tool)) }
                    }
                    if pending.count > 65536 {
                        log(LogEvent(job: job, stage: stage, source: source, level: .tool, message: String(decoding: pending, as: UTF8.self), tool: tool))
                        pending.removeAll(keepingCapacity: true)
                    }
                }
                if !pending.isEmpty { log(LogEvent(job: job, stage: stage, source: source, level: .tool, message: String(decoding: pending, as: UTF8.self), tool: tool)) }
            }
        }
        read(output.fileHandleForReading, tool: commands.last!.executable.lastPathComponent, collect: capture)
        for (i, pipe) in errors.enumerated() { read(pipe.fileHandleForReading, tool: commands[i].executable.lastPathComponent, collect: false) }
        func closeParentPipeHandles() {
            output.fileHandleForWriting.closeFile()
            for pipe in errors { pipe.fileHandleForWriting.closeFile() }
            for pipe in links {
                pipe.fileHandleForReading.closeFile()
                pipe.fileHandleForWriting.closeFile()
            }
        }
        do {
            try checkCancellation()
            log(LogEvent(job: job, stage: stage, source: source, level: .command,
                         message: "$ " + commands.map(\.shellDescription).joined(separator: " | "),
                         tool: commands.map { $0.executable.lastPathComponent }.joined(separator: " | "),
                         displayMessage: "$ " + commands.map(\.shortShellDescription).joined(separator: " | ")))
            for p in children.reversed() { try checkCancellation(); try p.run(); try checkCancellation() }
        } catch {
            for p in children { Self.signalGroup(p, SIGKILL) }
            closeParentPipeHandles()
            for p in children where p.isRunning { p.waitUntilExit() }
            readers.wait()
            throw error
        }
        closeParentPipeHandles()
        for p in children { p.waitUntilExit() }
        readers.wait()
        try checkCancellation()
        for (i, p) in children.enumerated() {
            guard commands[i].allowedExitCodes.contains(p.terminationStatus) else {
                throw ToolFailure(command: commands[i], exitCode: p.terminationStatus, stage: stage)
            }
            if p.terminationStatus == 1 && commands[i].executable.lastPathComponent == "mkvmerge" {
                log(LogEvent(job: job, stage: stage, source: source, level: .warning, message: localized("Tool completed the stage with warnings.")))
            }
        }
        return try captureBuffer.result()
    }
}

private final class ProcessCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var overflow = false
    func append(_ chunk: Data) {
        lock.withLock {
            if data.count + chunk.count <= 16 * 1024 * 1024 { data.append(chunk) }
            else { overflow = true }
        }
    }
    func result() throws -> Data {
        try lock.withLock {
            if overflow { throw DoviRemuxerError(localized("Tool response exceeds the 16 MB metadata limit.")) }
            return data
        }
    }
}
