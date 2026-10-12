import AppKit

let size = NSSize(width: 1024, height: 1024)
let image = NSImage(size: size)
image.lockFocus()

let background = NSBezierPath(roundedRect: NSRect(x: 72, y: 72, width: 880, height: 880), xRadius: 210, yRadius: 210)
NSColor(calibratedRed: 0.055, green: 0.067, blue: 0.085, alpha: 1).setFill()
background.fill()

let accent = NSBezierPath(roundedRect: NSRect(x: 112, y: 112, width: 800, height: 800), xRadius: 174, yRadius: 174)
NSColor(calibratedRed: 0.12, green: 0.15, blue: 0.19, alpha: 1).setFill()
accent.fill()

let paragraph = NSMutableParagraphStyle()
paragraph.alignment = .center
let attributes: [NSAttributedString.Key: Any] = [
    .font: NSFont.monospacedSystemFont(ofSize: 310, weight: .bold),
    .foregroundColor: NSColor(calibratedRed: 0.31, green: 0.83, blue: 0.54, alpha: 1),
    .paragraphStyle: paragraph
]
">_".draw(in: NSRect(x: 100, y: 315, width: 824, height: 390), withAttributes: attributes)

image.unlockFocus()
guard let tiff = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
