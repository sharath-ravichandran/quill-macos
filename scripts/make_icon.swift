// Renders Quill's app icon (AppIcon.icns) and menu-bar template icon from vector drawing code.
//   swift scripts/make_icon.swift <output-dir>
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "build/icon")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// The feather, drawn in a 1000×1000 box (y up): vane from the base (260,250) to the tip (860,880).
func featherPath() -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 260, y: 250))
    p.addCurve(to: CGPoint(x: 860, y: 880), control1: CGPoint(x: 250, y: 560), control2: CGPoint(x: 560, y: 850))
    p.addCurve(to: CGPoint(x: 260, y: 250), control1: CGPoint(x: 850, y: 600), control2: CGPoint(x: 580, y: 300))
    p.closeSubpath()
    return p
}

/// Solid feather with the shaft and barb notches cut out (so the background shows through),
/// plus a pointed nib whose tip sits at (165,155).
func drawFeather(in ctx: CGContext, fill: CGColor, shaftWidth: CGFloat = 13, notchWidth: CGFloat = 13) {
    ctx.saveGState()
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.addPath(featherPath())
    ctx.setFillColor(fill)
    ctx.fillPath()

    // Nib: a tapered point continuing the shaft.
    ctx.move(to: CGPoint(x: 274, y: 240))
    ctx.addLine(to: CGPoint(x: 250, y: 264))
    ctx.addLine(to: CGPoint(x: 165, y: 155))
    ctx.closePath()
    ctx.fillPath()

    ctx.setBlendMode(.clear)
    ctx.setLineCap(.round)
    // Shaft (rachis).
    ctx.setLineWidth(shaftWidth)
    ctx.move(to: CGPoint(x: 300, y: 292))
    ctx.addCurve(to: CGPoint(x: 815, y: 838), control1: CGPoint(x: 470, y: 470), control2: CGPoint(x: 650, y: 690))
    ctx.strokePath()
    // Barb notches: slits from the edge angled back towards the shaft.
    ctx.setLineWidth(notchWidth)
    for (a, b) in [((339.0, 572.0), (374.0, 473.0)), ((465.0, 717.0), (500.0, 618.0)),
                   ((800.0, 616.0), (701.0, 651.0)), ((690.0, 465.0), (591.0, 500.0))] {
        ctx.move(to: CGPoint(x: a.0, y: a.1))
        ctx.addLine(to: CGPoint(x: b.0, y: b.1))
    }
    ctx.strokePath()
    // Ink slit in the nib.
    ctx.setLineWidth(5)
    ctx.move(to: CGPoint(x: 236, y: 226)); ctx.addLine(to: CGPoint(x: 196, y: 186))
    ctx.strokePath()
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

/// Squiggle underline from x0 to x1 at baseline y.
func squiggle(_ ctx: CGContext, from x0: CGFloat, to x1: CGFloat, y: CGFloat, amp: CGFloat, wave: CGFloat, color c: CGColor, width: CGFloat) {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: x0, y: y))
    var x = x0, up = true
    while x < x1 {
        let nx = min(x + wave, x1)
        p.addQuadCurve(to: CGPoint(x: nx, y: y), control: CGPoint(x: (x + nx) / 2, y: y + (up ? amp : -amp)))
        x = nx; up.toggle()
    }
    ctx.addPath(p)
    ctx.setStrokeColor(c)
    ctx.setLineWidth(width)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
}

func renderAppIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s / 1024, y: s / 1024)

    // macOS icon grid: 824pt rounded square centred in 1024, with a soft drop shadow.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.35))
    ctx.addPath(shape); ctx.setFillColor(color(0x1E1B4B)); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                          colors: [color(0x1E1B4B), color(0x3730A3), color(0x2563EB)] as CFArray,
                          locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 150, y: 924), end: CGPoint(x: 874, y: 100), options: [])
    // Subtle top highlight.
    let hi = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                        colors: [color(0xFFFFFF, 0.08), color(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(hi, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 760), options: [])

    // Feather, with its nib writing the squiggles.
    ctx.saveGState()
    ctx.translateBy(x: 196, y: 214)
    ctx.scaleBy(x: 0.66, y: 0.66)
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: color(0x0B0A2A, 0.5))
    drawFeather(in: ctx, fill: color(0xFFFFFF))
    ctx.restoreGState()

    // Red squiggle (correctness) then blue (clarity), starting at the nib tip (~305, 316).
    squiggle(ctx, from: 305, to: 540, y: 296, amp: 24, wave: 40, color: color(0xF43F5E), width: 24)
    squiggle(ctx, from: 585, to: 800, y: 296, amp: 24, wave: 40, color: color(0x60A5FA), width: 24)
    ctx.restoreGState()
    return ctx.makeImage()!
}

/// Monochrome feather for the menu bar (template image: macOS tints it for light/dark).
func renderMenuIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s / 1000, y: s / 1000)
    squiggle(ctx, from: 150, to: 900, y: 95, amp: 42, wave: 95, color: color(0x000000), width: 62)
    ctx.saveGState()
    ctx.translateBy(x: 0, y: 70)
    ctx.scaleBy(x: 1.05, y: 1.05)
    drawFeather(in: ctx, fill: color(0x000000), shaftWidth: 40, notchWidth: 0.1)
    ctx.restoreGState()
    return ctx.makeImage()!
}

func writePNG(_ img: CGImage, _ url: URL) {
    let rep = NSBitmapImageRep(cgImage: img)
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

// App icon set → .icns
let iconset = out.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    writePNG(renderAppIcon(size: base), iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    writePNG(renderAppIcon(size: base * 2), iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
writePNG(renderAppIcon(size: 1024), out.appendingPathComponent("AppIcon-1024.png"))
writePNG(renderMenuIcon(size: 18), out.appendingPathComponent("MenuIcon.png"))
writePNG(renderMenuIcon(size: 36), out.appendingPathComponent("MenuIcon@2x.png"))
writePNG(renderMenuIcon(size: 256), out.appendingPathComponent("MenuIcon-preview.png"))
print("Rendered icons into \(out.path)")
