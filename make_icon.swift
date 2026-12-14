import AppKit
let out = CommandLine.arguments[1]
let set = out + "/AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for s in [16, 32, 64, 128, 256, 512, 1024] {
    let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { r in
        let inset = r.insetBy(dx: r.width * 0.1, dy: r.height * 0.1)
        let path = NSBezierPath(roundedRect: inset, xRadius: inset.width * 0.22, yRadius: inset.width * 0.22)
        NSGradient(colors: [NSColor(red: 0.10, green: 0.45, blue: 0.95, alpha: 1), NSColor(red: 0.05, green: 0.20, blue: 0.55, alpha: 1)])!.draw(in: path, angle: -90)
        let cfg = NSImage.SymbolConfiguration(pointSize: r.width * 0.5, weight: .semibold).applying(.init(paletteColors: [.white]))
        if let sym = NSImage(systemSymbolName: "fan.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
            let sz = sym.size
            sym.draw(in: NSRect(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2, width: sz.width, height: sz.height))
        }
        return true
    }
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    let png = rep.representation(using: .png, properties: [:])!
    let names = s == 1024 ? ["icon_512x512@2x"] : ["icon_\(s)x\(s)"] + (s >= 32 ? ["icon_\(s/2)x\(s/2)@2x"] : [])
    for n in names { try! png.write(to: URL(fileURLWithPath: "\(set)/\(n).png")) }
}
