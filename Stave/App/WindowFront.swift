import AppKit

extension NSWindow {
    /// Puts the window where the user can see and answer it, wherever Stave was: hidden, behind another app, or the window in the Dock.
    func bringToUser() {
        NSApp.unhide(nil)
        NSApp.activate()
        if isMiniaturized { deminiaturize(nil) }
        makeKeyAndOrderFront(nil)
        // macOS may refuse to bring an app forward over the one in use; the Dock icon then says something waits.
        if !NSApp.isActive { NSApp.requestUserAttention(.criticalRequest) }
    }
}
