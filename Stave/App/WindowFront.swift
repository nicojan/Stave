import AppKit

extension NSWindow {
    /// Puts the window where the user can see and answer it, wherever Stave was: hidden, behind another app, or the window in the Dock.
    func bringToUser() {
        NSApp.unhide(nil)
        NSApp.activate()
        if isMiniaturized { deminiaturize(nil) }
        makeKeyAndOrderFront(nil)
    }
}
