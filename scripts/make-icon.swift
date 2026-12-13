import AppKit

let output = CommandLine.arguments.dropFirst().first ?? "icon.png"
let pixels = 1024
let image = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)

let background = NSRect(x: 100, y: 100, width: 824, height: 824)
NSColor(srgbRed: 0.06, green: 0.16, blue: 0.17, alpha: 1).setFill()
NSBezierPath(roundedRect: background, xRadius: 185, yRadius: 185).fill()

NSColor(srgbRed: 0.54, green: 0.95, blue: 0.81, alpha: 1).setStroke()
let frame = NSBezierPath(roundedRect: NSRect(x: 258, y: 298, width: 508, height: 416),
                         xRadius: 64, yRadius: 64)
frame.lineWidth = 34
frame.stroke()

let topBar = NSBezierPath()
topBar.move(to: NSPoint(x: 270, y: 609))
topBar.line(to: NSPoint(x: 754, y: 609))
topBar.lineWidth = 31
topBar.stroke()

NSColor(srgbRed: 0.98, green: 0.75, blue: 0.33, alpha: 1).setFill()
let cursor = NSBezierPath()
cursor.move(to: NSPoint(x: 512, y: 548))
cursor.line(to: NSPoint(x: 607, y: 451))
cursor.line(to: NSPoint(x: 553, y: 451))
cursor.line(to: NSPoint(x: 553, y: 383))
cursor.line(to: NSPoint(x: 471, y: 383))
cursor.line(to: NSPoint(x: 471, y: 451))
cursor.line(to: NSPoint(x: 417, y: 451))
cursor.close()
cursor.fill()

NSGraphicsContext.restoreGraphicsState()
try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
