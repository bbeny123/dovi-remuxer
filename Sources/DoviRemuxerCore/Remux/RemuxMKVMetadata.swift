import Foundation

enum RemuxMKVMetadata {
    static func properties(_ url: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> [String: Any] {
        let data = try tools.metadata.read(url, query: .mkvIdentify, tools: tools, runner: runner, log: log)
        let document = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let container = document?["container"] as? [String: Any],
              let properties = container["properties"] as? [String: Any] else {
            throw DoviRemuxerError(localized("Cannot verify remux output."))
        }
        return properties
    }

    static func titleTags(_ url: URL, title: String, extractor: URL, runner: ToolRunner, log: @escaping LogSink) throws -> Data? {
        let data = try runner.run(ToolCommand(extractor, [url.path, "tags", "-"], allowedExitCodes: [0, 1]),
                                  job: url.lastPathComponent, stage: LogStage.metadata, source: url, capture: true, log: log)
        let xml = try XMLDocument(data: data)
        guard let root = xml.rootElement(), root.name == "Tags" else {
            throw DoviRemuxerError(localized("Cannot read Matroska tags."))
        }
        var changed = false
        for tag in root.elements(forName: "Tag") {
            let targets = tag.elements(forName: "Targets").first
            let trackUIDs = targets?.elements(forName: "TrackUID") ?? []
            guard !["EditionUID", "ChapterUID", "AttachmentUID"].contains(where: {
                targets?.elements(forName: $0).isEmpty == false
            }) else { continue }
            let isTrack = trackUIDs.count == 1 && trackUIDs[0].stringValue != "0"
            let level = targets?.elements(forName: "TargetTypeValue").first?.stringValue
            guard isTrack || (trackUIDs.isEmpty && (level == nil || level == "50")) else { continue }
            let simples = tag.elements(forName: "Simple")
            let staleTitles = simples.filter {
                guard $0.elements(forName: "Name").first?.stringValue?.uppercased() == "TITLE" else { return false }
                if isTrack {
                    // TrackName carries the default title. Keep translations and nested metadata.
                    return $0.elements(forName: "DefaultLanguage").first?.stringValue != "0" && $0.elements(forName: "Simple").isEmpty
                }
                return $0.elements(forName: "String").first?.stringValue != title
            }
            guard !staleTitles.isEmpty else { continue }
            changed = true
            if staleTitles.count == simples.count { tag.detach() }
            else { for staleTitle in staleTitles { staleTitle.detach() } }
        }
        return changed ? xml.xmlData : nil
    }
}
