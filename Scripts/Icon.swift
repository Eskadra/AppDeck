import AppKit
let size = 512
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: a)
}
let rect = CGRect(x: 20, y: 20, width: 472, height: 472)
let shape = CGPath(roundedRect: rect, cornerWidth: 110, cornerHeight: 110, transform: nil)
ctx.saveGState()
ctx.addPath(shape); ctx.clip()
let gradient = CGGradient(colorsSpace: space, colors: [color(0.10, 0.12, 0.29), color(0.28, 0.17, 0.53), color(0.16, 0.38, 0.73)] as CFArray, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 60, y: 35), end: CGPoint(x: 440, y: 490), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
ctx.restoreGState()
ctx.addPath(shape); ctx.setStrokeColor(color(0.68,0.75,1,0.48)); ctx.setLineWidth(4); ctx.strokePath()
for row in 0..<3 { for col in 0..<3 {
    let y = CGFloat(132 + row * 87), x = CGFloat(132 + col * 87)
    let tile = CGPath(roundedRect: CGRect(x: x, y: y, width: 74, height: 74), cornerWidth: 19, cornerHeight: 19, transform: nil)
    ctx.setFillColor(row == 2 && col == 2 ? color(0.55, 0.85, 1) : color(0.88, 0.92, 1, CGFloat(0.53 + Double(row + col) * 0.08)))
    ctx.addPath(tile); ctx.fillPath()
} }
let image = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
