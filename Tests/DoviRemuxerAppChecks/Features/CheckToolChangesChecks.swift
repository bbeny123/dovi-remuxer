import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkCheckToolChanges(context configured: RemuxModel, root: URL) async throws {
        guard let probe = configured.tools?.paths["ffprobe"] else { throw DoviRemuxerError("Check tool tests require ffprobe") }
        let fm = FileManager.default, directory = root.appendingPathComponent("check-tool-changes")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("config.json"), broken = directory.appendingPathComponent("failed-ffprobe")
        let version = ToolCommand(probe, ["-version"]).shellDescription
        try """
        #!/bin/sh
        if [ "$1" = "-version" ]; then
            exec \(version)
        fi
        printf '%s\\n' 'Probe failed by fixture' >&2
        exit 2
        """.write(to: broken, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: broken.path)
        let previous = ProcessInfo.processInfo.environment["DOVI_REMUXER_CONFIG"]
        setenv("DOVI_REMUXER_CONFIG", file.path, 1)
        defer { if let previous { setenv("DOVI_REMUXER_CONFIG", previous, 1) } else { unsetenv("DOVI_REMUXER_CONFIG") } }
        var configuration = configured.configuration
        configuration.tools["ffprobe"] = broken.path
        try configuration.save(to: file)
        let context = await readyModel(), check = CheckModel()
        let source = root.appendingPathComponent("A.2024.mkv")
        check.refresh([source], context: context)
        try await waitUntil { !check.busy }
        guard case .failure = check.outcomes[source] else { throw DoviRemuxerError("A failing probe must produce a stored Check failure") }
        try fm.removeItem(at: broken)
        try fm.createSymbolicLink(at: broken, withDestinationURL: probe)
        await context.saveSettings()
        try expect(context.settingsError == nil, "Repairing an executable in place reloads the same configured paths")
        check.refresh([source], context: context)
        try await waitUntil { !check.busy }
        guard case .report = check.outcomes[source] else { throw DoviRemuxerError("Reloading the same tool path must retire a stored Check failure") }
        context.configuration.tools["ffprobe"] = probe.path
        await context.saveSettings()
        try expect(context.settingsError == nil, "Repairing the probe path saves usable settings")
        check.refresh([source], context: context)
        try await waitUntil { !check.busy }
        guard case .report = check.outcomes[source] else { throw DoviRemuxerError("Repairing tools must replace the old Check failure") }

        let tools = context.tools
        context.tools = nil
        check.refresh([source], context: context)
        try expect(!check.busy && check.outcomes.isEmpty, "Unavailable tools retire outcomes without starting work")
        context.tools = tools
        check.refresh([source], context: context)
        try await waitUntil { !check.busy }
        guard case .report = check.outcomes[source] else { throw DoviRemuxerError("Restoring identical tool paths must allow the retired report to be checked again") }

        for (samePaths, cancelled) in [(false, false), (false, true), (true, false), (true, true)] {
            let folder = directory.appendingPathComponent("in-flight-\(samePaths)-\(cancelled)")
            let (gated, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: folder)
            defer { gate.release() }
            let input = folder.appendingPathComponent("Movie.mkv")
            try fm.copyItem(at: source, to: input)
            let checking = CheckModel()
            checking.refresh([input], context: gated)
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            if samePaths {
                try fm.removeItem(at: gate.wrapper)
                try fm.createSymbolicLink(at: gate.wrapper, withDestinationURL: probe)
            } else {
                gated.configuration.tools["ffprobe"] = probe.path
            }
            await gated.saveSettings()
            try expect(gated.error == nil, "An in-flight tool path repair reloads usable tools")
            checking.refresh([input], context: gated, automatic: false)
            if cancelled { checking.cancel() }
            gate.release()
            try await waitUntil { !checking.busy }
            try expect(checking.outcomes.isEmpty, "Old-tool results cannot publish after tools reload during Check")
            checking.refresh([input], context: gated)
            if cancelled {
                try expect(!checking.checkingRPU(input) && !checking.queuedRPUCheck(input),
                           "A tools change after cancellation only restores cached checks, without requesting full RPU work")
            }
            try await waitUntil { !checking.busy }
            guard case .report = checking.outcomes[input] else { throw DoviRemuxerError("Current tools can check again after a discarded or explicitly retried read") }
        }
    }
}
