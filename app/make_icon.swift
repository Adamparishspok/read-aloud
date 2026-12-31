// Draws the app icon: usage  swift make_icon.swift out.png
import Cocoa

let size = 1024.0
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let inset = 100.0
let plate = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let shape = NSBezierPath(roundedRect: plate, xRadius: 185, yRadius: 185)
NSGradient(starting: NSColor(srgbRed: 0.24, green: 0.50, blue: 0.92, alpha: 1),
           ending: NSColor(srgbRed: 0.09, green: 0.29, blue: 0.66, alpha: 1))!.draw(in: shape, angle: -90)

// Sound bars
let heights: [Double] = [0.22, 0.44, 0.70, 0.36, 0.56, 0.26]
let barW = 62.0, gap = 44.0
let total = Double(heights.count) * barW + Double(heights.count - 1) * gap
var x = (size - total) / 2
NSColor.white.setFill()
for h in heights {
    let barH = h * plate.height
    NSBezierPath(roundedRect: NSRect(x: x, y: (size - barH) / 2, width: barW, height: barH),
                 xRadius: barW / 2, yRadius: barW / 2).fill()
    x += barW + gap
}
NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
