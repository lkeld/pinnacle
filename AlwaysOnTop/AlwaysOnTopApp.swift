import SwiftUI

@main
struct AlwaysOnTopApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        // macOS opens this scene when the running app is reopened from Finder;
        // an EmptyView here shipped as a blank "Settings" window in v1.0.0
        Settings {
            SettingsView()
        }
    }
}

