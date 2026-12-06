import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// A bounded SUP reader for topsubs: PCS/PDS/ODS, fragmented objects, palette updates and cropped RGBA PNGs.
/// It does not convert subtitle formats or write XML.
public enum PGS {
    public struct Image: Sendable {
        public let index: Int, x: Int, y: Int, width: Int, height: Int
        public let seconds: Double
        public let png: Data
    }
    public static func images(_ input: URL, maximumY: Int = 600, checkCancellation: () throws -> Void = {},
                              consume: (Image) throws -> Void) throws -> Int {
        guard maximumY >= 0 else {
            throw DoviRemuxerError(localized("Y threshold must not be negative."))
        }
        let stamp = try FileStamp(input)
        let data = try Data(contentsOf: input, options: .mappedIfSafe)
        var cursor = Bytes(data)
        var objects: [Int: Object] = [:]
        var palettes: [Int: [Color]] = [:]
        var composition: Composition?
        var index = 0
        var hits = 0
        var lastPTS: UInt64 = 0
        var epoch: UInt64 = 0
        while !cursor.done {
            try checkCancellation()
            guard try cursor.byte() == 0x50, try cursor.byte() == 0x47 else {
                throw DoviRemuxerError(localized("Invalid SUP/PGS header."))
            }
            let pts = UInt64(try cursor.number(4))
            _ = try cursor.number(4)
            let type = try cursor.byte()
            let count = try cursor.number(2)
            var segment = Bytes(try cursor.take(count))
            switch type {
            case 0x16:
                guard composition == nil else {
                    throw DoviRemuxerError(localized("PGS: previous composition has no END."))
                }
                let width = try segment.number(2)
                let height = try segment.number(2)
                _ = try segment.byte()
                _ = try segment.number(2)
                let state = try segment.byte()
                _ = try segment.byte()
                let palette = try segment.byte()
                let count = try segment.byte()
                guard width > 0, height > 0, width * height <= 64_000_000, count <= 2 else {
                    throw DoviRemuxerError(localized("PGS: unsupported dimensions or object count."))
                }
                if state & 0xC0 != 0 {
                    objects = [:]
                    palettes = [:]
                }
                if pts < lastPTS, lastPTS - pts > 0x80000000 { epoch += 0x100000000 }
                lastPTS = pts
                var refs: [Reference] = []
                for _ in 0..<count {
                    let id = try segment.number(2)
                    _ = try segment.byte()
                    let flags = try segment.byte()
                    let x = try segment.number(2)
                    let y = try segment.number(2)
                    let crop = flags & 0x80 == 0 ? nil : try Rect(
                        x: segment.number(2),
                        y: segment.number(2),
                        w: segment.number(2),
                        h: segment.number(2)
                    )
                    refs.append(Reference(id: id, x: x, y: y, crop: crop))
                }
                composition = Composition(width: width, height: height, palette: palette, refs: refs, seconds: Double(pts + epoch) / 90000)
            case 0x14:
                let id = try segment.byte()
                _ = try segment.byte()
                var colors = palettes[id] ?? [Color](repeating: Color(), count: 256)
                while !segment.done {
                    let id = try segment.byte()
                    let y = try segment.byte()
                    let cr = try segment.byte()
                    let cb = try segment.byte()
                    let alpha = try segment.byte()
                    colors[id] = Color(y: y, cb: cb, cr: cr, alpha: alpha, hd: (composition?.height ?? 1080) > 576)
                }
                palettes[id] = colors
                guard palettes.count <= 8 else {
                    throw DoviRemuxerError(localized("PGS: too many palettes in an epoch."))
                }
            case 0x15:
                let id = try segment.number(2)
                let version = try segment.byte()
                let flags = try segment.byte()
                var object: Object
                if flags & 0x80 != 0 {
                    let length = try segment.number(3)
                    let width = try segment.number(2)
                    let height = try segment.number(2)
                    guard length >= 4, length <= 64_000_000, width > 0, height > 0, width * height <= 64_000_000 else {
                        throw DoviRemuxerError(localized("PGS: invalid object size."))
                    }
                    object = Object(width: width, height: height, version: version, expected: length - 4, data: Data())
                } else {
                    guard let prior = objects.removeValue(forKey: id), prior.version == version else {
                        throw DoviRemuxerError(localized("PGS: fragment without object start."))
                    }
                    object = prior
                }
                object.data.append(try segment.take(segment.remaining))
                guard object.data.count <= object.expected, flags & 0x40 == 0 || object.data.count == object.expected else {
                    throw DoviRemuxerError(localized("PGS: incomplete RLE data."))
                }
                objects[id] = object
                guard objects.count <= 64, objects.values.reduce(0, { $0 + $1.data.count }) <= 100_000_000 else {
                    throw DoviRemuxerError(localized("PGS: epoch object memory limit exceeded."))
                }
            case 0x17: break // Window geometry does not change the absolute PCS object coordinates.
            case 0x80:
                guard let current = composition else {
                    throw DoviRemuxerError(localized("PGS: END without composition."))
                }
                composition = nil
                if !current.refs.isEmpty {
                    index += 1
                    if let image = try render(current, objects: objects, palettes: palettes, index: index, maximumY: maximumY) {
                        try consume(image)
                        hits += 1
                    }
                }
            default: throw DoviRemuxerError(localized("PGS: unsupported segment type \(type)."))
            }
        }
        guard composition == nil else {
            throw DoviRemuxerError(localized("Incomplete SUP: missing final END."))
        }
        guard try FileStamp(input) == stamp else {
            throw DoviRemuxerError(localized("SUP changed during analysis."))
        }
        return hits
    }

    private struct Rect { let x: Int, y: Int, w: Int, h: Int }
    private struct Reference { let id: Int, x: Int, y: Int; let crop: Rect? }
    private struct Composition { let width: Int, height: Int, palette: Int; let refs: [Reference]; let seconds: Double }
    private struct Object { let width: Int, height: Int, version: Int, expected: Int; var data: Data }
    private struct Color {
        var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0, a: UInt8 = 0
        init() {}
        init(y: Int, cb: Int, cr: Int, alpha: Int, hd: Bool) {
            func channel(_ v: Double) -> UInt8 { UInt8(min(255, max(0, v.rounded()))) }
            let y = 1.16438356 * Double(y - 16), cb = Double(cb - 128), cr = Double(cr - 128)
            r = channel(y + (hd ? 1.79274107 : 1.59602678) * cr)
            g = channel(y - (hd ? 0.21324861 : 0.39176229) * cb - (hd ? 0.53290933 : 0.81296765) * cr)
            b = channel(y + (hd ? 2.11240179 : 2.01723214) * cb)
            a = UInt8(alpha)
        }
    }
    private struct Bytes {
        let data: Data
        var position = 0
        init(_ data: Data) { self.data = data }
        var remaining: Int { data.count - position }
        var done: Bool { remaining == 0 }
        mutating func byte() throws -> Int {
            guard remaining > 0 else {
                throw DoviRemuxerError(localized("Incomplete PGS segment."))
            }
            defer { position += 1 }
            return Int(data[data.startIndex + position])
        }
        mutating func number(_ count: Int) throws -> Int {
            var value = 0
            for _ in 0..<count { value = (value << 8) | (try byte()) }
            return value
        }
        mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= remaining else {
                throw DoviRemuxerError(localized("Incomplete PGS segment."))
            }
            defer { position += count }
            return data.subdata(in: position..<(position + count))
        }
    }
    private static func bitmap(_ object: Object) throws -> [UInt8] {
        guard object.expected == object.data.count else {
            throw DoviRemuxerError(localized("PGS: incomplete object."))
        }
        var result = [UInt8](repeating: 0, count: object.width * object.height)
        var data = Bytes(object.data)
        var x = 0
        var y = 0
        while !data.done {
            let value = try data.byte()
            var count = 1, color = value
            if value == 0 {
                let control = try data.byte()
                if control == 0 {
                    guard x == object.width, y < object.height else {
                        throw DoviRemuxerError(localized("PGS: invalid RLE end of line."))
                    }
                    x = 0
                    y += 1
                    continue
                }
                count = control & 0x3f
                if control & 0x40 != 0 { count = (count << 8) | (try data.byte()) }
                color = control & 0x80 == 0 ? 0 : try data.byte()
            }
            guard count > 0, y < object.height, x + count <= object.width else {
                throw DoviRemuxerError(localized("PGS: RLE run exceeds line width."))
            }
            result.replaceSubrange((y * object.width + x)..<(y * object.width + x + count), with: repeatElement(UInt8(color), count: count))
            x += count
        }
        guard y == object.height && x == 0 || y == object.height - 1 && x == object.width else {
            throw DoviRemuxerError(localized("PGS: RLE bitmap is too short."))
        }
        return result
    }
    private static func render(_ c: Composition, objects: [Int: Object], palettes: [Int: [Color]], index: Int, maximumY: Int) throws -> Image? {
        guard c.refs.contains(where: { $0.y <= maximumY }) else { return nil }
        guard let palette = palettes[c.palette] else {
            throw DoviRemuxerError(localized("PGS: missing composition palette."))
        }
        var pixels: [(Reference, Object, [UInt8], Rect)] = []
        var minX = c.width, minY = c.height, maxX = -1, maxY = -1
        for ref in c.refs {
            guard let object = objects[ref.id] else {
                throw DoviRemuxerError(localized("PGS: missing composition object."))
            }
            let bitmap = try bitmap(object), crop = ref.crop ?? Rect(x: 0, y: 0, w: object.width, h: object.height)
            guard crop.x + crop.w <= object.width, crop.y + crop.h <= object.height, crop.w > 0, crop.h > 0,
                  ref.x + crop.w <= c.width, ref.y + crop.h <= c.height else {
                throw DoviRemuxerError(localized("PGS: object outside image."))
            }
            minX = min(minX, ref.x)
            maxX = max(maxX, ref.x + crop.w - 1)
            minY = min(minY, ref.y)
            maxY = max(maxY, ref.y + crop.h - 1)
            pixels.append((ref, object, bitmap, crop))
        }
        guard minX <= maxX, minY <= maxY, minY <= maximumY else { return nil }
        let width = maxX - minX + 1, height = maxY - minY + 1
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for (ref, object, bitmap, crop) in pixels {
            for y in 0..<crop.h {
                for x in 0..<crop.w {
                    let color = palette[Int(bitmap[(y + crop.y) * object.width + x + crop.x])]
                    guard color.a > 0 else { continue }
                    let offset = ((ref.y + y - minY) * width + ref.x + x - minX) * 4
                    let a = Int(color.a), previous = Int(rgba[offset + 3]), combined = a + previous * (255 - a) / 255
                    for (channel, value) in [color.r, color.g, color.b].enumerated() {
                        rgba[offset + channel] = UInt8(clamping: (Int(value) * a + Int(rgba[offset + channel]) * previous * (255 - a) / 255) / combined)
                    }
                    rgba[offset + 3] = UInt8(combined)
                }
            }
        }
        let encoded = NSMutableData()
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                    decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else {
            throw DoviRemuxerError(localized("PGS: cannot create PNG."))
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw DoviRemuxerError(localized("PGS: PNG write failed."))
        }
        return Image(index: index, x: minX, y: minY, width: width, height: height, seconds: c.seconds, png: encoded as Data)
    }
}
