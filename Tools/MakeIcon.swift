// Regenerate the visionOS layers with: swift Tools/MakeIcon.swift --vision
// Tools/desktop.sh requests a temporary macOS .iconset from the same artwork.
import CoreGraphics
import Foundation
import ImageIO

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
let canvas = CGRect(x: 0, y: 0, width: 1024, height: 1024)
func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    let components = [16, 8, 0].map { CGFloat((hex >> $0) & 255) / 255 }
    return CGColor(colorSpace: rgb, components: components + [alpha])!
}

func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)!
}

func shade(_ c: CGContext, _ path: CGPath, _ colors: [Int], _ from: CGPoint, _ to: CGPoint) {
    c.saveGState()
    c.addPath(path)
    c.clip()
    c.drawLinearGradient(gradient(colors.map { color($0) }), start: from, end: to,
                         options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.restoreGState()
}

func light(_ c: CGContext, at p: CGPoint, radius: CGFloat, colors: [CGColor]) {
    c.drawRadialGradient(gradient(colors), startCenter: p, startRadius: 0,
                         endCenter: p, endRadius: radius, options: [.drawsAfterEndLocation])
}

func backdrop(_ c: CGContext) {
    light(c, at: point(480, 590), radius: 590,
          colors: [color(0x187386), color(0x10304b), color(0x061123)])
}

func cube(_ c: CGContext) {
    let top = point(512, 778), center = point(512, 522), bottom = point(512, 266)
    let left = point(290, 650), right = point(734, 650)
    let lowLeft = point(290, 394), lowRight = point(734, 394)
    func face(_ points: [CGPoint], _ colors: [Int]) {
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        shade(c, path, colors, points[0], points[2])
    }
    face([top, right, center, left], [0x19a7a7, 0x156f80])
    face([left, center, bottom, lowLeft], [0x198483, 0x0c3452])
    face([right, lowRight, bottom, center], [0x125873, 0x09203c])

    let edges = CGMutablePath()
    edges.addLines(between: [top, left, lowLeft, bottom, lowRight, right])
    edges.closeSubpath()
    edges.addLines(between: [left, center, right])
    edges.move(to: center)
    edges.addLine(to: bottom)
    let outline = edges.copy(strokingWithWidth: 32, lineCap: .round, lineJoin: .round, miterLimit: 1)
    c.saveGState()
    c.setShadow(offset: .zero, blur: 34, color: color(0x22eae0, 0.65))
    c.addPath(outline)
    c.setFillColor(color(0x40e9d5))
    c.fillPath()
    c.restoreGState()
    shade(c, outline, [0xe1fff3, 0x64ffe2, 0x1acdc9], top, bottom)
}

func orbit(_ c: CGContext) {
    // The near side of a tilted ellipse sweeps in front of the cube.
    let arc = CGMutablePath()
    arc.addLines(between: (135...379).map { degree in
        let t = CGFloat(degree) * .pi / 180
        let x = 377 * cos(t), y = 121 * sin(t)
        return point(512 + x * cos(.pi / 6) - y * 0.5, 507 + x * 0.5 + y * cos(.pi / 6))
    })
    let tip = arc.currentPoint
    let line = arc.copy(strokingWithWidth: 25, lineCap: .round, lineJoin: .round, miterLimit: 1)
    c.saveGState()
    c.setShadow(offset: .zero, blur: 15, color: color(0x032036))
    c.setStrokeColor(color(0x042139, 0.8))
    c.setLineWidth(44)
    c.addPath(arc)
    c.setLineCap(.round)
    c.strokePath()
    c.restoreGState()
    shade(c, line, [0x1bb4c0, 0x88ffed, 0xe7fff6], point(200, 400), tip)
    light(c, at: tip, radius: 105, colors: [color(0xffbd58, 0.7), color(0xffac42, 0)])
    let dot = CGPath(ellipseIn: CGRect(x: tip.x - 55, y: tip.y - 55, width: 110, height: 110), transform: nil)
    shade(c, dot, [0xfff2b4, 0xffcd75, 0xff9a3c], point(tip.x - 15, tip.y + 50),
          point(tip.x + 15, tip.y - 50))
}

func bitmap(_ size: Int, opaque: Bool = false) -> CGContext {
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    return CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                     space: rgb, bitmapInfo: alpha.rawValue)!
}

func save(_ c: CGContext, _ path: String) throws {
    let url = URL(fileURLWithPath: path)
    guard let target = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil),
          let image = c.makeImage() else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(target, image, nil)
    guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
}

guard CommandLine.arguments.count == 2 else {
    print("Usage: swift Tools/MakeIcon.swift --vision | output.iconset")
    exit(64)
}
let destination = CommandLine.arguments[1]
let layers = [("Back", backdrop), ("Middle", cube), ("Front", orbit)]
if destination == "--vision" {
    let stack = "BoxFieldLab/Assets.xcassets/AppIcon.solidimagestack"
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temp) }
    for (name, draw) in layers {
        let c = bitmap(1024, opaque: name == "Back")
        draw(c)
        let source = temp.appendingPathComponent("\(name).png")
        let target = "\(stack)/\(name).solidimagestacklayer/Content.imageset/\(name).png"
        try save(c, source.path)
        // Keep the three checked-in layers compact without losing transparency or precision.
        let tool = try Process.run(URL(fileURLWithPath: "/usr/bin/xcrun"),
                                   arguments: ["pngcrush", "-q", source.path, target])
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
} else {
    let c = bitmap(1024)
    let tile = CGPath(roundedRect: canvas.insetBy(dx: 100, dy: 100), cornerWidth: 185,
                      cornerHeight: 185, transform: nil)
    c.addPath(tile)
    c.clip()
    for (_, draw) in layers { draw(c) }
    let artwork = c.makeImage()!
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let pixels = size * scale
            let icon = bitmap(pixels)
            icon.interpolationQuality = .high
            icon.draw(artwork, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
            let suffix = scale == 1 ? "" : "@2x"
            try save(icon, "\(destination)/icon_\(size)x\(size)\(suffix).png")
        }
    }
}
