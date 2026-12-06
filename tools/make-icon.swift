// Génère le logo : jauge à 4 segments (couleurs Claude / OpenAI / Gemini / Mistral) + tasse fumante.
// Usage : swift tools/make-icon.swift <dossier-sortie>
// Produit AppIcon.iconset/ (pour iconutil) et des PNG 16/48/128 pour l'extension.
import AppKit

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let S = CGFloat(px)
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * S, y: y * S) }

    // Fond : carré arrondi (grille d'icônes macOS : 80 % de la toile)
    let inset = S * 0.1
    let rect = NSRect(x: inset, y: inset, width: S - 2 * inset, height: S - 2 * inset)
    let bg = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGraphicsContext.saveGraphicsState()
    let sh = NSShadow()
    sh.shadowColor = NSColor.black.withAlphaComponent(0.35)
    sh.shadowBlurRadius = S * 0.025
    sh.shadowOffset = NSSize(width: 0, height: -S * 0.012)
    sh.set()
    NSColor.black.setFill(); bg.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [NSColor(red: 0.20, green: 0.24, blue: 0.43, alpha: 1), NSColor(red: 0.07, green: 0.09, blue: 0.20, alpha: 1)])!
        .draw(in: bg, angle: -90)

    // Jauge : arc de 270° (ouverture en bas), 4 segments
    let c = p(0.5, 0.5)
    let r = S * 0.315
    let colors = [NSColor(red: 0.85, green: 0.47, blue: 0.34, alpha: 1), NSColor(red: 0.06, green: 0.74, blue: 0.55, alpha: 1),
                  NSColor(red: 0.30, green: 0.56, blue: 0.98, alpha: 1), NSColor(red: 0.98, green: 0.76, blue: 0.14, alpha: 1)]
    let start: CGFloat = 225, total: CGFloat = 270, gap: CGFloat = 7
    let seg = (total - gap * 3) / 4
    for i in 0..<4 {
        let a0 = start - CGFloat(i) * (seg + gap)
        let path = NSBezierPath()
        path.appendArc(withCenter: c, radius: r, startAngle: a0, endAngle: a0 - seg, clockwise: true)
        path.lineWidth = S * 0.075
        path.lineCapStyle = .round
        colors[i].setStroke(); path.stroke()
    }

    // Tasse
    NSColor.white.setFill(); NSColor.white.setStroke()
    let body = NSBezierPath()
    body.move(to: p(0.405, 0.535))
        body.line(to: p(0.575, 0.535))
    body.curve(to: p(0.545, 0.425), controlPoint1: p(0.575, 0.48), controlPoint2: p(0.565, 0.44))
    body.line(to: p(0.435, 0.425))
    body.curve(to: p(0.405, 0.535), controlPoint1: p(0.415, 0.44), controlPoint2: p(0.405, 0.48))
    body.close(); body.fill()
    let handle = NSBezierPath(ovalIn: NSRect(x: S * 0.552, y: S * 0.45, width: S * 0.07, height: S * 0.06))
    handle.lineWidth = S * 0.017; handle.stroke()
    let saucer = NSBezierPath(roundedRect: NSRect(x: S * 0.37, y: S * 0.402, width: S * 0.26, height: S * 0.017), xRadius: S * 0.009, yRadius: S * 0.009)
    saucer.fill()
    for dx in [0.455, 0.525] as [CGFloat] {
        let st = NSBezierPath()
        st.move(to: p(dx, 0.56))
        st.curve(to: p(dx, 0.64), controlPoint1: p(dx + 0.03, 0.59), controlPoint2: p(dx - 0.03, 0.61))
        st.lineWidth = S * 0.016; st.lineCapStyle = .round
        NSColor.white.withAlphaComponent(0.85).setStroke(); st.stroke()
    }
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
print("✓ logo généré dans \(out.path)")
