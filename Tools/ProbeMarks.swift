// Compiled only by preview-benchmark.sh into the temporary painter files.
// Keep the drawing primitives private in the shipping app.
extension StagePainter {
    func markSheet(lane: Int, fade: Bool, inherited: Bool) {
        context.setFillColor(ink(0x09192D))
        context.fill(CGRect(origin: .zero, size: size))
        // Change only the lettering, after the opaque background is in place.
        context.saveGState()
        defer { context.restoreGState() }
        if lane == 0 && inherited { context.setAlpha(0.6) }
        // 28 x 14 separated marks. The glyph has the same size, color and
        // fractional origin as pin A in the failing right-eye test.
        // Its center in output pixels was (311.45269775, 281.71539307).
        // Move by whole points in the flipped 2× coordinate system.
        let origin = CGPoint(x: 311.45269775390625 / 2 - 150, y: 281.71539306640625 / 2 - 134)
        for y in 0..<14 {
            for x in 0..<28 {
                let p = CGPoint(x: origin.x + 11 * CGFloat(x), y: origin.y + 12 * CGFloat(y))
                if lane == 0 {
                    text("A", at: CGPoint(x: p.x - 4.5 * unit, y: p.y + 4.5 * unit),
                         size: 13, color: ink(0x10182A, fade ? opacity : 1), bold: true)
                } else {
                    let value = UInt32(164 + (5 * x + 3 * y) % 92)
                    let alpha = CGFloat(10 + (3 * x + 7 * y + lane * 13) % 231) / 255
                    let color = ink(value << ((lane - 1) * 8), alpha)
                    let a = CGPoint(x: p.x - 2, y: p.y - 2)
                    let b = CGPoint(x: p.x + 2, y: p.y + 2)
                    switch y % 3 {
                    case 0: dot(p, radius: 8, color: color)
                    case 1: stroke([a, b], color, 4)
                    default: polygon([a, CGPoint(x: b.x, y: a.y), b], fill: color, outline: color)
                    }
                }
            }
        }
    }
}
