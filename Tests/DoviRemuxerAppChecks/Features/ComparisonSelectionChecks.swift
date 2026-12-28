import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkComparisonOriginalSelection(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        let fixture = try RPUFixtures.file("profile8.bin")
        let service = configured.rpuServiceFor(configured.tools!, temp: configured.configuration.tempURL)
        let metadata = try await Task.detached {
            try service.sync(fixture, baseFrames: 25, shift: 0, runner: ToolRunner(timeout: 30))
        }.value
        func setup(_ context: RemuxModel, _ directory: URL, original: Bool = false) throws -> (InfoModel, [URL], URL) {
            let output = directory.appendingPathComponent("output")
            try fm.createDirectory(at: output, withIntermediateDirectories: true)
            context.directories.info.outputPath = output.path
            context.directories.info.workingPath = directory.appendingPathComponent("working").path
            context.configuration.findRPUAtSource = true; context.configuration.findRPUInOutput = true
            let sources = (original ? ["A.hevc", "B.hevc", "C.hevc"] : ["A.hevc", "B.hevc"]).map { directory.appendingPathComponent($0) }
            for source in sources {
                try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: source)
                try fm.copyItem(at: metadata, to: directory.appendingPathComponent(try TemporaryStorage.originalName(source)))
            }
            let info = InfoModel(configuration: context.configuration, comparison: true)
            info.setInputs(sources, session: context.session)
            info.tab = .information; info.comparisonTrim = 0; info.frameIndex = 0; info.originals = original
            info.setComparisonShift("0", source: sources[1])
            return (info, sources, output)
        }
        func refresh(_ info: InfoModel, _ context: RemuxModel, _ queue: JobQueue) async throws {
            info.refresh(context: context, queue: queue); try await waitUntil { !info.busy }
            info.refresh(context: context, queue: queue); try await waitUntil { !info.busy }
        }
        try await concurrently([false, true]) { originals in
            let context = modelCopy(configured), queue = JobQueue()
            let (info, sources, output) = try setup(context, root.appendingPathComponent("comparison-selection-\(originals)"), original: originals)
            try await refresh(info, context, queue)
            let initial = info.comparisonItem(sources[0])?.original
            try expect(initial?.deletingLastPathComponent().path == sources[0].deletingLastPathComponent().path && info.frameReports.count == 2,
                       "Comparison initially selects source-side Original RPU")
            info.tab = .levels
            if originals {
                let third = sources[2]
                let rpu = third.deletingLastPathComponent().appendingPathComponent(try TemporaryStorage.originalName(third))
                do {
                    let lock = try TaskWorkspace(input: rpu, kind: "levels", root: context.directories.info.workingDirectory,
                                                 runner: ToolRunner(timeout: 30), log: { _ in })
                    defer { withExtendedLifetime(lock) {} }
                    try await refresh(info, context, queue)
                    try expect(Set(info.levelExports.keys) == Set(sources.prefix(2)) && info.levelErrors[third] != nil && info.error == nil,
                               "A locked third export leaves the active pair available and marks only the failed source")
                }
                info.perform(.levels, context: context, queue: queue)
                try await waitUntil { !info.busy }
                try expect(info.levelErrors.isEmpty, "Retry after unlock clears the source error")
            } else {
                try await refresh(info, context, queue)
            }
            try expect(info.levelExports.count == sources.count && info.levelExports.values.allSatisfy { $0.count == 8 },
                       "Levels reads the processed pair and all available originals, including unselected sources")
            info.tab = .information
            try await refresh(info, context, queue)
            let preferred = output.appendingPathComponent(try TemporaryStorage.originalName(sources[0]))
            try fm.copyItem(at: metadata, to: preferred)
            info.perform(.frame, context: context, queue: queue)
            try expect(info.frameReports.isEmpty, "An explicit frame read cannot retain the preview from an obsolete RPU selection")
            try await waitUntil { !info.busy }
            try await refresh(info, context, queue)
            try expect(info.comparisonItem(sources[0])?.original.path == preferred.path && info.frameReports.count == 2,
                       "A higher-priority RPU replaces a still-existing original and refreshes the dependent preview")
            context.configuration.findRPUInOutput = false
            try await refresh(info, context, queue)
            try expect(info.comparisonItem(sources[0])?.original == initial && info.frameReports.count == 2,
                       "Disabling a search location retires a still-existing comparison original")
            let other = output.appendingPathComponent("other")
            try fm.createDirectory(at: other, withIntermediateDirectories: true)
            let movedSelection = other.appendingPathComponent(preferred.lastPathComponent)
            try fm.copyItem(at: metadata, to: movedSelection)
            context.configuration.findRPUInOutput = true
            context.directories.info.outputPath = other.path
            try await refresh(info, context, queue)
            try expect(info.comparisonItem(sources[0])?.original.path == movedSelection.path && info.frameReports.count == 2,
                       "Changing the output directory selects its RPU without deleting the old files")
        }
        try await concurrently(["selection", "tools"]) { scenario in
            let directory = root.appendingPathComponent("comparison-queued-\(scenario)")
            let (context, gate) = try gatedModel(configured, tool: "dovi_tool", root: directory)
            defer { gate.release() }
            let (info, sources, output) = try setup(context, directory)
            let queue = JobQueue()
            info.processRPUs(context: context, queue: queue)
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            if scenario == "selection" {
                try fm.copyItem(at: metadata, to: output.appendingPathComponent(try TemporaryStorage.originalName(sources[0])))
            } else { context.tools = try Tools(configuration: context.configuration) }
            gate.release()
            try await waitUntil { !queue.hasWork }
            try expect(info.comparison.isEmpty && info.frameReports.isEmpty,
                       "A queued result from an obsolete \(scenario) cannot publish its comparison or preview")
            try await refresh(info, context, queue)
            try expect(info.comparison.count == 2 && info.frameReports.count == 2 && info.error == nil,
                       "The current comparison recovers after a queued \(scenario) change")
        }
    }

    @MainActor static func checkComparisonShiftRestoration(root: URL) throws {
        let a = root.appendingPathComponent("A.2024.mkv"), b = root.appendingPathComponent("B.2023.mp4")
        let info = InfoModel(comparison: true), session = info.localSession
        session.rememberShift(7, a: a, b: b)
        info.setInputs([a, b], session: session)
        info.setComparisonBase(b); info.setComparisonBase(a)
        try expect(info.comparisonShifts[b] == nil, "Returning to a comparison Base preserves Auto for calculated timing")
        info.setComparisonShift("9", source: b)
        info.setComparisonBase(b); info.setComparisonBase(a)
        try expect(info.comparisonShifts[b] == "9", "Returning to a comparison Base restores an explicit manual shift")
    }
}
