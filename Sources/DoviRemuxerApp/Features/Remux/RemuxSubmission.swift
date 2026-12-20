import Foundation
import DoviRemuxerCore

extension RemuxModel {
    private var submissionSnapshot: SubmissionSnapshot {
        SubmissionSnapshot(sources: remux.items.filter(\.selected).map { ($0.url, $0.inclusion) },
                           extensions: Batch.inputExtensions, directories: remux.directories, context: self)
    }

    func enqueueRemux(queue: JobQueue) async throws {
        _ = try await prepareSubmissions(enqueuingTo: queue)
    }

    func submissions(runner: ToolRunner? = nil, queue: JobQueue? = nil) async throws -> [(input: URL, plan: Result<RemuxPlan, Error>)] {
        let sources = remux.selectedPlanningSources
        let reservedPaths = (queue ?? remux.queue)?.reservedPaths ?? []
        let result = try await RemuxPlanningResult.read(sources, selected: Set(sources.map(\.url)), reservedPaths: reservedPaths,
                                                        configuration: configuration, runner: runner)
        try runner?.checkCancellation()
        guard sources == remux.selectedPlanningSources else {
            throw DoviRemuxerError(localized("Inputs or settings changed. Run again."))
        }
        return sources.map { ($0.url, result.previews[$0.url]!) }
    }

    func prepareSubmissions(enqueuingTo queue: JobQueue? = nil) async throws -> [(input: URL, plan: Result<RemuxPlan, Error>)] {
        guard let tools else { throw DoviRemuxerError(localized("Check the tool paths in Settings → Tools.")) }
        guard canPrepareRemux else { throw DoviRemuxerError(localized("Check remux inputs and settings.")) }
        let snapshot = submissionSnapshot, rules = remux.rules
        let initiallyReady = remux.items.filter(\.selected).allSatisfy { $0.status == .ready }
        let copyExternalSRT = configuration.copyExternalSRT
        let settings = configuration.l5Settings
        func validate() throws {
            try snapshot.validate(submissionSnapshot, session: session,
                                  settingsUnchanged: rules == remux.rules && copyExternalSRT == configuration.copyExternalSRT && settings == configuration.l5Settings)
        }
        try validate()
        preparingSubmission = true; readingMetadata = false
        defer { preparingSubmission = false }
        busy = true; error = nil
        let runner = ToolRunner(); self.runner = runner
        defer { finish(runner) }
        try await readRemuxMetadata(tools: tools, runner: runner, missingOnly: true)
        try runner.checkCancellation()
        try validate()
        // Reject known conflicts or invalid overrides before doing video analysis.
        var submissions = try await submissions(runner: runner, queue: queue)
        try validate()
        guard submissions.allSatisfy({ (try? $0.plan.get()) != nil }) else {
            if initiallyReady { throw DoviRemuxerError(localized("Review the source errors.")) }
            status = localized("Review the source errors.")
            return []
        }
        let pending = remux.items.filter { $0.selected && $0.needsL5Detection(rules: rules, count: settings.samples) }.compactMap { item in
            item.tracks.first(where: { $0.kind == .video && $0.selected }).map { (source: item.url, track: $0) }
        }
        if !pending.isEmpty {
            _ = try await analyseRemuxL5(pending, runner: runner)
            try runner.checkCancellation()
            try validate()
            submissions = try await self.submissions(runner: runner, queue: queue)
            try validate()
            guard submissions.allSatisfy({ (try? $0.plan.get()) != nil }) else { status = localized("Review the source errors."); return [] }
        }
        if configuration.rememberOutputDirectory { remux.directories.rememberOutput() }
        let sources = remux.selectedPlanningSources
        var prepared: [(input: URL, plan: Result<RemuxPlan, Error>)] = []
        for item in submissions {
            do {
                let plan = try item.plan.get()
                let identified = try await Task.detached { [weak self] in
                    try plan.request.identifyForMKV(tools: tools, runner: runner) { event in Task { @MainActor in self?.append(event) } }.plan()
                }.value
                try runner.checkCancellation()
                prepared.append((item.input, .success(identified)))
            } catch is CancellationError { throw CancellationError() }
            catch { prepared.append((item.input, .failure(error))) }
            try validate()
        }
        let identified = try prepared.map { try $0.plan.get() }
        let drafts = try Dictionary(uniqueKeysWithValues: submissions.map { ($0.input, try $0.plan.get().request) })
        let service = queue.map { _ in rpuServiceFor(tools, temp: rules.tempDirectory) }
        let currentConfiguration = configuration
        let jobs = try await runner.waitFor(Task.detached(priority: .userInitiated) { [prepared] () -> [JobQueue.PreparedJob] in
            for plan in identified {
                try Task.checkCancellation()
                try plan.checkExistingOutput(configuration: currentConfiguration)
            }
            guard let service else { return [] }
            return try prepared.map { entry in
                try Task.checkCancellation()
                return try JobQueue.PreparedJob(JobTask(input: entry.input, plan: entry.plan, tools: tools,
                    temp: rules.tempDirectory, service: service, draft: drafts[entry.input]))
            }
        })
        try runner.checkCancellation()
        try validate()
        guard sources == remux.selectedPlanningSources else { throw DoviRemuxerError(localized("Inputs or settings changed. Run again.")) }
        if let queue, !jobs.isEmpty {
            try queue.enqueue(prepared: jobs, tools: tools)
            error = nil; status = localized("Jobs added to queue")
        }
        return prepared
    }
}
