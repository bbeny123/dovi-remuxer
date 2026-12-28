import Foundation
import CoreGraphics
import ImageIO
import DoviRemuxerCore

func pgsFixture(overlapping: Bool = false) -> Data {
    func number(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).reversed().map { UInt8((value >> ($0 * 8)) & 255) } }
    func joined(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }
    var file = Data()
    func segment(_ type: UInt8, _ body: [UInt8], pts: Int = 90000) {
        file.append(contentsOf: joined([0x50, 0x47], number(pts, 4), number(pts, 4), [type], number(body.count, 2), body))
    }
    // 12x4 object: transparent border, visible white rectangle x=2..9, y=1..2.
    let rows: [UInt8] = [0,12,0,0, 0,2,0,0x88,1,0,2,0,0, 0,2,0,0x88,1,0,2,0,0, 0,12,0,0]
    var pcs = joined(number(1920,2), number(1080,2), [0x10,0,0,0x80,0,0,overlapping ? 2 : 1], [0,0,0,0], number(100,2), number(200,2))
    if overlapping { pcs += joined([0,1,0,0], number(100,2), number(200,2)) }
    segment(0x16, pcs)
    segment(0x17, joined([1,0], number(100,2), number(200,2), number(12,2), number(4,2)))
    segment(0x14, [0,0, 0,16,128,128,0, 1,235,128,128,overlapping ? 128 : 255])
    segment(0x15, joined([0,0,0,0x80], number(rows.count + 4,3), number(12,2), number(4,2), Array(rows.prefix(7))))
    segment(0x15, [0,0,0,0x40] + Array(rows.dropFirst(7)))
    if overlapping { segment(0x15, joined([0,1,0,0xC0], number(rows.count + 4,3), number(12,2), number(4,2), rows)) }
    segment(0x80, [])
    segment(0x16, joined(number(1920,2), number(1080,2), [0x10,0,1,0,0,0,0]), pts: 180000)
    segment(0x80, [], pts: 180000)
    // Reuse object/palette in a new composition at the bottom, without a new epoch.
    segment(0x16, joined(number(1920,2), number(1080,2), [0x10,0,2,0,0,0,1], [0,0,0,0], number(100,2), number(800,2)), pts: 270000)
    segment(0x17, joined([1,0], number(100,2), number(800,2), number(12,2), number(4,2)), pts: 270000)
    segment(0x80, [], pts: 270000)
    segment(0x16, number(1920,2) + number(1080,2) + [0x10,0,3,0,0,0,0], pts: 450000)
    segment(0x80, [], pts: 450000)
    return file
}

func checkPGS(_ root: URL) throws {
    let sup = root.appendingPathComponent("positioned.sup")
    try pgsFixture().write(to: sup)
    var images: [PGS.Image] = []
    let count = try PGS.images(sup) { images.append($0) }
    try expect(count == 1 && images.count == 1 && images[0].x == 100 && images[0].y == 200 && images[0].width == 12 && images[0].height == 4 && images[0].seconds == 1,
               "PGS preserves object coordinates and assembles fragmented RLE")
    let png = root.appendingPathComponent("top.png"); try images[0].png.write(to: png)
    guard let source = CGImageSourceCreateWithURL(png as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw DoviRemuxerError("Invalid PGS PNG") }
    try expect(image.width == 12 && image.height == 4, "PGS writes a PNG with SUP object dimensions")
    let rgba = pgsPixels(image)
    for y in 0..<4 { for x in 0..<12 {
        let offset = (y * 12 + x) * 4, visible = (1...2).contains(y) && (2...9).contains(x)
        try expect(rgba[offset + 3] == (visible ? 255 : 0), "PGS preserves transparent margins and opaque white glyphs")
        if visible { try expect(rgba[offset] == 255 && rgba[offset + 1] == 255 && rgba[offset + 2] == 255, "PGS YCbCr white") }
    } }
    let overlap = root.appendingPathComponent("overlapping.sup")
    try pgsFixture(overlapping: true).write(to: overlap)
    var overlapping: [PGS.Image] = []
    try expect(try PGS.images(overlap) { overlapping.append($0) } == 1, "PGS renders overlapping translucent objects")
    guard let overlapSource = CGImageSourceCreateWithData(overlapping[0].png as CFData, nil),
          let overlapImage = CGImageSourceCreateImageAtIndex(overlapSource, 0, nil) else { throw DoviRemuxerError("Invalid overlapping PGS PNG") }
    let blended = pgsPixels(overlapImage)
    let offset = (1 * 12 + 2) * 4
    try expect(Array(blended[offset..<(offset + 4)]) == [191,191,191,191],
               "Overlapping half-transparent white stays white with the existing alpha quantization")
    images = []
    try expect(try PGS.images(sup, maximumY: 1000) { images.append($0) } == 2 && images.map(\.y) == [200,800], "PGS reuses palette/object across display sets")
    try expect(try PGS.images(sup, maximumY: 199) { _ in throw DoviRemuxerError("Unexpected PGS hit") } == 0, "PGS threshold uses the original object Y, like BDSup2Sub")
    let broken = root.appendingPathComponent("broken.sup"); try pgsFixture().dropLast().write(to: broken)
    do { _ = try PGS.images(broken) { _ in }; throw DoviRemuxerError("Truncated SUP accepted") }
    catch let error as DoviRemuxerError { try expect(error.message != "Truncated SUP accepted", "PGS rejects truncated input rather than reporting no hits") }
    // A damaged bitmap inside intact segments must not draw outside its object.
    let runs = Data([0, 12, 0, 0, 0, 2, 0]), damaged: [[UInt8]] = [[0, 13, 0, 0, 0, 2, 0], [0, 11, 0, 0, 0, 2, 0], [0, 12, 0, 0, 0, 0, 0]]
    for rows in damaged {
        var data = pgsFixture(); data.replaceSubrange(data.range(of: runs)!, with: rows)
        try data.write(to: broken)
        do { _ = try PGS.images(broken) { _ in }; throw NSError(domain: "Damaged PGS bitmap accepted", code: 1) }
        catch let error as DoviRemuxerError { try expect(error.message.contains("RLE"), "PGS names the damaged bitmap: \(error.message)") }
    }
    do { _ = try PGS.images(sup, checkCancellation: { throw CancellationError() }) { _ in }; throw DoviRemuxerError("PGS cancellation ignored") }
    catch is CancellationError { }
    var red = pgsFixture()
    // BT.709 limited-range red replaces the opaque white palette entry.
    let white = Data([1, 235, 128, 128, 255]), entry = red.range(of: white)!
    red.replaceSubrange(entry, with: [1, 63, 240, 102, 255])
    let redSUP = root.appendingPathComponent("red.sup"); try red.write(to: redSUP)
    images = []
    _ = try PGS.images(redSUP) { images.append($0) }
    guard let redSource = CGImageSourceCreateWithData(images[0].png as CFData, nil), let redImage = CGImageSourceCreateImageAtIndex(redSource, 0, nil)
    else { throw DoviRemuxerError("Invalid red PGS PNG") }
    let pixel = pgsPixels(redImage)[offset..<(offset + 4)].map(Int.init)
    try expect(zip(pixel, [255, 0, 0, 255]).allSatisfy { abs($0 - $1) <= 2 }, "PGS converts BT.709 YCrCb red: \(pixel)")
    print("✓ SUP/PGS fragmented RLE, object coordinates, palettes, PNG, thresholds and truncation passed.")
}

private func pgsPixels(_ image: CGImage) -> [UInt8] {
    var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
    rgba.withUnsafeMutableBytes { bytes in
        let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return rgba
}
