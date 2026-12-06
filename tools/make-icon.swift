// Génère un logo minimaliste et moderne : squircle obsidienne + anneau lumineux 3 couleurs + étincelle IA.
// Usage : swift tools/make-icon.swift <dossier-sortie>
import AppKit

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    ctx.shouldAntialias = true
    let S = CGFloat(px)
    let c = NSPoint(x: S * 0.5, y: S * 0.5)

    // Fond : squircle macOS (remplit 86 % pour une belle présence visuelle)
    let inset = S * 0.07
    let rect = NSRect(x: inset, y: inset, width: S - 2 * inset, height: S - 2 * inset)
    let radius = rect.width * 0.23
    let bg = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

    // Ombre douce
    NSGraphicsContext.saveGraphicsState()
    let sh = NSShadow()
    sh.shadowColor = NSColor.black.withAlphaComponent(0.38)
    sh.shadowBlurRadius = S * 0.03
    sh.shadowOffset = NSSize(width: 0, height: -S * 0.015)
    sh.set()
    NSColor.black.setFill(); bg.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Dégradé obsidienne profond
    NSGradient(colors: [
        NSColor(red: 0.13, green: 0.15, blue: 0.21, alpha: 1),
        NSColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1),
    ])!.draw(in: bg, angle: -90)

    // Halo subtil en arrière-plan
    NSGraphicsContext.saveGraphicsState()
    bg.addClip()
    NSGradient(colors: [
        NSColor(red: 0.31, green: 0.53, blue: 0.97, alpha: 0.24),
        NSColor(red: 0.31, green: 0.53, blue: 0.97, alpha: 0.0),
    ])!.draw(fromCenter: NSPoint(x: S * 0.5, y: S * 0.72), radius: 0, toCenter: NSPoint(x: S * 0.5, y: S * 0.5), radius: S * 0.48, options: [])
    NSGraphicsContext.restoreGraphicsState()

    // Fine bordure verre
    bg.lineWidth = max(S * 0.012, 1)
    NSColor.white.withAlphaComponent(0.14).setStroke()
    bg.stroke()

    // Anneau jauge minimaliste (260°, piste discrète + 3 arcs épais et nets)
    let r = S * 0.285
    let track = NSBezierPath()
    track.appendArc(withCenter: c, radius: r, startAngle: 220, endAngle: -40, clockwise: true)
    track.lineWidth = S * 0.095
    track.lineCapStyle = .round
    NSColor.white.withAlphaComponent(0.08).setStroke()
    track.stroke()

    // 3 grands segments symétriques bien espacés (Corail Claude · Bleu Gemini · Émeraude OpenAI)
    let segs: [(CGFloat, CGFloat, NSColor)] = [
        (225, 152, NSColor(red: 0.90, green: 0.48, blue: 0.34, alpha: 1)),
        (126, 54,  NSColor(red: 0.32, green: 0.58, blue: 0.99, alpha: 1)),
        (28,  -45, NSColor(red: 0.09, green: 0.76, blue: 0.56, alpha: 1)),
    ]
    for (a0, a1, col) in segs {
        let p = NSBezierPath()
        p.appendArc(withCenter: c, radius: r, startAngle: a0, endAngle: a1, clockwise: true)
        p.lineWidth = S * 0.095
        p.lineCapStyle = .round
        col.setStroke()
        p.stroke()
    }

    // Étincelle IA centrale (4 branches géométriques, ultra lisible même en 16×16)
    let sparkR = S * 0.145
    let sparkIn = S * 0.032
    let spark = NSBezierPath()
    spark.move(to: NSPoint(x: c.x, y: c.y + sparkR))
    spark.curve(to: NSPoint(x: c.x + sparkR, y: c.y),
                controlPoint1: NSPoint(x: c.x + sparkIn, y: c.y + sparkIn),
                controlPoint2: NSPoint(x: c.x + sparkIn, y: c.y + sparkIn))
    spark.curve(to: NSPoint(x: c.x, y: c.y - sparkR),
                controlPoint1: NSPoint(x: c.x + sparkIn, y: c.y - sparkIn),
                controlPoint2: NSPoint(x: c.x + sparkIn, y: c.y - sparkIn))
    spark.curve(to: NSPoint(x: c.x - sparkR, y: c.y),
                controlPoint1: NSPoint(x: c.x - sparkIn, y: c.y - sparkIn),
                controlPoint2: NSPoint(x: c.x - sparkIn, y: c.y - sparkIn))
    spark.curve(to: NSPoint(x: c.x, y: c.y + sparkR),
                controlPoint1: NSPoint(x: c.x - sparkIn, y: c.y + sparkIn),
                controlPoint2: NSPoint(x: c.x - sparkIn, y: c.y + sparkIn))
    spark.close()
    NSColor.white.setFill()
    spark.fill()

    NSGraphicsContext.current = nil
    return rep.representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let iconset = out.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
for s in [16, 48, 128] { try! render(s).write(to: out.appendingPathComponent("extension-\(s).png")) }
print("✓ nouveau logo généré dans \(out.path)")
