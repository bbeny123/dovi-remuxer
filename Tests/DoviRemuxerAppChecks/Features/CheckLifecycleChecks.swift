import Foundation
import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkCheckLifecycle(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        let fixture = try RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin")
        for change in ["cancel", "disable-all", "change-rule"] {
            let directory = root.appendingPathComponent("check-lifecycle-" + change)
            let (context, gate) = try gatedAuditContext(configured, tool: "dovi_tool", root: directory)
            defer { gate.release() }
            let complete = directory.appendingPathComponent("Complete.mkv")
            try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: complete)
            let check = CheckModel()
            check.perform([complete], context: context)
            try await waitUntil { !check.busy }
            let inputs = ["Active.bin", "Queued.bin"].map { directory.appendingPathComponent($0) }
            for source in inputs { try fm.copyItem(at: fixture, to: source) }
            check.perform(inputs, context: context)
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            if change == "cancel" {
                check.cancel()
                try await waitUntil { !check.busy }
                check.selected = inputs[1]
                check.refresh([complete] + inputs, context: context)
                try expect(!check.busy && check.outcomes.count == 3 && check.outcomes[complete] != nil
                           && inputs.allSatisfy { check.needsRPUCheck($0) && !check.queuedRPUCheck($0) },
                           "Cancel preserves completed reports and restores cached reports without reviving full checks")
                // A later import must still be checked automatically.
                let added = directory.appendingPathComponent("Added.mkv")
                try fm.copyItem(at: complete, to: added)
                check.refresh([complete] + inputs + [added], context: context)
                try await waitUntil { !check.busy && check.outcomes[added] != nil }
                try expect(inputs.allSatisfy { check.needsRPUCheck($0) }, "New inputs do not revive cancelled full RPU checks")
            } else {
                if change == "disable-all" { context.configuration.check.disabled = CheckRule.allCases }
                else { context.configuration.check.setEnabled(.firstCut, false) }
                check.refresh([complete] + inputs, context: context)
                if change == "disable-all" {
                    try await waitUntil { !check.busy }
                    check.refresh([complete] + inputs, context: context)
                    try expect(check.outcomes.isEmpty && !check.busy, "Disabling all rules stops Check without publishing stale results or starting work")
                    context.configuration.check.disabled = [.firstCut]
                    check.refresh([complete] + inputs, context: context)
                }
            }
            gate.release()
            try await waitUntil { !check.busy }
            if change != "change-rule" { check.perform(inputs, context: context) }
            try await waitUntil { !check.busy && inputs.allSatisfy { check.outcomes[$0] != nil } }
            for source in inputs {
                guard case .report(let report) = check.outcomes[source] else { throw DoviRemuxerError("Missing current report") }
                try expect(report.options == context.configuration.check && !report.rpuUnchecked,
                           "Explicit retry and live rule changes complete full checks with current settings")
                if change != "cancel" {
                    try expect(report.findings.first { $0.rule == .firstCut }?.status == .skipped,
                               "A rule disabled during work cannot publish an earlier result")
                }
            }
        }
        try await checkShutdown(context: configured, root: root, fixture: fixture)
        try await checkExtractionCancellation(context: configured, root: root)
        try await checkDisabledSections(context: configured, source: root.appendingPathComponent("A.2024.mkv"))
    }

    @MainActor private static func checkShutdown(context configured: RemuxModel, root: URL, fixture: URL) async throws {
        let directory = root.appendingPathComponent("check-shutdown")
        let (context, gate) = try gatedAuditContext(configured, tool: "dovi_tool", root: directory)
        defer { gate.release() }
        let active = directory.appendingPathComponent("Active.bin"), queued = directory.appendingPathComponent("Queued.bin")
        for source in [active, queued] { try FileManager.default.copyItem(at: fixture, to: source) }
        let check = CheckModel()
        check.perform([active, queued], context: context)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        try expect(check.checkingRPU(active) && check.queuedRPUCheck(queued), "Shutdown starts with active and pending checks")

        context.beginShutdown()
        try await waitUntil { !check.busy && context.lightRunners.isEmpty }
        check.refresh([active, queued], context: context)
        try expect(!check.busy && !check.queuedRPUCheck(queued) && check.outcomes.isEmpty,
                   "Shutdown drains active Check work and prevents queued or automatic checks from starting")
    }

    @MainActor private static func checkExtractionCancellation(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        for disable in [false, true] {
            let directory = root.appendingPathComponent("check-extraction-cancel-\(disable)")
            let (context, gate) = try gatedAuditContext(configured, tool: "dovi_tool", root: directory)
            defer { gate.release() }
            let source = directory.appendingPathComponent("Movie.hevc")
            try fm.copyItem(at: root.appendingPathComponent("replacement.HEVC"), to: source)
            let check = CheckModel(), queue = JobQueue()
            context.session.add([source])
            check.reconcile(context.session.infoInputs)
            check.extractRPU([source], context: context, queue: queue)
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            if disable {
                context.configuration.check.disabled = CheckRule.allCases
                check.refresh([source], context: context)
                context.configuration.check.disabled = []
            } else { check.cancel() }
            gate.release()
            try await waitUntil { queue.jobs.allSatisfy { $0.status == .done } }
            try expect(!check.busy && check.outcomes.isEmpty,
                       "Finishing an earlier extraction cannot revive full checks cancelled explicitly or by disabling Check")
        }
        let context = auditContext(configured), check = CheckModel()
        let source = root.appendingPathComponent("A.2024.mkv")
        check.perform([source], context: context)
        try await waitUntil { !check.busy }
        check.refreshSubtitles(source, context: context)
        context.configuration.check.requireMovieTitle.toggle()
        check.refresh([source], context: context)
        try await waitUntil { !check.busy }
        guard case .report(let report) = check.outcomes[source] else { throw DoviRemuxerError("Missing refreshed report") }
        try expect(report.options == context.configuration.check,
                   "A queued subtitles refresh cannot relabel a report produced with older rule settings")
    }

    @MainActor private static func checkDisabledSections(context configured: RemuxModel, source: URL) async throws {
        let context = auditContext(configured), info = InfoModel()
        context.session.add([source]); info.inherit(context.session); info.tab = .check
        info.check.refresh([source], context: context)
        try await waitUntil { !info.check.busy }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = NSHostingView(rootView: InfoView(info: info, context: context, queue: JobQueue(), openSubtitles: { _ in false }))
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        try await waitUntil { controlElement(window.contentView!, title: "Check section: Audio") != nil }
        context.configuration.check.disabled = CheckRule.allCases.filter { $0.group == .audio }
        try await waitUntil { controlElement(window.contentView!, title: "Check section: Audio") == nil }
        try expect(controlElement(window.contentView!, title: "Check section: Names and metadata") != nil,
                   "Disabling one whole group hides that section while other enabled sections remain")
        context.configuration.check.disabled = CheckRule.allCases
        try await waitUntil { info.tab == .information }
        try expect(controlElement(window.contentView!, title: "Check") == nil,
                   "Disabling every rule hides the Check tab and returns to Report")
        context.configuration.check.disabled = []
        try await waitUntil { controlElement(window.contentView!, title: "Check") != nil }
        try expect(info.tab == .information, "Reenabling checks restores the tab without changing the selected Report")
    }

    @MainActor static func checkAutomaticCheckLifecycle(context configured: RemuxModel, root: URL) async throws {
        let context = auditContext(configured), check = CheckModel()
        let source = root.appendingPathComponent("A.2024.mkv"), other = root.appendingPathComponent("l5-bars.mkv")
        check.refresh([source], context: context)
        try await waitUntil { !check.busy }
        try expect(check.outcomes[source] != nil, "Automatic Quick Check finishes for the selected source")
        check.refresh([], context: context, automatic: false)
        try expect(check.selected == nil && check.outcomes.isEmpty, "Disabling detection still removes obsolete selections and reports")
        check.refresh([source], context: context)
        try await waitUntil { !check.busy }
        try expect(check.outcomes[source] != nil, "Re-adding the same source can run an automatic check again")
        check.refresh([other], context: context, automatic: false)
        try expect(check.selected == other && check.outcomes.isEmpty && !check.busy,
                   "Inherited source changes reconcile without triggering detection")

        let unavailable = CheckModel(), tools = context.tools
        context.tools = nil
        unavailable.refresh([source], context: context)
        try expect(!unavailable.busy && unavailable.outcomes.isEmpty, "Unavailable tools do not start a check")
        context.tools = tools
        unavailable.refresh([source], context: context)
        try await waitUntil { !unavailable.busy }
        try expect(unavailable.outcomes[source] != nil, "A check skipped before starting remains eligible after tools become available")

        let missing = CheckModel()
        let first = root.appendingPathComponent("Missing first.mkv"), second = root.appendingPathComponent("Missing second.mkv")
        missing.refresh([first, second], context: context)
        try await waitUntil { !missing.busy }
        try expect(missing.outcomes[first] != nil, "Automatic Quick Check reports the first unavailable source")
        missing.selected = second
        missing.refresh([first, second], context: context)
        try await waitUntil { !missing.busy && missing.outcomes[second] != nil }
        try expect(missing.outcomes[second] != nil, "Unavailable sources have separate automatic-check identities")
    }
}
