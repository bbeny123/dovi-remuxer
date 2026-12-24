import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkComparisonCancellation(context configured: RemuxModel, root: URL) async throws {
        let fixture = try RPUFixtures.file("profile8.bin")
        do {
            let directory = root.appendingPathComponent("single-comparison-cancellation")
            let (context, gate) = try gatedAuditContext(configured, tool: "dovi_tool", root: directory)
            defer { gate.release() }
            let source = directory.appendingPathComponent("Base.bin")
            try FileManager.default.copyItem(at: fixture, to: source)
            let info = InfoModel(configuration: context.configuration, comparison: true), queue = JobQueue()
            info.setInputs([source], session: context.session)
            info.comparisonTrim = 0
            info.refresh(context: context, queue: queue)
            try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
            info.cancel()
            try await waitUntil { !info.busy }
            try expect(info.comparisonItem(source) == nil, "Cancelled single-source preparation leaves no result")
            gate.release()
            info.processRPUs(context: context, queue: queue)
            info.refresh(context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.comparisonItem(source) != nil, "Process RPUs retries cancelled preparation of an available single source")
        }
        for inject in [false, true] {
            let directory = root.appendingPathComponent("comparison-cancellation-\(inject)")
            let (context, gate) = try gatedAuditContext(configured, tool: "dovi_tool", root: directory)
            defer { gate.release() }
            let files = ["A.bin", "B.bin", "C.bin"].map { directory.appendingPathComponent($0) }
            let service = configured.rpuServiceFor(configured.tools!, temp: configured.configuration.tempURL)
            let short = try service.sync(fixture, baseFrames: 12, shift: 0, runner: ToolRunner())
            for file in files { try FileManager.default.copyItem(at: short, to: file) }
            let info = InfoModel(configuration: context.configuration, comparison: true), queue = JobQueue()
            info.setInputs(Array(files.prefix(2)), session: context.session)
            info.comparisonTrim = 0
            info.setComparisonShift("0", source: files[1])
            if inject { info.comparisonInject.insert(files[1]); info.injectPreset = .custom; info.customInjectLevels = "1,2" }
            info.processRPUs(context: context, queue: queue)
            try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
            info.setInputs([files[2]], session: context.session)
            info.setComparisonShift("0", source: files[2])
            if inject { info.customInjectLevels = "2,1,1,5,6" }
            else { info.comparisonInject.insert(files[2]); info.injectPreset = .custom; info.customInjectLevels = "invalid" }
            context.configuration.comparisonAutoShiftFallback.toggle()
            queue.stopAll(); gate.release()
            try await waitUntil { !queue.hasWork }
            let commands = context.logs.filter { $0.level == .command }.count
            info.refresh(context: context, queue: queue)
            try expect(!info.busy && info.comparisonItem(files[1]) == nil && context.logs.filter { $0.level == .command }.count == commands,
                       "Adding another source or editing its shift cannot automatically restart the stopped original pair")
            info.originals = true
            info.refresh(context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.comparisonItem(files[1]) != nil, "A stopped processed pair never suppresses untouched RPU analysis")
            info.originals = false; info.customInjectLevels = "1,2"
            info.comparedSource = files[2]
            info.refresh(context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.comparisonItem(files[2]) != nil, "Stopping one pair does not suppress a different selected pair")
            info.comparedSource = files[1]
            if inject {
                info.prepareComparison(context: context, queue: queue)
                try await waitUntil { !info.busy }
                try expect(info.comparisonItem(files[1]) != nil, "Explicit processing retries a stopped pair")
            } else {
                try queue.resume(queue.jobs[0])
                try await waitUntil { !queue.hasWork }
                info.refresh(context: context, queue: queue)
                try await waitUntil { !info.busy }
                try expect(info.comparisonItem(files[1]) != nil, "Successful Resume clears the stopped recipe even after unrelated settings changed")
            }
        }
    }
}
