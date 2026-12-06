import Foundation
import DoviRemuxerCore

extension RemuxModel {
    func synchronizeRemuxInputs(expandSingle: Bool = false) {
        remux.session = session
        let urls = session.inputs.filter { Batch.inputExtensions.contains($0.pathExtension.lowercased()) }
        guard urls != remux.items.map(\.url) || remux.items.contains(where: { $0.inclusion !== session.sourceInclusion($0.url) }) else { return }
        let previous = Dictionary(uniqueKeysWithValues: remux.items.map { ($0.url, $0) })
        remux.excluded.formUnion(Set(previous.keys).subtracting(urls))
        remux.excluded.subtract(urls)
        let wasEmpty = remux.items.isEmpty
        remux.items = urls.map { url in
            if let source = previous[url], source.inclusion === session.sourceInclusion(url) { return source }
            var source = RemuxSource(url: url)
            source.inclusion = session.sourceInclusion(url)
            if busy { remux.deferredInheritance.insert(ObjectIdentifier(source.inclusion)) }
            source.expanded = expandSingle && wasEmpty && urls.count == 1
            source.initialExpansionPending = !expandSingle && wasEmpty && urls.count == 1
            return source
        }
        remux.deferredInheritance.formIntersection(remux.items.map { ObjectIdentifier($0.inclusion) })
        remux.roots = remux.roots.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true || urls.contains($0) }
        if !busy { statusMessage = nil }
    }

    func inheritRemuxInputs(deferredOnly: Bool = false, expandSingle: Bool = false) {
        synchronizeRemuxInputs()
        for i in remux.items.indices {
            let source = remux.items[i]
            if source.status != .ready,
               let shared = analysis.reads[source.url]?.status, shared == .pending || shared == .reading {
                remux.items[i].status = shared; remux.items[i].error = nil
            }
            if source.status == .pending, let issue = analysis.issue(source.url) {
                remux.items[i].status = .failed; remux.items[i].error = issue
            } else if source.status == .failed, analysis.reads[source.url]?.status == .ready {
                remux.items[i].status = .pending; remux.items[i].error = nil
            }
        }
        if expandSingle, remux.items.count == 1, remux.items[0].initialExpansionPending, remux.items[0].status == .ready {
            remux.items[0].expanded = true; remux.items[0].initialExpansionPending = false
        }
        guard !busy, let tools else { return }
        let pending = remux.items.filter {
            ($0.status == .pending || $0.status == .reading || $0.status == .ready && $0.needsAnalysis)
                && (!deferredOnly || remux.deferredInheritance.contains(ObjectIdentifier($0.inclusion)))
        }
        if deferredOnly { remux.deferredInheritance.removeAll() }
        guard !pending.isEmpty else { return }
        let inherited = Dictionary(uniqueKeysWithValues: (deferredOnly ? pending : remux.items).map { ($0.url, $0.inclusion) })
        busy = true; readingMetadata = true
        let runner = ToolRunner(); self.runner = runner
        Task {
            defer { finish(runner) }
            do {
                let sources = pending.filter { inherited[$0.url] === $0.inclusion }
                readingMetadata = true
                try await readRemuxMetadata(tools: tools, runner: runner,
                                            sources: sources)
                if self.runner === runner { statusMessage = nil }
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }

    @discardableResult func dropInputs(_ urls: [URL], onto target: URL? = nil, searchSubfoldersIfEmpty: Bool = true) -> Bool {
        guard !busy || readingMetadata, !urls.isEmpty, !waitingForTools else { return false }
        guard let tools else { error = localized("Check the tool paths in Settings → Tools."); return false }
        busy = true; readingMetadata = false; error = nil; status = localized("Finding inputs…")
        let runner = ToolRunner(); self.runner = runner
        let recursive = session.recursive, maxLevels = configuration.folderSearchLevels
        let recursionRevision = session.recursionRevision
        let searchDeeper = searchSubfoldersIfEmpty && session.searchSubfoldersIfEmpty && remux.items.isEmpty
        // A scan must not undo newer removals or analyze replacements added after it began.
        let existingSources = Dictionary(uniqueKeysWithValues: session.inputs.map { ($0, session.sourceInclusion($0)) })
        Task {
            defer { finish(runner) }
            do {
                let drop = try await Task.detached { try RemuxDrop(urls, recursive: recursive, searchSubfoldersIfEmpty: searchDeeper, maxLevels: maxLevels, checkCancellation: runner.checkCancellation) }.value
                try runner.checkCancellation()
                session.updateRecursion(drop.recursive, ifUnchangedSince: recursionRevision)
                if drop.roots.isEmpty {
                    let source = target ?? (remux.items.count == 1 ? remux.items.first?.url : nil)
                    guard let source else { throw DoviRemuxerError(localized("Drop SRT/HEVC additions onto a source card.")) }
                    try await addAuxiliary(drop.auxiliary, to: source, tools: tools, runner: runner)
                } else {
                    var seen = Set<URL>()
                    let roots = (remux.roots + drop.roots).filter { seen.insert($0).inserted }
                    let requested = Set(drop.roots)
                    let inputs: [URL]
                    if Set(roots) == requested { inputs = drop.inputs }
                    else {
                        // A trailing group of roots can keep its scan without changing discovery order.
                        let reuseDrop = roots.suffix(drop.roots.count).elementsEqual(drop.roots)
                        let remaining = reuseDrop ? Array(roots.dropLast(drop.roots.count)) : roots
                        let scanned = try await Task.detached {
                            try Batch.inputs(remaining, recursive: drop.recursive, maxLevels: maxLevels, checkCancellation: runner.checkCancellation)
                        }.value
                        if reuseDrop {
                            var known = Set(scanned)
                            inputs = scanned + drop.inputs.filter { known.insert($0).inserted }
                        } else { inputs = scanned }
                    }
                    try runner.checkCancellation()
                    remux.excluded.subtract(requested)
                    remux.session = session
                    remux.roots = roots
                    let current = Set(session.inputs)
                    let included = inputs.filter { !remux.excluded.contains($0) && (existingSources[$0] == nil || current.contains($0)) }
                    let removed = Set(remux.discovered.subtracting(included).filter {
                        current.contains($0) && existingSources[$0] === session.sourceInclusion($0)
                    })
                    remux.items.removeAll { removed.contains($0.url) }
                    session.remove(Array(removed))
                    remux.discovered = Set(included)
                    session.add(included.filter { !current.contains($0) || requested.contains($0) })
                    synchronizeRemuxInputs(expandSingle: true)
                    let dropped = Set(drop.inputs)
                    let sources = remux.items.filter {
                        $0.selected && (existingSources[$0.url] === $0.inclusion || !current.contains($0.url))
                            && (dropped.contains($0.url) || $0.status != .failed && $0.needsAnalysis)
                    }
                    // Dropping a known source again refreshes its nearby subtitles.
                    for source in sources where dropped.contains(source.url) && existingSources[source.url] === source.inclusion {
                        analysis.retry(source.url, context: self)
                    }
                    readingMetadata = true
                    try await readRemuxMetadata(tools: tools, runner: runner, sources: sources)
                    guard tools === self.tools else { throw DoviRemuxerError(localized("Tool settings changed. Add the files again.")) }
                    if let input = drop.inputs.first, !drop.auxiliary.isEmpty {
                        try await addAuxiliary(drop.auxiliary, to: input, tools: tools, runner: runner)
                    }
                    if self.runner === runner {
                        if remux.items.contains(where: { $0.status == .pending }) {
                            status = localized("Sources added: \(remux.items.count) · Metadata queued")
                        } else { statusMessage = remux.items.isEmpty ? localized("No supported inputs found.") : nil }
                    }
                }
            } catch {
                self.error = error is CancellationError ? nil : error.localizedDescription
                status = error is CancellationError ? localized("Input reading cancelled") : localized("Could not read inputs")
            }
        }
        return true
    }
    private func addAuxiliary(_ urls: [URL], to source: URL, tools: Tools, runner: ToolRunner) async throws {
        guard let index = remux.items.firstIndex(where: { $0.url == source }), remux.items[index].asset != nil else {
            throw DoviRemuxerError(localized("Read the main video's metadata before adding tracks."))
        }
        let draft = remux.items[index]
        if draft.asset?.dualTrackDV7 != nil, urls.contains(where: { $0.pathExtension.lowercased() == "hevc" }) {
            throw DoviRemuxerError(DualTrackDV7.replacementMessage)
        }
        let inspector = inspectorFor(tools, temp: FileManager.default.temporaryDirectory)
        status = localized("Reading additional tracks…")
        let result = await Task.detached { [weak self] in
            Result {
                var draft = draft
                for url in urls {
                    try runner.checkCancellation()
                    if url.pathExtension.lowercased() == "srt" {
                        if let i = draft.tracks.firstIndex(where: { $0.source == url }) { draft.tracks[i].selected = true }
                        else { draft.tracks.append(Subtitles.track(at: url)) }
                        draft.manualSubtitles.insert(url)
                    } else {
                        let asset = try inspector.inspect(url, runner: runner) { event in Task { @MainActor in self?.append(event) } }
                        guard let video = asset.tracks.first(where: { $0.kind == .video && $0.codec == "hevc" }) else {
                            throw DoviRemuxerError(localized("No HEVC video found: \(url.lastPathComponent)"))
                        }
                        if let i = draft.tracks.firstIndex(where: { $0.id == video.id }) { draft.tracks[i] = video } else { draft.tracks.append(video) }
                        draft.selectVideo(video.id)
                    }
                }
                return draft
            }
        }.value
        try runner.checkCancellation()
        guard urls.allSatisfy({ $0.pathExtension.lowercased() == "srt" }) || tools === self.tools else {
            throw DoviRemuxerError(localized("Tool settings changed. Add the files again."))
        }
        guard let index = remux.items.firstIndex(where: { $0.url == source && $0.inclusion === draft.inclusion }) else { return }
        remux.items[index] = try result.get()
        status = localized("Tracks added to remux")
    }
}
