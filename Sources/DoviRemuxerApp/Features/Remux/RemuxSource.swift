import Foundation
import DoviRemuxerCore

struct RemuxL5Error: LocalizedError, Hashable {
    let message: String
    var errorDescription: String? { message }
}

struct RemuxSource: Identifiable, Equatable {
    let url: URL
    var id: URL { url }
    var inclusion = SourceInclusion()
    @MainActor var selected: Bool {
        get { inclusion.selected }
        nonmutating set { inclusion.selected = newValue }
    }
    var expanded = false
    var initialExpansionPending = false
    var asset: MediaAsset?
    var stamp: FileStamp?
    var tracks: [Track] = []
    var status = InputStatus.pending
    var needsAnalysis: Bool { status != .ready || stamp != (try? FileStamp(url)) }
    var error: String?
    var title: String
    var filename: String
    let keepYear: Bool
    var format = OutputFormat.auto
    var keepChapters = true
    var attachmentIDs = Set<Int>()
    var customRules = Set<RemuxRule>()
    var manualSubtitles = Set<URL>()
    var rpu = RemuxRPUOptions()
    var l5Detection: L5Detection?
    var l5DetectionError: String?
    var l5DetectionStamp: FileStamp?
    var l5DetectionActive = false
    var l5SampleCount: Int?

    init(url: URL, keepYear: Bool = false) {
        self.url = url; self.keepYear = keepYear
        (title, filename) = MediaName(url).output(keepYear: keepYear)
    }
    /// Internal video selection, titles, languages and order do not set a custom rule.
    func hasTrackChoices(clearedVideoTitle: Bool) -> Bool {
        guard var original = asset?.tracks else { return false }
        if clearedVideoTitle { original.clearVideoTitles() }
        func deselected(_ track: Track) -> Track { var track = track; track.selected = false; return track }
        return !customRules.isDisjoint(with: [.audio, .subtitles, .attachments])
            || tracks.contains { $0.kind == .video && $0.selected && $0.source == url && $0.id != original.video?.id }
            || tracks.filter { $0.source == url }.map(deselected) != original.map(deselected)
    }
    func request(rules: BatchRules) throws -> RemuxRequest {
        guard status != .failed, var asset else { throw DoviRemuxerError(error ?? status.title) }
        let byID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        let sourceOrder = asset.tracks.compactMap { byID[$0.id] } + tracks.filter { $0.source != url }
        let automatic = Set(TrackSelection.apply(to: sourceOrder, audioLanguages: rules.audioLanguages,
            srtLanguages: rules.srtLanguages, pgsLanguages: rules.pgsLanguages,
            audioAllLanguages: rules.audioAllLanguages, srtAllLanguages: rules.srtAllLanguages,
            pgsAllLanguages: rules.pgsAllLanguages, skipCommentary: rules.skipCommentary).filter(\.selected).map(\.id))
        var selectedTracks = tracks
        for i in tracks.indices {
            let rule: RemuxRule?
            switch tracks[i].kind { case .video: rule = nil; case .audio: rule = .audio; case .subtitles: rule = .subtitles }
            if let rule, !customRules.contains(rule) {
                selectedTracks[i].selected = automatic.contains(tracks[i].id)
                if rule == .subtitles, tracks[i].isExternal {
                    if manualSubtitles.contains(tracks[i].source) { selectedTracks[i].selected = true }
                    else if !rules.autoSubtitles { selectedTracks[i].selected = false }
                }
            }
        }
        for i in asset.attachments.indices {
            asset.attachments[i].selected = customRules.contains(.attachments) ? attachmentIDs.contains(asset.attachments[i].id) : rules.keepAttachments
        }
        var options = rules.options(for: url, title: title, filename: filename)
        if customRules.contains(.container) { options.format = format }
        if asset.dualTrackDV7 != nil { options.format = .mkv }
        if customRules.contains(.chapters) { options.keepChapters = keepChapters }
        options.keepYear = keepYear
        options.rpu = effectiveRPU(rules: rules)
        return RemuxRequest(asset: asset, tracks: selectedTracks, options: options)
    }
    func effectiveRPU(rules: BatchRules) -> RemuxRPUOptions {
        var result = rules.rpu
        if asset?.dualTrackDV7 != nil { result.enabled = false; return result }
        result.offset = rpu.offset
        if customRules.contains(.rpu) { result.enabled = rpu.enabled }
        if customRules.contains(.l5) { result.l5 = rpu.l5; result.area = rpu.area; result.l5File = rpu.l5File }
        if customRules.contains(.l6) { result.fixL6 = rpu.fixL6 }
        if customRules.contains(.convertP7) { result.convertP7 = rpu.convertP7 }
        if customRules.contains(.firstCut) { result.firstCut = rpu.firstCut }
        if customRules.contains(.lastCut) { result.lastCut = rpu.lastCut }
        if customRules.contains(.edgeCuts) { result.edgeCuts = rpu.edgeCuts }
        if customRules.contains(.saveRPU) { result.saveRPU = rpu.saveRPU }
        if usesDetectedL5(rules: rules) {
            result.l5 = .keep
            if let area = detectedL5Area { result.l5 = .constant; result.area = area }
        }
        return result
    }
    var usesDetectedL5: Bool { customRules.contains(.l5) && l5DetectionActive }
    func usesDetectedL5(rules: BatchRules) -> Bool {
        usesDetectedL5 || (!customRules.contains(.l5) && rules.useDetectedL5
            && tracks.contains { $0.selected && $0.kind == .video && $0.codec == "hevc" && ($0.dvProfile != nil || $0.dvUncertain) })
    }
    func validateL5(rules: BatchRules) throws {
        guard effectiveRPU(rules: rules).enabled, usesDetectedL5(rules: rules) else { return }
        if selectsRawHEVC {
            throw RemuxL5Error(message: localized("Raw HEVC has no index for fast seeking. Use a video in a container for L5 auto detection."))
        }
        if let message = l5DetectionFailure { throw RemuxL5Error(message: message) }
    }
    var l5DetectionFailure: String? {
        guard hasL5DetectionAttempt, detectedL5Area == nil else { return nil }
        if let error = l5DetectionError { return localized("L5 detection failed: \(error)") }
        guard let detection = l5Detection else { return nil }
        if detection.validCount == 0 {
            let issue = detection.samples.indices.compactMap { detection.issue(at: $0) }.first ?? localized("No usable samples.")
            return localized("L5 detection failed: \(issue)")
        }
        return localized("L5 has no majority across \(detection.samples.count) samples (\(detection.validCount) usable). Inspect L5 or choose another option.")
    }
    var hasL5DetectionAttempt: Bool { l5Detection != nil || l5DetectionError != nil }
    func needsL5Detection(rules: BatchRules, count: Int) -> Bool {
        guard canDetectL5(rules: rules), usesDetectedL5(rules: rules),
              let video = tracks.first(where: { $0.kind == .video && $0.selected }) else { return false }
        return !hasL5DetectionAttempt || l5SampleCount != count || l5DetectionStamp != (try? FileStamp(video.source))
    }
    var detectedL5Area: ActiveArea? {
        guard let stamp = l5DetectionStamp,
              tracks.first(where: { $0.kind == .video && $0.selected })?.sourceStamp == stamp else { return nil }
        return l5Detection?.majorityArea
    }
    var selectsRawHEVC: Bool {
        tracks.first { $0.selected && $0.kind == .video }?.source.pathExtension.lowercased() == "hevc"
    }
    func canDetectL5(rules: BatchRules) -> Bool {
        effectiveRPU(rules: rules).enabled && !selectsRawHEVC
            && tracks.contains { $0.selected && $0.kind == .video && $0.codec == "hevc" && ($0.dvProfile != nil || $0.dvUncertain) }
    }
    mutating func setRPU<T>(_ rule: RemuxRule, _ path: WritableKeyPath<RemuxRPUOptions, T>, to value: T, rules: BatchRules) {
        if rule == .l5 {
            // Start from the shared or detected margins, not from an older custom value.
            if !customRules.contains(.l5) || l5DetectionActive {
                let effective = effectiveRPU(rules: rules)
                rpu.l5 = effective.l5; rpu.area = effective.area; rpu.l5File = effective.l5File
            }
            l5DetectionActive = false
        }
        rpu[keyPath: path] = value; customRules.insert(rule)
    }
    mutating func useConstantL5(_ area: ActiveArea) {
        rpu.area = area; rpu.l5 = .constant; l5DetectionActive = false; customRules.insert(.l5)
    }
    mutating func addTrack(_ track: Track) {
        let index = tracks.firstIndex { $0.id == track.id }
        if track.kind == .subtitles {
            if let index { tracks[index].selected = true } else { tracks.append(track) }
            manualSubtitles.insert(track.source)
        } else {
            if let index { tracks[index] = track } else { tracks.append(track) }
            selectVideo(track.id)
        }
    }
    mutating func updateTrack(_ updated: Track, rules: BatchRules) {
        guard let i = tracks.firstIndex(where: { $0.id == updated.id }),
              let effective = try? request(rules: rules).tracks else { return }
        if updated.selected != effective[i].selected, updated.kind != .video {
            for j in tracks.indices where tracks[j].kind == updated.kind { tracks[j].selected = effective[j].selected }
            customRules.insert(updated.kind == .audio ? .audio : .subtitles)
        }
        tracks[i] = updated
    }
    mutating func selectVideo(_ id: String) {
        guard tracks.contains(where: { $0.id == id && $0.kind == .video }) else { return }
        if tracks.first(where: { $0.kind == .video && $0.selected })?.id != id { clearL5Detection() }
        for i in tracks.indices where tracks[i].kind == .video { tracks[i].selected = tracks[i].id == id }
    }
    mutating func clearL5Detection() {
        l5Detection = nil; l5DetectionError = nil
        l5DetectionStamp = nil
        l5SampleCount = nil
    }
    mutating func move(_ id: String, by offset: Int) {
        guard let i = tracks.firstIndex(where: { $0.id == id }) else { return }
        let group = tracks.indices.filter { tracks[$0].kind == tracks[i].kind }
        guard let position = group.firstIndex(of: i), group.indices.contains(position + offset) else { return }
        tracks.swapAt(i, group[position + offset])
    }
    mutating func selectAttachment(_ id: Int, selected: Bool, rules: BatchRules) {
        guard let effective = try? request(rules: rules).asset.attachments else { return }
        if !customRules.contains(.attachments) { attachmentIDs = Set(effective.filter(\.selected).map(\.id)) }
        customRules.insert(.attachments)
        if selected { attachmentIDs.insert(id) } else { attachmentIDs.remove(id) }
    }
}
