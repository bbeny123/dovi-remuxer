import Foundation
import DoviRemuxerCore
import Synchronization

func checkComparisonFreshness(root: URL, service: RPUService, original: URL, replacement: URL, runner: ToolRunner) throws {
    let data = try Data(contentsOf: replacement)
    for (name, originals, replaceBase) in [("extract", false, true), ("original-base", true, true), ("original-donor", true, false)] {
        let base = root.appendingPathComponent(name + "-base.bin"), donor = root.appendingPathComponent(name + "-donor.bin")
        try FileManager.default.copyItem(at: original, to: base)
        try FileManager.default.copyItem(at: original, to: donor)
        let changed = replaceBase ? base : donor, trigger = replaceBase ? donor : base
        let mutation = Mutex<Result<Void, Error>?>(nil)
        let log: LogSink = { event in
            guard event.level == .command, event.message.contains(trigger.path) else { return }
            mutation.withLock { result in
                if result == nil { result = Result { try data.write(to: changed, options: .atomic) } }
            }
        }
        var rejected = false
        do {
            if originals {
                _ = try service.originalComparison([base, donor], runner: runner, log: log)
            } else {
                _ = try service.compare([RPUComparisonInput(base), RPUComparisonInput(donor, shift: 0)],
                    sampleSeconds: 0.25, trimStart: 1, trimEnd: 1, runner: runner, log: log)
            }
        } catch let error as DoviRemuxerError {
            rejected = error.message == "RPU changed during comparison."
        }
        try mutation.withLock { result in
            try expect(result != nil, "Comparison fixture replaces a source while another source is being read")
            try result?.get()
        }
        try expect(rejected, "Whole comparison rejects replacement of an earlier or not-yet-read source (\(name))")
    }
}
