import Foundation
@testable import DoviRemuxerCore

/// cm_analyze writes one XML for every L5 range. The RPU made from them must describe every frame once.
func checkAnalysisXML(_ root: URL) throws {
    func write(_ name: String, _ scenes: [Range<Int>]) throws -> URL {
        let file = root.appendingPathComponent(name + ".xml")
        let shots = scenes.map { "<Shot><Record><In>\($0.lowerBound)</In><Duration>\($0.count)</Duration></Record></Shot>" }
        try "<DolbyLabsMDF><Track>\(shots.joined())</Track></DolbyLabsMDF>".write(to: file, atomically: true, encoding: .utf8)
        return file
    }
    let merged = root.appendingPathComponent("merged.xml"), first = try write("first", [0..<4, 4..<10])
    try GenerateXML.merge([first, write("second", [10..<12])], output: merged, frames: 12)
    try expect(try GenerateXML.shots(XMLDocument(contentsOf: merged)).map(GenerateXML.range) == [0..<4, 4..<10, 10..<12], "XML parts join in order")
    try FileManager.default.removeItem(at: merged)
    for (name, scenes) in [("gap", 11..<12), ("overlap", 9..<12), ("missing end", 10..<11), ("excess", 10..<13)] {
        do { try GenerateXML.merge([first, write(name, [scenes])], output: merged, frames: 12); throw NSError(domain: "XML with \(name) accepted", code: 1) }
        catch is DoviRemuxerError { }
        try expect(!FileManager.default.fileExists(atPath: merged.path), "XML with \(name) never becomes the input of an RPU")
    }
    print("✓ cm_analyze XML parts cover every frame exactly once.")
}
