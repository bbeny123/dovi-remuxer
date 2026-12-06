import AppKit

// Recreate the icon with: swift -module-cache-path .build/modules Tools/make-icon.swift
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let assets = root.appendingPathComponent("Resources")
let iconset = root.appendingPathComponent(".build/AppIcon.iconset")
try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func rounded(_ rect: CGRect, _ radius: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
}

func fill(_ path: NSBezierPath, _ color: NSColor) {
    color.setFill()
    path.fill()
}

func gradient(_ path: NSBezierPath, from bottom: UInt32, to top: UInt32) {
    NSGradient(starting: color(bottom), ending: color(top))!.draw(in: path, angle: 90)
}

func outline(_ path: NSBezierPath, _ line: NSColor, width: CGFloat) {
    line.setStroke()
    path.lineWidth = width
    path.stroke()
}

func shadowed(_ path: NSBezierPath, fillColor: NSColor, opacity: CGFloat, blur: CGFloat, offset: CGFloat) {
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x000008, alpha: opacity)
    shadow.shadowBlurRadius = blur
    shadow.shadowOffset = CGSize(width: 0, height: offset)
    shadow.set()
    fill(path, fillColor)
    NSGraphicsContext.restoreGraphicsState()
}

func renderPNG(size: Int, draw: (CGRect) -> Void) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let bounds = CGRect(x: 0, y: 0, width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    context.cgContext.clear(bounds)
    draw(bounds)
    return bitmap.representation(using: .png, properties: [:])!
}

let graphite: UInt32 = 0x101217
let glass: UInt32 = 0xB9BAD4
let rimLight: UInt32 = 0xF1EDFE

func drawBackground() {
    let tile = rounded(CGRect(x: 96, y: 96, width: 832, height: 832), 184)
    shadowed(tile, fillColor: color(graphite), opacity: 0.3, blur: 20, offset: -8)
    gradient(tile, from: graphite, to: 0x303342)

    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    let glow = CGPoint(x: 692, y: 762)
    NSGradient(starting: color(0x645F8D, alpha: 0.45), ending: color(0x645F8D, alpha: 0))!
        .draw(fromCenter: glow, radius: 16, toCenter: glow, radius: 600, options: [.drawsBeforeStartingLocation])
    NSGraphicsContext.restoreGraphicsState()
    outline(tile, color(0xFFFFFF, alpha: 0.17), width: 2)
}

func drawFilmFrame() {
    let rect = CGRect(x: 211, y: 322, width: 602, height: 380)
    let film = rounded(rect, 61)
    shadowed(film, fillColor: color(0x000008, alpha: 0.21 * 1.24), opacity: 0.56, blur: 29, offset: -14)
    NSGradient(starting: color(glass, alpha: 0.14 * 1.24), ending: color(glass, alpha: 0.48 * 1.24))!
        .draw(in: film, angle: 115)

    NSGraphicsContext.saveGraphicsState()
    film.addClip()
    let reflection = CGPoint(x: rect.minX + 30, y: rect.maxY)
    NSGradient(starting: color(0xFFFFFF, alpha: 0.23 * 1.24), ending: color(0xFFFFFF, alpha: 0))!
        .draw(fromCenter: reflection, radius: 5, toCenter: reflection, radius: rect.width * 0.72,
              options: [.drawsBeforeStartingLocation])
    NSGraphicsContext.restoreGraphicsState()

    let rimRect = rect.insetBy(dx: 4, dy: 4)
    let rim = rounded(rimRect, 57)
    rim.append(rounded(rimRect.insetBy(dx: 4, dy: 4), 53))
    rim.windingRule = .evenOdd
    NSGradient(starting: color(rimLight, alpha: 0.13), ending: color(rimLight, alpha: 0.84))!.draw(in: rim, angle: 105)
    outline(film, color(rimLight, alpha: 0.25), width: 2)

    for x in [CGFloat(234), 748] {
        for y in [CGFloat(391), 492, 593] {
            let hole = rounded(CGRect(x: x, y: y, width: 42, height: 40), 9)
            fill(hole, color(graphite))
            outline(hole, color(rimLight, alpha: 0.33), width: 2)
        }
    }
}

func drawScene() {
    let rect = CGRect(x: 299, y: 369, width: 426, height: 286)
    let aperture = rounded(rect, 29)
    fill(aperture, color(graphite))

    NSGraphicsContext.saveGraphicsState()
    aperture.addClip()
    NSGradient(colors: [color(0x12244D), color(0x2F3182), color(0x341640)], atLocations: [0, 0.56, 1],
        colorSpace: .sRGB)!.draw(in: NSBezierPath(rect: rect), angle: 5)
    let sun = CGPoint(x: 597, y: 513)
    NSGradient(colors: [color(0xFFD8AA), color(0xE57BD6, alpha: 0.72), color(0xE57BD6, alpha: 0)],
        atLocations: [0, 0.31, 1], colorSpace: .sRGB)!
        .draw(fromCenter: sun, radius: 15, toCenter: sun, radius: 145, options: [.drawsBeforeStartingLocation])
    let disc = NSBezierPath(ovalIn: CGRect(x: sun.x - 39, y: sun.y - 39, width: 78, height: 78))
    gradient(disc, from: 0xFFD8AA, to: 0xFFF9F2)

    let ridge = NSBezierPath()
    ridge.move(to: CGPoint(x: rect.minX, y: 453))
    ridge.curve(to: CGPoint(x: 488, y: 446), controlPoint1: CGPoint(x: 380, y: 494), controlPoint2: CGPoint(x: 411, y: 501))
    ridge.curve(to: CGPoint(x: rect.maxX, y: 456), controlPoint1: CGPoint(x: 563, y: 393), controlPoint2: CGPoint(x: 627, y: 474))
    ridge.line(to: CGPoint(x: rect.maxX, y: rect.minY))
    ridge.line(to: CGPoint(x: rect.minX, y: rect.minY))
    ridge.close()
    gradient(ridge, from: 0x0F1426, to: 0x291C48)
    NSGraphicsContext.restoreGraphicsState()

    outline(aperture, color(rimLight, alpha: 0.41), width: 2)
}

let master = renderPNG(size: 1024) { _ in
    drawBackground()
    drawFilmFrame()
    drawScene()
}
let masterImage = NSImage(data: master)!
try master.write(to: assets.appendingPathComponent("AppIcon.png"))

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 1 ? "" : "@2x"
        let pixels = size * scale
        let png = pixels == 1024 ? master : renderPNG(size: pixels) { bounds in
            masterImage.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
        }
        try png.write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
let converter = Process()
converter.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
converter.arguments = ["-c", "icns", iconset.path, "-o", assets.appendingPathComponent("AppIcon.icns").path]
try converter.run()
converter.waitUntilExit()
guard converter.terminationStatus == 0 else {
    throw NSError(domain: "IconGeneration", code: Int(converter.terminationStatus))
}
