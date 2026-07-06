import AppKit

let size = 1024.0
let out = CommandLine.arguments[1]

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// Background: rounded square (approx. squircle) with an indigo gradient.
let inset = size * 0.08
let rect = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let radius = rect.width * 0.2237
let bg = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
ctx.saveGState()
ctx.addPath(bg); ctx.clip()
let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
    colors: [CGColor(red: 0.36, green: 0.34, blue: 0.93, alpha: 1),
             CGColor(red: 0.28, green: 0.23, blue: 0.75, alpha: 1)] as CFArray,
    locations: [0, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.minY), options: [])
ctx.restoreGState()

// Checklist: 3 rows, each with a checkmark + a "text line".
let w = rect.width
let midY = rect.midY
let gap = w * 0.24
let checkX = rect.minX + w * 0.22
let lineX0 = rect.minX + w * 0.36
let lineX1 = rect.maxX - w * 0.15
let lineH = w * 0.052
let s = w * 0.075                       // checkmark half-width
let opacities = [1.0, 0.86, 0.72]

func checkmark(at cx: CGFloat, _ cy: CGFloat, alpha: CGFloat) {
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: alpha))
    ctx.setLineWidth(w * 0.03)
    ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.beginPath()
    ctx.move(to: CGPoint(x: cx - 0.95 * s, y: cy - 0.05 * s))
    ctx.addLine(to: CGPoint(x: cx - 0.30 * s, y: cy - 0.65 * s))
    ctx.addLine(to: CGPoint(x: cx + 0.95 * s, y: cy + 0.70 * s))
    ctx.strokePath()
    ctx.restoreGState()
}

for (i, dy) in [gap, 0.0, -gap].enumerated() {
    let cy = midY + dy
    let a = CGFloat(opacities[i])
    checkmark(at: checkX, cy, alpha: a)
    let line = CGPath(roundedRect: CGRect(x: lineX0, y: cy - lineH / 2, width: lineX1 - lineX0, height: lineH),
                      cornerWidth: lineH / 2, cornerHeight: lineH / 2, transform: nil)
    ctx.addPath(line)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: a))
    ctx.fillPath()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
