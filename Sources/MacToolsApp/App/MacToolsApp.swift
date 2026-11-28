import AppKit
import SwiftUI

@main
struct MacToolsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            SettingsWindow(model: appDelegate.model)
        }
        .defaultSize(width: 540, height: 640)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}