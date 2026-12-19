import AppKit

// Renders the MusicApp icon (1024x1024 PNG): a near-black gradient, one
// bold white eighth note, and a slim cyan bar as the only accent.
// Run on the macOS build runner before XcodeGen generates the project:
//   swift Tools/render_icon.swift
// The PNG is a build artifact and is intentionally not committed.
//
// Unified-app note: this is the MusicApp icon, kept provisionally for
// the combined app. The standalone script's widget-payload decoding
// was dropped along with the widget extension.

let size = 1024
let out = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "Sources/MusicApp/Assets.xcassets/AppIcon.appiconset/icon-1024.png"

guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0),
      let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
    FileHandle.standardError.write("failed to create bitmap context\n".data(using: .utf8)!)
    exit(1)
}
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = ctx

let bounds = NSRect(x: 0, y: 0, width: size, height: size)
let gradient = NSGradient(colors: [
    NSColor(calibratedRed: 0.09, green: 0.09, blue: 0.13, alpha: 1),
    NSColor(calibratedRed: 0.02, green: 0.02, blue: 0.04, alpha: 1),
])
gradient?.draw(in: bounds, angle: -90)

// Eighth note. Apple Symbols carries the glyph for sure; fall back to the
// system font (CoreText substitutes a covering font either way).
let font = NSFont(name: "Apple Symbols", size: 600)
    ?? NSFont.systemFont(ofSize: 600, weight: .bold)
let glyph = "♪" as NSString
let attrs: [NSAttributedString.Key: Any] = [
    .font: font,
    .foregroundColor: NSColor.white,
]
let gs = glyph.size(withAttributes: attrs)
glyph.draw(
    at: NSPoint(x: (CGFloat(size) - gs.width) / 2,
                y: (CGFloat(size) - gs.height) / 2 + 30),
    withAttributes: attrs
)

// Slim cyan accent bar under the note.
let barW: CGFloat = 220, barH: CGFloat = 26
let bar = NSRect(x: (CGFloat(size) - barW) / 2, y: 118, width: barW, height: barH)
NSColor(calibratedRed: 0.15, green: 0.85, blue: 1.0, alpha: 1).setFill()
NSBezierPath(roundedRect: bar, xRadius: barH / 2, yRadius: barH / 2).fill()

ctx.flushGraphics()
NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    FileHandle.standardError.write("failed to encode PNG\n".data(using: .utf8)!)
    exit(1)
}
try png.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")

// NOTE (unified app): the standalone MusicApp version of this script
// also materialized the Live Activity widget's mask font and rotation
// images from Fonts/*.b64. The widget extension was dropped in the
// unification, so that part is intentionally not carried over.

