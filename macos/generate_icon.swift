import AppKit
import Foundation

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let outURL = URL(fileURLWithPath: outDir)
try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

let iconsetURL = outURL.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconsetURL)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

/// Draw a sleek classic rowing boat oar (船桨) centered along Y-axis.
/// Blade at top (+Y), long slim shaft + subtle grip handle at bottom (-Y).
func makeBladePath() -> NSBezierPath {
    let p = NSBezierPath()
    // Long, tapered, slightly squared-tip boat oar blade (not spoon-shaped!)
    p.move(to: NSPoint(x: -0.025, y: 0.02))
    p.curve(
        to: NSPoint(x: -0.095, y: 0.16),
        controlPoint1: NSPoint(x: -0.032, y: 0.08),
        controlPoint2: NSPoint(x: -0.088, y: 0.11)
    )
    p.line(to: NSPoint(x: -0.102, y: 0.43))
    p.curve(
        to: NSPoint(x: -0.048, y: 0.495),
        controlPoint1: NSPoint(x: -0.102, y: 0.472),
        controlPoint2: NSPoint(x: -0.080, y: 0.495)
    )
    p.line(to: NSPoint(x: 0.048, y: 0.495))
    p.curve(
        to: NSPoint(x: 0.102, y: 0.43),
        controlPoint1: NSPoint(x: 0.080, y: 0.495),
        controlPoint2: NSPoint(x: 0.102, y: 0.472)
    )
    p.line(to: NSPoint(x: 0.095, y: 0.16))
    p.curve(
        to: NSPoint(x: 0.025, y: 0.02),
        controlPoint1: NSPoint(x: 0.088, y: 0.11),
        controlPoint2: NSPoint(x: 0.032, y: 0.08)
    )
    p.close()
    return p
}

func makeShaftPath(width: CGFloat) -> NSBezierPath {
    NSBezierPath(
        roundedRect: NSRect(x: -width / 2, y: -0.43, width: width, height: 0.50),
        xRadius: width / 2,
        yRadius: width / 2
    )
}

func makeGripPath(width: CGFloat) -> NSBezierPath {
    let gw = width * 1.65
    let gh: CGFloat = 0.052
    return NSBezierPath(
        roundedRect: NSRect(x: -gw / 2, y: -0.475, width: gw, height: gh),
        xRadius: gh / 2,
        yRadius: gh / 2
    )
}

func drawOarFull(in ctx: CGContext, scale: CGFloat, bladeColors: [CGColor], shaftColor: CGColor, stripeColor: CGColor, collarColor: CGColor) {
    ctx.saveGState()
    ctx.scaleBy(x: scale, y: scale)

    let shaft = makeShaftPath(width: 0.052)
    let grip = makeGripPath(width: 0.052)
    let blade = makeBladePath()

    ctx.setFillColor(shaftColor)
    shaft.fill()
    grip.fill()

    // Gradient-filled blade for crisp depth
    ctx.saveGState()
    blade.addClip()
    let grad = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: bladeColors as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0.495), end: CGPoint(x: 0, y: 0.02), options: [])

    // Center spine rib along the oar blade
    let rib = NSBezierPath(
        roundedRect: NSRect(x: -0.011, y: 0.06, width: 0.022, height: 0.34),
        xRadius: 0.011,
        yRadius: 0.011
    )
    ctx.setFillColor(stripeColor)
    rib.fill()
    ctx.restoreGState()

    // Small collar ring at shaft/blade throat
    let collar = NSBezierPath(
        roundedRect: NSRect(x: -0.036, y: 0.015, width: 0.072, height: 0.026),
        xRadius: 0.012,
        yRadius: 0.012
    )
    ctx.setFillColor(collarColor)
    collar.fill()

    ctx.restoreGState()
}

func drawOarSilhouette(in ctx: CGContext, scale: CGFloat, color: CGColor, strokeOnlyWidth: CGFloat = 0.068) {
    ctx.saveGState()
    ctx.scaleBy(x: scale, y: scale)
    ctx.setFillColor(color)
    makeShaftPath(width: strokeOnlyWidth).fill()
    makeGripPath(width: strokeOnlyWidth).fill()
    makeBladePath().fill()
    ctx.restoreGState()
}

func makeBitmap(width: Int, height: Int) -> NSBitmapImageRep {
    NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
}

func renderAppIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = makeBitmap(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS squircle inset
    let inset = s * 0.09
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let squircle = NSBezierPath(roundedRect: rect, xRadius: s * 0.185, yRadius: s * 0.185)

    ctx.saveGState()
    squircle.addClip()

    // Sleek dark obsidian gradient
    let bgGrad = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [
            CGColor(red: 0.13, green: 0.17, blue: 0.26, alpha: 1.0),
            CGColor(red: 0.05, green: 0.07, blue: 0.12, alpha: 1.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(bgGrad, start: CGPoint(x: s * 0.5, y: s - inset), end: CGPoint(x: s * 0.5, y: inset), options: [])

    // Subtle warm amber ambient radial glow
    let glow = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [
            CGColor(red: 0.99, green: 0.45, blue: 0.12, alpha: 0.26),
            CGColor(red: 0.99, green: 0.45, blue: 0.12, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: s * 0.5, y: s * 0.54),
        startRadius: 0,
        endCenter: CGPoint(x: s * 0.5, y: s * 0.50),
        endRadius: s * 0.44,
        options: []
    )
    ctx.restoreGState()

    // Subtle top rim highlight inside squircle
    let borderRect = rect.insetBy(dx: max(0.8, s * 0.005), dy: max(0.8, s * 0.005))
    let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: s * 0.18, yRadius: s * 0.18)
    borderPath.lineWidth = max(1, s * 0.011)
    NSColor(calibratedWhite: 1.0, alpha: 0.14).setStroke()
    borderPath.stroke()

    let angle: CGFloat = 35.0 * .pi / 180.0
    let center = CGPoint(x: s * 0.50, y: s * 0.485)
    let scale = s * 0.67

    // Back oar (crisp ivory-silver)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.035, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: angle)
    drawOarFull(
        in: ctx,
        scale: scale,
        bladeColors: [
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
            CGColor(red: 0.84, green: 0.88, blue: 0.94, alpha: 1.0)
        ],
        shaftColor: CGColor(red: 0.88, green: 0.91, blue: 0.96, alpha: 1.0),
        stripeColor: CGColor(red: 0.25, green: 0.34, blue: 0.48, alpha: 0.18),
        collarColor: CGColor(red: 0.99, green: 0.46, blue: 0.12, alpha: 0.90)
    )
    ctx.restoreGState()

    // Front oar (vibrant flame-orange gradient with soft real drop shadow at crossing!)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: -s * 0.008, height: -s * 0.014), blur: s * 0.032, color: CGColor(red: 0.02, green: 0.03, blue: 0.06, alpha: 0.68))
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: -angle)
    drawOarFull(
        in: ctx,
        scale: scale,
        bladeColors: [
            CGColor(red: 1.0, green: 0.56, blue: 0.18, alpha: 1.0),
            CGColor(red: 0.93, green: 0.33, blue: 0.06, alpha: 1.0)
        ],
        shaftColor: CGColor(red: 0.96, green: 0.40, blue: 0.10, alpha: 1.0),
        stripeColor: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.28),
        collarColor: CGColor(red: 1.0, green: 0.94, blue: 0.86, alpha: 0.92)
    )
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func renderMenuBarIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = makeBitmap(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let black = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    let angle: CGFloat = 43.0 * .pi / 180.0
    let center = CGPoint(x: s * 0.5, y: s * 0.48)
    let scale = s * 0.90

    // Back oar
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: angle)
    drawOarSilhouette(in: ctx, scale: scale, color: black, strokeOnlyWidth: 0.066)
    ctx.restoreGState()

    // Slim clean knockout line along front oar shaft at intersection only
    ctx.saveGState()
    ctx.setBlendMode(.clear)
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: -angle)
    ctx.scaleBy(x: scale, y: scale)
    let sep = NSBezierPath(roundedRect: NSRect(x: -0.056, y: -0.22, width: 0.112, height: 0.40), xRadius: 0.025, yRadius: 0.025)
    sep.fill()
    ctx.restoreGState()

    // Front oar
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: -angle)
    drawOarSilhouette(in: ctx, scale: scale, color: black, strokeOnlyWidth: 0.066)
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try renderAppIcon(size: base).write(to: iconsetURL.appendingPathComponent("icon_\(base)x\(base).png"))
    try renderAppIcon(size: base * 2).write(to: iconsetURL.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try renderAppIcon(size: 512).write(to: outURL.appendingPathComponent("AppIconPreview.png"))
try renderAppIcon(size: 128).write(to: outURL.appendingPathComponent("BrandIcon.png"))
try renderMenuBarIcon(size: 18).write(to: outURL.appendingPathComponent("MenuBarIcon.png"))
try renderMenuBarIcon(size: 36).write(to: outURL.appendingPathComponent("MenuBarIcon@2x.png"))
print("OK: Generated v2 crossed-oars icons in \(outDir)")
