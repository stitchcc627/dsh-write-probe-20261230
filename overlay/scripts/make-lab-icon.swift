// PocketFish Lab icon variant: draw an orange "LAB" badge over the app icon
// PNGs so the modified build is visually distinct from official Fish Pocket
// (license additional terms: own name and icon). Run on macOS before xcodegen.
import AppKit
import Foundation

let root = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "app"
let fm = FileManager.default
guard let walker = fm.enumerator(atPath: root) else { exit(0) }
var changed = 0
for case let path as String in walker {
    guard path.contains("AppIcon.appiconset"), path.hasSuffix(".png") else { continue }
    let full = (root as NSString).appendingPathComponent(path)
    guard let image = NSImage(contentsOfFile: full),
          let rep = NSBitmapImageRep(data: image.tiffRepresentation ?? Data()) else { continue }
    let w = CGFloat(rep.pixelsWide), h = CGFloat(rep.pixelsHigh)
    guard w >= 60 else { continue }
    let out = NSImage(size: NSSize(width: w, height: h))
    out.lockFocus()
    image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
    // Orange badge, bottom-right.
    let badgeW = w * 0.52, badgeH = h * 0.24
    let badge = NSRect(x: w - badgeW - w * 0.04, y: h * 0.04, width: badgeW, height: badgeH)
    NSColor.systemOrange.setFill()
    NSBezierPath(roundedRect: badge, xRadius: badgeH / 2, yRadius: badgeH / 2).fill()
    let text = "LAB" as NSString
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.boldSystemFont(ofSize: badgeH * 0.62),
        .foregroundColor: NSColor.white,
    ]
    let size = text.size(withAttributes: attrs)
    text.draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2),
              withAttributes: attrs)
    out.unlockFocus()
    if let tiff = out.tiffRepresentation,
       let bitmap = NSBitmapImageRep(data: tiff),
       let png = bitmap.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: full))
        changed += 1
    }
}
print("lab icon badge applied to \(changed) png(s)")
