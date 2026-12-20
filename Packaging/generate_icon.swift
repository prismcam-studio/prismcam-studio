import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Generates a crisp native macOS 1024x1024 app icon for PrismCam Studio.
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.png"
let size = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: size * 4,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fatalError("Failed to create CGContext")
}

let rect = CGRect(x: 0, y: 0, width: size, height: size)
let insetRect = rect.insetBy(dx: 72, dy: 72)
let rounded = CGPath(roundedRect: insetRect, cornerWidth: 196, cornerHeight: 196, transform: nil)

// Background gradient
ctx.saveGState()
ctx.addPath(rounded)
ctx.clip()
let bgColors = [
    CGColor(red: 0.07, green: 0.10, blue: 0.18, alpha: 1),
    CGColor(red: 0.04, green: 0.05, blue: 0.10, alpha: 1)
] as CFArray
if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0, 1]) {
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: CGFloat(size)), end: CGPoint(x: CGFloat(size), y: 0), options: [])
}

// Subtle cyan/violet ambient glow
let glowColors = [
    CGColor(red: 0.20, green: 0.56, blue: 1.0, alpha: 0.35),
    CGColor(red: 0.60, green: 0.22, blue: 0.96, alpha: 0.0)
] as CFArray
if let radial = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0, 1]) {
    ctx.drawRadialGradient(radial, startCenter: CGPoint(x: 512, y: 560), startRadius: 40, endCenter: CGPoint(x: 512, y: 512), endRadius: 420, options: [])
}
ctx.restoreGState()

// Outer lens ring
let center = CGPoint(x: 512, y: 512)
ctx.setLineWidth(30)
ctx.setStrokeColor(CGColor(red: 0.25, green: 0.62, blue: 1.0, alpha: 0.92))
ctx.strokeEllipse(in: CGRect(x: center.x - 250, y: center.y - 250, width: 500, height: 500))

// Inner glass barrel
let lensGradColors = [
    CGColor(red: 0.16, green: 0.38, blue: 0.85, alpha: 0.95),
    CGColor(red: 0.45, green: 0.18, blue: 0.78, alpha: 0.95),
    CGColor(red: 0.06, green: 0.08, blue: 0.16, alpha: 1.0)
] as CFArray
ctx.saveGState()
ctx.addEllipse(in: CGRect(x: center.x - 190, y: center.y - 190, width: 380, height: 380))
ctx.clip()
if let lensGrad = CGGradient(colorsSpace: colorSpace, colors: lensGradColors, locations: [0, 0.55, 1]) {
    ctx.drawLinearGradient(lensGrad, start: CGPoint(x: 320, y: 700), end: CGPoint(x: 700, y: 320), options: [])
}
ctx.restoreGState()

// Aperture core + prism reflection
ctx.setFillColor(CGColor(red: 0.03, green: 0.04, blue: 0.08, alpha: 0.92))
ctx.fillEllipse(in: CGRect(x: center.x - 95, y: center.y - 95, width: 190, height: 190))

ctx.setFillColor(CGColor(red: 0.38, green: 0.84, blue: 1.0, alpha: 0.85))
ctx.fillEllipse(in: CGRect(x: center.x - 58, y: center.y + 18, width: 54, height: 54))

ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.55))
ctx.fillEllipse(in: CGRect(x: center.x + 16, y: center.y - 44, width: 22, height: 22))

// Live tally indicator dot
ctx.setFillColor(CGColor(red: 1.0, green: 0.25, blue: 0.28, alpha: 1.0))
ctx.fillEllipse(in: CGRect(x: 745, y: 745, width: 64, height: 64))

// Border highlight
ctx.setLineWidth(8)
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
ctx.addPath(rounded)
ctx.strokePath()

guard let image = ctx.makeImage() else { fatalError("Failed to create CGImage") }
let url = URL(fileURLWithPath: outPath)
guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fatalError("Failed to create destination")
}
CGImageDestinationAddImage(dest, image, nil)
CGImageDestinationFinalize(dest)
print("Generated icon at \(outPath)")
