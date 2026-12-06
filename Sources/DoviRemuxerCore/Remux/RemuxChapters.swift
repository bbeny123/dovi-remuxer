import Foundation

extension RemuxRequest {
    var chaptersSource: URL? {
        guard options.keepChapters else { return nil }
        let source = (options.chapterSource ?? asset.url).resolvingSymlinksInPath()
        guard let media = assets.first(where: { $0.url.resolvingSymlinksInPath() == source }), media.chapterCount > 0 else { return nil }
        return media.url
    }

    func chapterShift(for source: URL) -> Double {
        options.chapterTimestampOffset ?? options.sourceOffsets[source.resolvingSymlinksInPath().path] ?? 0
    }

    func shiftedChaptersFile() throws -> URL? {
        guard let source = chaptersSource else { return nil }
        let shift = chapterShift(for: source)
        // MKV can keep its native chapters unless leading entries must be clipped.
        guard resolvedFormat == .mp4 || shift < 0 else { return nil }
        let folder = try TemporaryStorage.operationDirectory(source, kind: "chapters", root: options.tempDirectory)
        let recipe = resolvedFormat == .mkv ? "matroska|\(shift)" : String(shift)
        let name = source.lastPathComponent + "." + FileStamp.hash(recipe) + (resolvedFormat == .mkv ? ".Chapters.xml" : ".Chapters.ffmetadata")
        return folder.appendingPathComponent(TemporaryStorage.internalName(name))
    }

    mutating func prepareChapters(tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> FileStamp? {
        guard let source = chaptersSource, let file = try shiftedChaptersFile() else { return nil }
        let data = try tools.metadata.read(source, query: .probe, tools: tools, runner: runner, log: log)
        guard let probe = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DoviRemuxerError(localized("Could not read Donor chapters."))
        }
        let format = probe["format"] as? [String: Any]
        let start = (format?["start_time"] as? String).flatMap(Double.init) ?? 0
        let formatStart = start.isFinite ? start : 0
        let encoded: Data?
        if resolvedFormat == .mkv, source.pathExtension.lowercased() == "mkv", let extractor = tools.paths["mkvextract"] {
            let mediaEnd = assets.first { $0.url == source }?.duration.map { formatStart + $0 }
            encoded = try clippedMatroskaChapters(source, mediaEnd: mediaEnd, extractor: extractor, runner: runner, log: log)
        } else {
            guard let chapters = probe["chapters"] as? [[String: Any]] else {
                throw DoviRemuxerError(localized("Could not read Donor chapters."))
            }
            // FFmpeg rebases each media input. The separate ffmetadata input is already on the output timeline.
            let origin = resolvedFormat == .mp4 ? formatStart : 0
            let shift = options.chapterTimestampOffset ?? (chapterShift(for: source) - origin)
            encoded = try flatChapters(chapters, shift: shift)
        }
        guard let encoded else { options.keepChapters = false; return nil }
        if (try? Data(contentsOf: file)) != encoded {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoded.write(to: file, options: .atomic)
        }
        return try FileStamp(file)
    }

    private func clippedMatroskaChapters(_ source: URL, mediaEnd: Double?, extractor: URL, runner: ToolRunner, log: @escaping LogSink) throws -> Data? {
        let data = try runner.run(ToolCommand(extractor, [source.path, "chapters", "-"], allowedExitCodes: [0, 1]),
                                  job: source.lastPathComponent, stage: LogStage.metadata, source: source, capture: true, log: log)
        let document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        guard let root = document.rootElement(), root.name == "Chapters" else {
            throw DoviRemuxerError(localized("Could not read Donor chapters."))
        }
        let shift = chapterShift(for: source)
        func clip(_ parent: XMLElement, until parentEnd: Double?) throws {
            let atoms = parent.elements(forName: "ChapterAtom")
            for (index, atom) in atoms.enumerated() {
                guard let start = atom.elements(forName: "ChapterTimeStart").first, let time = start.stringValue else {
                    throw DoviRemuxerError(localized("Invalid chapter timestamps."))
                }
                let end = atom.elements(forName: "ChapterTimeEnd").first
                let nextStart = index + 1 < atoms.count ? atoms[index + 1].elements(forName: "ChapterTimeStart").first?.stringValue : nil
                let endTime = try end?.stringValue.map(MediaTime.seconds)
                let limit = try endTime ?? nextStart.map(MediaTime.seconds) ?? parentEnd
                let begin = try MediaTime.seconds(time) + shift
                if let limit, limit + shift <= 0, begin < 0 { atom.detach(); continue }
                start.stringValue = try MediaTime.timestamp(max(0, begin))
                if let end, let endTime { end.stringValue = try MediaTime.timestamp(max(0, endTime + shift)) }
                try clip(atom, until: limit)
            }
        }
        for edition in root.elements(forName: "EditionEntry") {
            try clip(edition, until: mediaEnd)
            if edition.elements(forName: "ChapterAtom").isEmpty { edition.detach() }
        }
        return root.elements(forName: "EditionEntry").isEmpty ? nil : document.xmlData
    }

    private func flatChapters(_ chapters: [[String: Any]], shift: Double) throws -> Data? {
        var shifted = try chapters.compactMap { chapter -> (Double, Double, String)? in
            guard let startText = chapter["start_time"] as? String, let endText = chapter["end_time"] as? String,
                  let start = Double(startText), let end = Double(endText), start.isFinite, end.isFinite, end >= start else {
                throw DoviRemuxerError(localized("Invalid chapter timestamps."))
            }
            let begin = start + shift, finish = end + shift
            guard finish > 0 || (begin == 0 && finish == 0) else { return nil }
            return (max(0, begin), finish, (chapter["tags"] as? [String: String])?["title"] ?? "")
        }
        guard !shifted.isEmpty else { return nil }
        let text: String
        if resolvedFormat == .mkv {
            func escaped(_ value: String) -> String {
                value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            }
            let atoms = try shifted.map { start, end, title in
                let begin = try MediaTime.timestamp(start), finish = try MediaTime.timestamp(end)
                return "<ChapterAtom><ChapterTimeStart>\(begin)</ChapterTimeStart><ChapterTimeEnd>\(finish)</ChapterTimeEnd>"
                    + "<ChapterDisplay><ChapterString>\(escaped(title))</ChapterString><ChapterLanguage>und</ChapterLanguage></ChapterDisplay></ChapterAtom>"
            }
            text = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Chapters><EditionEntry>" + atoms.joined() + "</EditionEntry></Chapters>"
        } else {
            // QuickTime chapter tracks start at zero; anchor a leading gap so the muxer does not retime every chapter.
            if let first = shifted.first, first.0 > 0 { shifted.insert((0, first.0, ""), at: 0) }
            func escaped(_ value: String) -> String {
                value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "=", with: "\\=")
                    .replacingOccurrences(of: ";", with: "\\;").replacingOccurrences(of: "#", with: "\\#").replacingOccurrences(of: "\n", with: "\\\n")
            }
            text = ";FFMETADATA1\n" + shifted.map { start, end, title in
                "[CHAPTER]\nTIMEBASE=1/1000000\nSTART=\(Int64((start * 1_000_000).rounded()))\nEND=\(Int64((end * 1_000_000).rounded()))\ntitle=\(escaped(title))\n"
            }.joined()
        }
        return Data(text.utf8)
    }
}
