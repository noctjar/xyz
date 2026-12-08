// Renders mockups/logo/xyz-app-icon-indigo.svg into the AppIcon PNGs (XYZ-013).
// Run from the repo root: swift scripts/make-app-icon.swift
import AppKit

let source = URL(fileURLWithPath: "mockups/logo/xyz-app-icon-indigo.svg")
let output = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset")
guard let svg = NSImage(contentsOf: source) else { fatalError("Cannot read \(source.path)") }

for pixels in [16, 32, 64, 128, 256, 512, 1024] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.imageInterpolation = .high
    svg.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: output.appending(path: "icon_\(pixels).png"))
}
