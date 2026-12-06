import Foundation
import Synchronization
import DoviRemuxerCore

func checkRPUCancellation(_ root: URL, tools: Tools, rpu: URL) throws {
    for editing in [false, true] {
        for timeout in [false, true] {
            let folder = root.appendingPathComponent("lock-\(editing)-\(timeout)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let holderInput = folder.appendingPathComponent("holder.bin"), waitingInput = folder.appendingPathComponent("waiting.bin")
            try FileManager.default.copyItem(at: rpu, to: holderInput)
            try FileManager.default.copyItem(at: rpu, to: waitingInput)
            let service = RPUService(tools: tools, temp: folder)
            @Sendable func operation(_ input: URL, _ runner: ToolRunner, _ log: @escaping LogSink) throws {
                if editing { _ = try service.edit(input, json: Data(#"{"scene_cuts":{"0-0":true}}"#.utf8), runner: runner, log: log) }
                else { _ = try service.exportMetadata(input, types: [.cuts], runner: runner, log: log) }
            }
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let holderFinished = DispatchSemaphore(value: 0), waitingStarted = DispatchSemaphore(value: 0), waitingFinished = DispatchSemaphore(value: 0)
            let held = Mutex(false), holderError = Mutex<String?>(nil), stopped = Mutex(false)
            let holderRunner = ToolRunner(timeout: 5)
            DispatchQueue.global().async {
                defer { holderFinished.signal() }
                do {
                    try operation(holderInput, holderRunner) { event in
                        guard event.level == .command, held.withLock({ value in
                            if value { return false }; value = true; return true
                        }) else { return }
                        entered.signal()
                        _ = release.wait(timeout: .now() + 5)
                    }
                } catch { holderError.withLock { $0 = error.localizedDescription } }
            }
            defer { release.signal() }
            try expect(entered.wait(timeout: .now() + 5) == .success, "A real RPU operation holds the shared workspace lock")
            let waitingRunner = ToolRunner(timeout: timeout ? 0.1 : nil)
            DispatchQueue.global().async {
                defer { waitingFinished.signal() }
                waitingStarted.signal()
                do { try operation(waitingInput, waitingRunner, { _ in }) }
                catch is CancellationError { stopped.withLock { $0 = !timeout } }
                catch let error as DoviRemuxerError { stopped.withLock { $0 = timeout && error.message == "Analysis timed out." } }
                catch {}
            }
            // Cancel while the unrelated operation still owns the lock, not after it has finished.
            try expect(waitingStarted.wait(timeout: .now() + 5) == .success, "The waiting RPU request has started before Stop")
            if !timeout { DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { waitingRunner.cancel() } }
            let timely = waitingFinished.wait(timeout: .now() + 1) == .success
            release.signal()
            let holderDone = holderFinished.wait(timeout: .now() + 10) == .success
            let waiterDone = timely || waitingFinished.wait(timeout: .now() + 10) == .success
            try expect(holderDone && waiterDone && holderError.withLock { $0 == nil }, "Both real RPU operations settle without leaking a held lock")
            try expect(stopped.withLock { $0 }, "Waiting RPU work reports the original cancellation or timeout")
            try expect(timely, "RPU \(editing ? "edit" : "export") \(timeout ? "timeout" : "cancellation") returns before unrelated work releases its lock")
        }
    }
    print("✓ RPU cancellation: waiting exports/edits honor Stop and deadlines before unrelated work finishes.")
}
