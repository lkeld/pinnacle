import Cocoa

class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowManager: WindowManager?
    
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        windowManager = WindowManager()
        windowManager?.showOnboardingIfNeeded()
        print("AppDelegate: WindowManager initialized")
    }
    
    func applicationWillTerminate(_ aNotification: Notification) {
        // Clean up resources if needed
    }
    
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }
}
