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
        windowManager?.rememberPinsForQuit()
    }
    
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Not gated on hasVisibleWindows: a mirror or toast counts as a visible
        // window, and reopening from Finder would then do nothing at all
        windowManager?.handleReopen()
        return false
    }
}
