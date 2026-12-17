import AppKit

// Explicit entry point: wire the delegate manually (no main nib in this bundle).
let app = NSApplication.shared
let delegate = DevBoxApp.shared
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
