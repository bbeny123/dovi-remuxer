import Foundation

enum GenerateXML {
    static func shots(_ document: XMLDocument) throws -> [XMLElement] {
        try document.nodes(forXPath: "//*[local-name()='Shot']").compactMap { $0 as? XMLElement }
    }
    static func range(_ shot: XMLElement) throws -> Range<Int> {
        let start = try shot.nodes(forXPath: "./*[local-name()='Record']/*[local-name()='In']").first?.stringValue.flatMap(Int.init)
        let count = try shot.nodes(forXPath: "./*[local-name()='Record']/*[local-name()='Duration']").first?.stringValue.flatMap(Int.init)
        guard let start, let count, start >= 0, count > 0, start < Int.max - count else { throw DoviRemuxerError(localized("Invalid Record/In/Duration in cm_analyze XML.")) }
        return start..<(start + count)
    }
    static func validate(_ url: URL, frames: Range<Int>) throws {
        try validate(XMLDocument(contentsOf: url), frames: frames)
    }
    private static func validate(_ document: XMLDocument, frames: Range<Int>) throws {
        var expected = frames.lowerBound
        for shot in try shots(document) {
            let range = try range(shot)
            guard range.lowerBound == expected, range.upperBound <= frames.upperBound else { throw DoviRemuxerError(localized("cm_analyze XML has a gap or overlapping scenes at frame \(expected).")) }
            expected = range.upperBound
        }
        guard expected == frames.upperBound else { throw DoviRemuxerError(localized("cm_analyze XML does not cover the full range of \(String(describing: frames)).")) }
    }
    static func merge(_ files: [URL], output: URL, frames: Int) throws {
        guard let first = files.first else { throw DoviRemuxerError(localized("No XML parts.")) }
        let document = try XMLDocument(contentsOf: first)
        guard let parent = try shots(document).first?.parent as? XMLElement else { throw DoviRemuxerError(localized("No XML scenes.")) }
        // Keep only one part in memory beside the assembled document, never all part DOMs.
        for file in files.dropFirst() {
            let part = try XMLDocument(contentsOf: file)
            for shot in try shots(part) { shot.detach(); parent.addChild(shot) }
        }
        try validate(document, frames: 0..<frames)
        try document.xmlData(options: .nodePrettyPrint).write(to: output)
    }
}
