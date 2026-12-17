import AppKit
import DevBoxCore

extension Bundle {
    static var module: Bundle {
        guard let path = ProcessInfo.processInfo.environment["DEVBOX_PALETTE_TEST_BUNDLE"],
              let bundle = Bundle(path: path) else {
            fatalError("Missing palette test resource bundle")
        }
        return bundle
    }
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    print("PASS: \(message)")
}

func hex(_ color: CGColor?) -> String {
    guard let color, let srgb = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return "unresolved" }
    return String(format: "%02X%02X%02X",
                  Int((srgb.redComponent * 255).rounded()),
                  Int((srgb.greenComponent * 255).rounded()),
                  Int((srgb.blueComponent * 255).rounded()))
}

func hex(_ color: NSColor, in appearance: NSAppearance) -> String {
    var resolved: CGColor = color.cgColor
    appearance.performAsCurrentDrawingAppearance { resolved = color.cgColor }
    return hex(resolved)
}

/// Layer colors are frozen CGColors, so read the one the view already painted.
func layerHex(_ view: NSView) -> String { hex(view.layer?.backgroundColor) }

/// Repaints the way AppKit does when a window's appearance changes.
func repaint(_ view: NSView) { view.viewDidChangeEffectiveAppearance() }

/// Rasterizes the layer tree into a bitmap. `cacheDisplay` would skip the
/// layer's `backgroundColor`, because the window server composites it rather
/// than the view drawing it.
func render(_ view: NSView) -> CGImage? {
    guard let layer = view.layer else { return nil }
    let width = Int(view.bounds.width)
    let height = Int(view.bounds.height)
    guard width > 0, height > 0,
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    layer.render(in: context)
    return context.makeImage()
}

/// Samples a pixel from the top-left origin that a screenshot convention uses.
func pixelHex(_ image: CGImage?, x: Int, y: Int) -> String {
    guard let image else { return "unrendered" }
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return true
    }
    guard ok else { return "unrendered" }
    // Bitmap rows start at the bottom, so flip the row index.
    let row = image.height - 1 - y
    let offset = row * image.width * 4 + x * 4
    return String(format: "%02X%02X%02X", bytes[offset], bytes[offset + 1], bytes[offset + 2])
}

_ = NSApplication.shared
NSApp.setActivationPolicy(.accessory)

let dark = NSAppearance(named: .darkAqua)!
let light = NSAppearance(named: .aqua)!

// Reference values sampled from the Magpie window this palette was matched to.
expect(hex(DS.canvas, in: dark) == "1A1A1E", "Dark window background matches the reference backdrop")
expect(hex(DS.surface, in: dark) == "232327", "Dark panel background matches the reference panel")
expect(hex(DS.line, in: dark) == "2D2D32", "Dark separator matches the reference separator")
expect(hex(DS.ink, in: dark) == "EDEDF1", "Dark text matches the reference foreground")
expect(hex(DS.muted, in: dark) == "86868F", "Dark secondary text matches the reference")
expect(hex(DS.canvas, in: light) == "F5F5F9", "Light window background keeps a light counterpart")
expect(hex(DS.surface, in: light) == "FFFFFF", "Light panel stays white")

// Views only inherit an appearance from their window, so host them for real.
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
                      styleMask: [.titled], backing: .buffered, defer: false)
window.appearance = dark
window.setFrameOrigin(NSPoint(x: -4000, y: -4000))

let backdrop = SidebarBackdrop(frame: NSRect(x: 0, y: 0, width: 240, height: 520))
let panel = GroupedListBox(frame: NSRect(x: 300, y: 0, width: 400, height: 200))
window.contentView?.addSubview(backdrop)
window.contentView?.addSubview(panel)
// GroupedListBox opts out of autoresizing, so the plain content view would
// collapse it to zero unless it is laid out explicitly here.
panel.translatesAutoresizingMaskIntoConstraints = true
panel.frame = NSRect(x: 300, y: 0, width: 400, height: 200)
window.orderFront(nil)

expect(backdrop.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
       "The sidebar resolves the dark appearance from its window")
expect(layerHex(backdrop) == "1A1A1E", "Sidebar paints the window background instead of desktop vibrancy")
expect(layerHex(panel) == "232327", "List panel paints the panel background")

// The two surfaces have to stay distinguishable, otherwise lists read as flat.
expect(hex(DS.canvas, in: dark) != hex(DS.surface, in: dark),
       "Window and panel backgrounds remain distinct")

// Switching appearance has to repaint both layers, not leave the frozen dark color.
window.appearance = light
repaint(backdrop)
repaint(panel)
expect(layerHex(backdrop) == "F5F5F9", "Sidebar repaints for the light appearance")
expect(layerHex(panel) == "FFFFFF", "List panel repaints for the light appearance")

window.appearance = dark
repaint(backdrop)
repaint(panel)
expect(layerHex(backdrop) == "1A1A1E", "Sidebar repaints back to the dark appearance")

// Assigned layer colors are not proof of what reaches the screen; rasterize.
expect(pixelHex(render(backdrop), x: 20, y: 20) == "1A1A1E",
       "The sidebar rasterizes as the window background")
expect(pixelHex(render(panel), x: 20, y: 20) == "232327",
       "The list panel rasterizes as the panel background")

// Keep a preview beside the build output so the result can be eyeballed.
if let directory = ProcessInfo.processInfo.environment["DEVBOX_PALETTE_PREVIEW"] {
    try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    for (name, view) in [("sidebar", backdrop), ("panel", panel), ("backdrop-pair", backdrop)] {
        guard let image = render(view),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { continue }
        try? png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }
}

print("Palette checks passed.")
