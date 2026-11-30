import AppKit

/// Lifecycle hooks for the menu-bar-only app.
///
/// MacTools is deliberately an `LSUIElement` product: it lives in the menu bar and
/// never shows a Dock icon. The packaged `.app` gets this from `Info.plist`, and
/// `setActivationPolicy(.accessory)` reproduces it when the executable is run
/// straight from `swift run`.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// One model for both the settings window and the menu bar item. Created here so the
    /// `NSStatusItem` can be installed as soon as the app finishes launching, before any scene
    /// is opened.
    let model = AppModel()

    private var menuBar: MenuBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // Repair the launch agent before anything else: after an in-place upgrade the stored
        // preference is still true but the agent may be missing or point at the old bundle path.
        LoginItemController.reconcile()
        let controller = MenuBarController(model: model)
        controller.start()
        menuBar = controller
    }

    /// Closing the settings window must not quit the driver.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Re-opening the app brings the settings window back.
    ///
    /// With the menu bar item hidden there is otherwise no way in: this is an accessory app with
    /// no Dock icon, so double-clicking it in Finder or running `open -a MacTools` has to do
    /// something. Both selectors are tried because the one SwiftUI answers to changed name
    /// between releases.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        if !sender.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            sender.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
        // The selectors above no longer resolve on current macOS, so an already created but
        // closed Settings window has to be ordered front explicitly.
        if let window = sender.windows.first(where: { $0.styleMask.contains(.titled) && $0.frame.width >= 500 }) {
            window.makeKeyAndOrderFront(nil)
            sender.activate(ignoringOtherApps: true)
        }
        return true
    }
}
