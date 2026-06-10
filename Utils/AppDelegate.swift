import Cocoa

class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowManager: WindowManager?
    
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        setbuf(stdout, nil) // logs are tiny; unbuffered means they survive a kill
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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            windowManager?.handleReopen()
        }
        return false
    }
}
