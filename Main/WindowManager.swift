import Cocoa
import AppKit
import SwiftUI
import KeyboardShortcuts
import ScreenCaptureKit
import ServiceManagement

// Private but long-stable AX-to-window-server bridge; the only way to get the
// CGWindowID that ScreenCaptureKit needs from an AXUIElement
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

class WindowManager {
    var runningApps: [NSRunningApplication] = []
    var selectedAppName: String?
    var statusText: String = "Select an app to begin"

    private var selectedApp: NSRunningApplication?
    private var isPinned: Bool = false
    private var statusItem: NSStatusItem?
    private var statusMenu = NSMenu()
    private var pickerPopover: NSPopover?
    private var pinTimer: Timer?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var onboardingCloseObserver: Any?
    private var appSelectionWindow: NSWindow?
    private var toastWindow: NSWindow?
    private let pinCheckInterval: TimeInterval = 0.5 // Check pinning every 0.5 seconds
    private let defaults = UserDefaults.standard
    private let themeManager = ThemeManager.shared
    private var pinOverlay: PinOverlay?
    private var pinnedWindow: AXUIElement?
    private var ineffectiveRaises = 0
    private var requestedScreenCapture = false

    init() {
        print("WindowManager initialized, AX trusted: \(AXIsProcessTrusted())")
        if defaults.string(forKey: "pinStyle") == nil, defaults.bool(forKey: "ghostPinMode") {
            defaults.set("ghost", forKey: "pinStyle")
        }
        setupStatusBarItem()
        setupAppTerminationObserver()
        updateRunningApps()
        setupKeyboardShortcut()
        restoreLastPinnedApp()
    }

    // Restore last pinned app if persistence is enabled
    private func restoreLastPinnedApp() {
        guard defaults.bool(forKey: "isAppPersistenceEnabled"),
              let bundleID = defaults.string(forKey: "lastPinnedAppBundleID") else {
            print("No persisted app to restore or persistence disabled")
            return
        }

        // Find the app in running applications
        if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
           app.activationPolicy == .regular,
           app.bundleIdentifier != NSRunningApplication.current.bundleIdentifier {
            selectedApp = app
            selectedAppName = app.localizedName
            statusText = "Selected: \(selectedAppName ?? "Unknown")"
            print("Restoring persisted app: \(selectedAppName ?? "Unknown") (Bundle ID: \(bundleID))")

            // Attempt to pin the app if Accessibility permissions are granted
            if AXIsProcessTrusted() {
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                if let window = getAccessibleWindow(from: axApp) {
                    togglePinState(for: window) // Pins the app
                    showPinNotification()
                } else {
                    statusText = "Error: Cannot access window of persisted app"
                    print("Restore failed: Cannot access window")
                }
            } else {
                statusText = "Error: Accessibility permissions required for persisted app"
                print("Restore failed: Accessibility permissions not granted")
            }
        } else {
            // Clear persisted data if the app is not running
            defaults.removeObject(forKey: "lastPinnedAppBundleID")
            print("Persisted app not running or invalid: \(bundleID)")
        }

        updateStatusBarItem()
        updateMenuItems()
    }

    // Setup keyboard shortcut listener
    private func setupKeyboardShortcut() {
        KeyboardShortcuts.onKeyUp(for: .pinAppShortcut) { [weak self] in
            guard let self = self else { return }
            if self.isPinned {
                self.unpinCurrentApp()
                self.closePicker()
            } else if self.appSelectionWindow != nil || self.pickerPopover?.isShown == true {
                self.closePicker()
                print("App selection closed via shortcut")
            } else {
                // Show popup to select a new app
                self.showAppSelectionPopup()
            }
        }
        print("Keyboard shortcut listener set up for pinAppShortcut")
    }

    private func unpinCurrentApp() {
        guard let app = selectedApp, AXIsProcessTrusted() else { return }
        let window = pinnedWindow ?? getAccessibleWindow(from: AXUIElementCreateApplication(app.processIdentifier))
        if let window {
            togglePinState(for: window)
            showUnpinNotification()
        } else {
            statusText = "Error: Cannot access window"
            print("Unpin failed: Error accessing window")
        }
    }

    // Standard (pinnable) windows of an app with their titles, for the picker
    func standardWindows(for app: NSRunningApplication) -> [PinnableWindow] {
        guard AXIsProcessTrusted() else { return [] }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return [] }
        return windows.compactMap { window in
            var subroleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subroleRef)
            guard (subroleRef as? String) == kAXStandardWindowSubrole as String else { return nil }
            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef)
            let title = (titleRef as? String) ?? ""
            var windowID: CGWindowID = 0
            _AXUIElementGetWindow(window, &windowID)
            return PinnableWindow(element: window, windowID: windowID, title: title.isEmpty ? (app.localizedName ?? "Untitled window") : title)
        }
    }

    // Shared by the shortcut popup and the menu bar popover; window nil means
    // pin the app's frontmost window
    private func pin(app: NSRunningApplication, window: AXUIElement?) {
        appSelected(app.localizedName)
        selectedApp = app
        guard AXIsProcessTrusted() else {
            statusText = "Error: Accessibility permissions required"
            print("Pin failed: Accessibility permissions not granted")
            // A pin that silently does nothing reads as a broken app
            showOnboarding()
            return
        }
        let target = window ?? getAccessibleWindow(from: AXUIElementCreateApplication(app.processIdentifier))
        if let target {
            togglePinState(for: target)
            showPinNotification()
        } else {
            statusText = "Error: Cannot access window"
            print("Pin failed: Error accessing window")
        }
    }

    private func closePicker() {
        appSelectionWindow?.close()
        appSelectionWindow = nil
        pickerPopover?.close()
        pickerPopover = nil
    }

    // Show popup for app selection
    private func showAppSelectionPopup() {
        // Refresh so apps launched after AlwaysOnTop show up in the list
        updateRunningApps()

        // Close existing app selection window if open
        if let window = appSelectionWindow {
            window.close()
            appSelectionWindow = nil
        }

        // Chromeless glass card: content extends under a hidden title bar
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 320),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.title = "Select App to Pin"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.identifier = NSUserInterfaceItemIdentifier("appSelectionPopup")
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear // Transparent to allow glass effect

        let contentView = AppSelectionView(
            apps: runningApps,
            windowsFor: { [weak self] app in self?.standardWindows(for: app) ?? [] },
            onPick: { [weak self] app, axWindow in
                self?.pin(app: app, window: axWindow)
                self?.closePicker()
            },
            onCancel: { [weak self] in self?.closePicker() },
            onOpenSettings: { [weak self] in
                self?.closePicker()
                self?.openSettingsWindow()
            }
        )
        .environmentObject(themeManager) // Pass ThemeManager to the view

        window.contentView = NSHostingView(rootView: contentView)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        appSelectionWindow = window

        print("App selection popup opened")
    }

    // Picker anchored to the menu bar icon, for mouse-first pinning
    private func togglePickerPopover() {
        if let popover = pickerPopover, popover.isShown {
            closePicker()
            return
        }
        updateRunningApps()

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 400, height: 440)
        let contentView = AppSelectionView(
            apps: runningApps,
            windowsFor: { [weak self] app in self?.standardWindows(for: app) ?? [] },
            onPick: { [weak self] app, axWindow in
                self?.pin(app: app, window: axWindow)
                self?.closePicker()
            },
            onCancel: { [weak self] in self?.closePicker() },
            onOpenSettings: { [weak self] in
                self?.closePicker()
                self?.openSettingsWindow()
            }
        )
        .environmentObject(themeManager)
        popover.contentViewController = NSHostingController(rootView: contentView)

        guard let button = statusItem?.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // Same identifier as the popup window so the picker's key monitor applies
        popover.contentViewController?.view.window?.identifier = NSUserInterfaceItemIdentifier("appSelectionPopup")
        NSApp.activate(ignoringOtherApps: true)
        pickerPopover = popover

        print("Picker popover opened")
    }

    // Show unpin notification
    private func showUnpinNotification() {
        showToast(pinned: false)
    }

    private func showPinNotification() {
        showToast(pinned: true)
    }

    private func showToast(pinned: Bool) {
        toastWindow?.close()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 80),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.level = .screenSaver // High level to ensure visibility
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.hasShadow = false

        let contentView = PinToast(pinned: pinned)
            .environmentObject(themeManager)
        window.contentView = NSHostingView(rootView: contentView)
        window.makeKeyAndOrderFront(nil)

        toastWindow = window

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            // A newer toast may own the window by now
            guard self?.toastWindow === window else { return }
            self?.toastWindow?.close()
            self?.toastWindow = nil
        }

        print("Toast shown: \(pinned ? "pinned" : "unpinned")")
    }

    // Update list of running applications
    func updateRunningApps() {
        runningApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != NSRunningApplication.current.bundleIdentifier }
        if let currentAppName = selectedAppName, !runningApps.contains(where: { $0.localizedName == currentAppName }) {
            selectedApp = nil
            selectedAppName = nil
            isPinned = false
        pinnedWindow = nil
            pinnedWindow = nil
            statusText = "Select an app to begin"
            defaults.removeObject(forKey: "lastPinnedAppBundleID")
            stopPinTimer()
            updateStatusBarItem()
        }
        updateMenuItems()
        print("Updated running apps: \(runningApps.map { $0.localizedName ?? "Unknown" })")
    }

    // Handle app selection
    func appSelected(_ appName: String?) {
        guard let appName = appName, let app = runningApps.first(where: { $0.localizedName == appName }) else {
            selectedApp = nil
            selectedAppName = nil
            isPinned = false
        pinnedWindow = nil
            pinnedWindow = nil
            statusText = "Select an app to begin"
            defaults.removeObject(forKey: "lastPinnedAppBundleID")
            stopPinTimer()
            updateStatusBarItem()
            updateMenuItems()
            print("No app selected or invalid selection")
            return
        }
        selectedApp = app
        selectedAppName = appName
        isPinned = false
        pinnedWindow = nil
        statusText = "Selected: \(appName)"
        stopPinTimer()
        updateStatusBarItem()
        updateMenuItems()
        print("Selected app: \(appName)")
    }

    // Manual toggle for pinning
    func manualTogglePin() {
        guard let app = selectedApp, let pid = app.processIdentifier as pid_t? else {
            statusText = "Error: No app selected"
            print("Manual toggle failed: No app selected")
            updateMenuItems()
            return
        }

        guard AXIsProcessTrusted() else {
            statusText = "Error: Accessibility permissions required"
            print("Manual toggle failed: Accessibility permissions not granted")
            updateMenuItems()
            return
        }

        let window = (isPinned ? pinnedWindow : nil) ?? getAccessibleWindow(from: AXUIElementCreateApplication(pid))
        if let window {
            togglePinState(for: window)
            if isPinned {
                showPinNotification() // Show pin notification for manual pin
            } else {
                showUnpinNotification() // Show unpin notification for manual unpin
            }
        } else {
            statusText = "Error: Cannot access window"
            print("Manual toggle failed: Error accessing window")
            updateMenuItems()
        }
    }

    // Get accessible window (try focused window, then fall back to main or first window)
    private func getAccessibleWindow(from axApp: AXUIElement) -> AXUIElement? {
        // Try focused window
        var focusedWindow: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedWindow)
        if error == .success, let window = focusedWindow as! AXUIElement? {
            return window
        }
        print("Failed to access focused window, error: \(error)")

        // Try main window
        var mainWindow: CFTypeRef?
        let errorMain = AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &mainWindow)
        if errorMain == .success, let window = mainWindow as! AXUIElement? {
            return window
        }
        print("Failed to access main window, error: \(errorMain)")

        // Try first window from windows list
        var windows: CFTypeRef?
        let errorWindows = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windows)
        if errorWindows == .success, let windowList = windows as? [AXUIElement], let firstWindow = windowList.first {
            return firstWindow
        }
        print("Failed to access windows list, error: \(errorWindows)")

        return nil
    }

    // Setup status bar item
    private func setupStatusBarItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            // Layer-stack glyph matches the app icon's lifted-window mark
            let systemIcon = NSImage(systemSymbolName: "square.3.layers.3d.top.filled", accessibilityDescription: "Pinnacle")
            systemIcon?.isTemplate = true // Allows the icon to respect the system's dark/light mode
            systemIcon?.size = NSSize(width: 18, height: 18) // Set the size of the icon
            button.image = systemIcon
            button.title = "" // Remove the text title
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        } else {
            print("Failed to create status bar item button")
        }
        updateMenuItems()
        print("Status bar item setup completed, statusItem: \(String(describing: statusItem))")
    }

    // Left click mirrors the shortcut (pick or unpin); right click shows the menu
    @objc private func statusItemClicked() {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            statusItem?.menu = statusMenu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil // keep left clicks reaching the action
        } else if isPinned {
            unpinCurrentApp()
        } else {
            togglePickerPopover()
        }
    }

    // Update status bar menu items
    private func updateMenuItems() {
        let menu = NSMenu()

        // App selection submenu
        let selectAppMenuItem = NSMenuItem(title: "Select Application", action: nil, keyEquivalent: "")
        let appMenu = NSMenu()
        let noneItem = NSMenuItem(title: "None", action: #selector(selectApp(_:)), keyEquivalent: "")
        noneItem.target = self
        noneItem.representedObject = nil
        noneItem.state = selectedAppName == nil ? NSControl.StateValue.on : NSControl.StateValue.off
        noneItem.image = NSImage(systemSymbolName: "circle", accessibilityDescription: "No Application Selected")
        appMenu.addItem(noneItem)

        for app in runningApps {
            if let appName = app.localizedName {
                let menuItem = NSMenuItem(title: appName, action: #selector(selectApp(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.representedObject = appName
                menuItem.state = appName == selectedAppName ? NSControl.StateValue.on : NSControl.StateValue.off
                menuItem.image = NSImage(systemSymbolName: appName == selectedAppName ? "checkmark.circle.fill" : "circle", accessibilityDescription: "Select Application")
                appMenu.addItem(menuItem)
            }
        }
        selectAppMenuItem.submenu = appMenu
        selectAppMenuItem.image = NSImage(systemSymbolName: "app", accessibilityDescription: "Select Application")
        menu.addItem(selectAppMenuItem)

        // Toggle pin
        let togglePinItem = NSMenuItem(title: "Toggle Window Pin", action: #selector(togglePin(_:)), keyEquivalent: "p")
        togglePinItem.target = self
        togglePinItem.isEnabled = selectedAppName != nil
        togglePinItem.image = NSImage(systemSymbolName: "windowpin", accessibilityDescription: "Toggle Window Pin")
        menu.addItem(togglePinItem)

        // Status text
        let statusMenuItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        statusMenuItem.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Status")
        menu.addItem(statusMenuItem)

        // Settings
        let settingsMenuItem = NSMenuItem(title: "Preferences", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsMenuItem.target = self
        settingsMenuItem.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Preferences")
        menu.addItem(settingsMenuItem)

        // Setup guide
        let setupMenuItem = NSMenuItem(title: "Setup Guide", action: #selector(openOnboarding), keyEquivalent: "")
        setupMenuItem.target = self
        setupMenuItem.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Setup Guide")
        menu.addItem(setupMenuItem)

        // Separator
        menu.addItem(.separator())

        // Refresh apps
        let refreshAppsItem = NSMenuItem(title: "Refresh Applications", action: #selector(refreshApps), keyEquivalent: "r")
        refreshAppsItem.target = self
        refreshAppsItem.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "Refresh Applications")
        menu.addItem(refreshAppsItem)

        // Quit
        let quitItem = NSMenuItem(title: "Quit Application", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: "Quit Application")
        menu.addItem(quitItem)

        // Held for right-click only; assigning it to the status item permanently
        // would swallow the left-click action
        statusMenu = menu
        print("Menu items updated")
    }

    // Setup is incomplete on first run or when a required permission is
    // missing (e.g. revoked, or the binary changed)
    private var setupIncomplete: Bool {
        let completed = defaults.bool(forKey: "hasCompletedOnboarding")
        let needsAccessibility = !Permissions.accessibilityGranted
        let needsScreenRecording = Permissions.screenRecordingRequired
            && !Permissions.screenRecordingGranted
            && !defaults.bool(forKey: "skippedScreenRecording")
        return !completed || needsAccessibility || needsScreenRecording
    }

    func showOnboardingIfNeeded() {
        guard setupIncomplete else { return }
        showOnboarding()
    }

    // Reopening a menu-bar app from Finder must do something visible
    func handleReopen() {
        if setupIncomplete {
            showOnboarding()
        } else {
            openSettingsWindow()
        }
    }

    func showOnboarding() {
        if let window = onboardingWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 600),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.title = "Welcome to Pinnacle"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear

        let contentView = OnboardingView { [weak self] in
            self?.onboardingWindow?.close()
        }
        window.contentView = NSHostingView(rootView: contentView)

        // Show a Dock icon while onboarding is up so the window stays findable;
        // drop back to menu-bar-only the moment it closes
        NSApp.setActivationPolicy(.regular)
        onboardingCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            NSApp.setActivationPolicy(.accessory)
            self?.onboardingWindow = nil
            if let observer = self?.onboardingCloseObserver {
                NotificationCenter.default.removeObserver(observer)
                self?.onboardingCloseObserver = nil
            }
        }

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow = window

        print("Onboarding window opened")
    }

    @objc private func openOnboarding() {
        showOnboarding()
    }

    // Open settings window
    @objc func openSettingsWindow() {
        // Close existing settings window if open
        if let window = settingsWindow {
            window.close()
            settingsWindow = nil
        }

        // Branded chromeless card, same treatment as onboarding
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 700),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.title = "Pinnacle Settings"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.level = .normal
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear

        // Set up SwiftUI content
        let contentView = SettingsView()
            .environmentObject(themeManager) // Pass ThemeManager
        window.contentView = NSHostingView(rootView: contentView)

        // Show window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window

        print("Settings window opened")
    }

    // Handle app selection from menu
    @objc private func selectApp(_ sender: NSMenuItem) {
        let appName = sender.representedObject as? String
        appSelected(appName)
    }

    // Handle toggle pin from menu
    @objc private func togglePin(_ sender: NSMenuItem) {
        manualTogglePin()
    }

    // Refresh app list
    @objc private func refreshApps() {
        updateRunningApps()
    }

    // Update status bar
    private func updateStatusBarItem() {
        if let button = statusItem?.button {
            // No title: a square status item clips text to a stray glyph; the
            // filled/outline icon carries the pinned state
            button.image = NSImage(systemSymbolName: isPinned ? "square.3.layers.3d.top.filled" : "square.3.layers.3d", accessibilityDescription: "Pinnacle")
        } else {
            print("Cannot update status bar item: button is nil")
        }
    }

    // Start pin timer to enforce pinned state
    private func startPinTimer() {
        stopPinTimer()
        pinTimer = Timer.scheduledTimer(withTimeInterval: pinCheckInterval, repeats: true) { [weak self] _ in
            guard let self = self, self.isPinned, let app = self.selectedApp, let pid = app.processIdentifier as pid_t? else { return }
            // Enforce the window the user chose, not whatever the app focuses later
            guard let currentWindow = self.pinnedWindow ?? self.getAccessibleWindow(from: AXUIElementCreateApplication(pid)) else {
                self.statusText = "Error: Cannot access window"
                print("Pin timer: Cannot access window")
                self.updateMenuItems()
                return
            }
            // Raise without activating so keyboard focus stays where the user is working (issue #3)
            if self.isWindowObscured(currentWindow, ownerPID: pid) {
                self.raiseWindow(currentWindow)
                // macOS 26 accepts the raise but does nothing: still obscured
                // next tick. After a few of those, switch to mirroring for good.
                self.ineffectiveRaises += 1
                if self.ineffectiveRaises >= 3 {
                    self.defaults.set(true, forKey: "raiseIneffective")
                    self.startOverlayFallback(for: currentWindow, ownerPID: pid)
                }
            } else {
                self.ineffectiveRaises = 0
            }
        }
    }

    // Stop pin timer
    private func stopPinTimer() {
        pinTimer?.invalidate()
        pinTimer = nil
    }

    // Toggle pinning state
    private func togglePinState(for window: AXUIElement) {
        if !isPinned {
            // Pin
            raiseWindow(window)
            isPinned = true
            pinnedWindow = window
            statusText = "Status: Pinned"
            // Activate once so the pinned window comes forward; the pin timer never activates again
            selectedApp?.activate(options: [.activateAllWindows])
            if let bundleID = selectedApp?.bundleIdentifier {
                defaults.set(bundleID, forKey: "lastPinnedAppBundleID")
                print("Saved pinned app bundle ID: \(bundleID)")
            }
            // Mirror immediately wherever raising is known dead: macOS 26 always
            // ignores it, and raiseIneffective records it proven on this system
            if Permissions.screenRecordingRequired || defaults.bool(forKey: "raiseIneffective"),
               let pid = selectedApp?.processIdentifier {
                startOverlayFallback(for: window, ownerPID: pid)
            }
            if pinOverlay == nil {
                startPinTimer()
            }
        } else {
            // Unpin
            isPinned = false
        pinnedWindow = nil
            pinnedWindow = nil
            pinnedWindow = nil
            statusText = "Status: Unpinned"
            defaults.removeObject(forKey: "lastPinnedAppBundleID")
            stopPinTimer()
            pinOverlay?.stop()
            pinOverlay = nil
            ineffectiveRaises = 0
        }
        updateStatusBarItem()
        updateMenuItems()
    }

    // Last resort when raising has no effect (macOS 26): mirror the pinned
    // window in a floating overlay we own. Needs Screen Recording permission.
    private func startOverlayFallback(for window: AXUIElement, ownerPID: pid_t) {
        guard pinOverlay == nil else { return }

        // Ghost pins draw a name chip (no Screen Recording, no capture pill);
        // snapshot pins show a one-shot still (capture for an instant only)
        let styleKey = defaults.string(forKey: "pinStyle")
            ?? (defaults.bool(forKey: "ghostPinMode") ? "ghost" : "mirror")
        let ghost = styleKey == "ghost"

        if !ghost {
            guard CGPreflightScreenCaptureAccess() else {
                if !requestedScreenCapture {
                    requestedScreenCapture = true
                    print("Overlay fallback: screen recording needed, showing setup guide")
                    statusText = "Grant Screen Recording in the setup guide"
                    showOnboarding()
                    updateMenuItems()
                }
                return
            }
        }

        var windowID: CGWindowID = 0
        guard _AXUIElementGetWindow(window, &windowID) == .success, windowID != 0,
              let frame = windowFrame(of: window) else {
            statusText = "Error: Cannot mirror this window"
            print("Overlay fallback failed: no window ID")
            updateMenuItems()
            return
        }

        let overlay = PinOverlay()
        overlay.onActivateTarget = { [weak self] in
            guard let self, let app = self.selectedApp else { return }
            app.activate(options: [])
            // The real window is coming forward; no reason to keep capturing
            self.pinOverlay?.hide(keepWarm: false)
        }
        overlay.onTargetGone = { [weak self] in
            guard let self, self.isPinned else { return }
            print("Overlay fallback: target window gone, unpinning")
            self.pinOverlay?.stop()
            self.pinOverlay = nil
            self.isPinned = false
            self.pinnedWindow = nil
            self.statusText = "Pinned window closed"
            self.defaults.removeObject(forKey: "lastPinnedAppBundleID")
            self.stopPinTimer()
            self.updateStatusBarItem()
            self.updateMenuItems()
        }
        var style: PinOverlay.Style = .mirror
        if ghost {
            style = .ghost
        } else if styleKey == "snapshot", #available(macOS 14.0, *) {
            style = .snapshot
        }
        overlay.start(windowID: windowID, ownerPID: ownerPID, frame: frame,
                      style: style, appName: selectedApp?.localizedName, appIcon: selectedApp?.icon)
        pinOverlay = overlay
        stopPinTimer() // the overlay tracks and shows itself; nothing left to enforce
        statusText = "Status: Pinned (\(styleKey))"
        print("Overlay fallback engaged for window \(windowID), style: \(styleKey)")
        updateStatusBarItem()
        updateMenuItems()
    }

    // Raise a window above others without giving it keyboard focus
    @discardableResult
    private func raiseWindow(_ window: AXUIElement) -> Bool {
        let raiseError = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        if raiseError != .success {
            print("Failed to raise window, error: \(raiseError)")
            statusText = "Warning: Unable to bring window to front via Accessibility API"
            updateMenuItems()
        }
        return raiseError == .success
    }

    // Window frame in top-left global coordinates via Accessibility
    private func windowFrame(of window: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionValue = positionRef, CFGetTypeID(positionValue) == AXValueGetTypeID(),
              let sizeValue = sizeRef, CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
            return nil
        }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    // Whether another app's window sits above the pinned window and overlaps it.
    // CGWindowList is front to back and shares the Accessibility API's top-left coordinates.
    private func isWindowObscured(_ window: AXUIElement, ownerPID: pid_t) -> Bool {
        guard let pinnedFrame = windowFrame(of: window) else { return false }
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let ownPID = NSRunningApplication.current.processIdentifier
        // Inset so adjacent or barely touching windows don't trigger constant re-raising
        let hitArea = pinnedFrame.insetBy(dx: 2, dy: 2)

        for entry in windowList {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }

            if pid == ownerPID {
                // Reached the pinned window with nothing overlapping above it
                if abs(bounds.midX - pinnedFrame.midX) < 5, abs(bounds.midY - pinnedFrame.midY) < 5 {
                    return false
                }
                continue
            }
            if layer == 0, pid != ownPID, bounds.intersects(hitArea) {
                return true
            }
        }
        // Not on screen (minimized or another Space): don't fight the user by raising it
        return false
    }

    // Setup observer for app termination
    private func setupAppTerminationObserver() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self,
                  let terminatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  terminatedApp.processIdentifier == self.selectedApp?.processIdentifier else { return }
            self.selectedApp = nil
            self.selectedAppName = nil
            self.isPinned = false
            self.pinnedWindow = nil
            self.statusText = "Selected app terminated."
            self.defaults.removeObject(forKey: "lastPinnedAppBundleID")
            self.stopPinTimer()
            self.pinOverlay?.stop()
            self.pinOverlay = nil
            self.ineffectiveRaises = 0
            self.updateStatusBarItem()
            self.updateMenuItems()
            print("App terminated: \(terminatedApp.localizedName ?? "Unknown")")
        }
    }

    deinit {
        stopPinTimer()
        pinOverlay?.stop()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        settingsWindow?.close()
        appSelectionWindow?.close()
        toastWindow?.close()
    }
}

// MARK: AppSelectionView
// A pinnable standard window of a running app
struct PinnableWindow {
    let element: AXUIElement
    let windowID: CGWindowID
    let title: String
}

struct AppSelectionView: View {
    let apps: [NSRunningApplication]
    let windowsFor: (NSRunningApplication) -> [PinnableWindow]
    let onPick: (NSRunningApplication, AXUIElement?) -> Void
    let onCancel: () -> Void
    let onOpenSettings: () -> Void

    @State private var expandedApp: NSRunningApplication?
    @State private var appWindows: [PinnableWindow] = []
    @State private var windowCounts: [pid_t: Int] = [:]
    @State private var windowPreviews: [CGWindowID: NSImage] = [:]
    @State private var selectedIndex: Int = 0
    @State private var hoveredApp: String?
    @State private var isAppearing = false
    @State private var searchText = ""
    @State private var keyMonitor: Any?
    @EnvironmentObject private var themeManager: ThemeManager
    @FocusState private var isSearchFocused: Bool
    
    private var filteredApps: [NSRunningApplication] {
        if searchText.isEmpty {
            return apps
        }
        return apps.filter { app in
            app.localizedName?.localizedCaseInsensitiveContains(searchText) ?? false
        }
    }
    
    private var gridColumns: [GridItem] {
        let appCount = filteredApps.count
        let maxColumns = 3
        let idealColumns = min(maxColumns, max(1, appCount))
        return Array(repeating: GridItem(.flexible(), spacing: 10), count: idealColumns)
    }
    
    var body: some View {
        ZStack {
            // glassmorphic background; real Liquid Glass on macOS 26+
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(.regular.tint(themeManager.accentColor.opacity(0.12)), in: RoundedRectangle(cornerRadius: 20))
                    .ignoresSafeArea()
            } else {
                VisualEffectView(material: .sidebar, blendingMode: .behindWindow)
                    .ignoresSafeArea()
                    .overlay(
                        RadialGradient(
                            gradient: Gradient(colors: [
                                themeManager.accentColor.opacity(0.15),
                                themeManager.accentColor.opacity(0.05),
                                .clear
                            ]),
                            center: .topLeading,
                            startRadius: 50,
                            endRadius: 200
                        )
                    )
            }
            
            VStack(spacing: 0) {
                if let expandedApp {
                    windowListView(for: expandedApp)
                } else {
                    headerView

                    if filteredApps.isEmpty {
                        emptyStateView
                    } else {
                        appGridView
                    }
                }

                footerView
            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(isAppearing ? 1.0 : 0.0)
        .scaleEffect(isAppearing ? 1.0 : 0.95)
        .onAppear {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                isAppearing = true
            }
            // Auto-focus search after animation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                isSearchFocused = true
            }
            // One AX round-trip per app to badge multi-window apps
            var counts: [pid_t: Int] = [:]
            for app in apps {
                counts[app.processIdentifier] = windowsFor(app).count
            }
            windowCounts = counts
            // Install a single key monitor for the popup's lifetime. Local monitors are
            // app-wide, so only handle unmodified keys aimed at this window, and leave
            // IME composition (marked text) alone.
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard event.window?.identifier?.rawValue == "appSelectionPopup",
                          event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                          !((event.window?.firstResponder as? NSTextView)?.hasMarkedText() ?? false) else {
                        return event
                    }
                    return handleKeyPress(keyCode: event.keyCode) ? nil : event
                }
            }
        }
        .onDisappear {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
            keyMonitor = nil
        }
        .onChange(of: searchText) { _ in
            selectedIndex = 0
        }
        .preferredColorScheme(themeManager.themeMode.colorScheme)
    }
    
    // MARK: - Header View
    private var headerView: some View {
        VStack(spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: "square.3.layers.3d.top.filled")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(themeManager.accentColor)
                    .accessibilityHidden(true)

                Text("Pin a window")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundColor(.primary)

                Spacer()

                Text("\(filteredApps.count)")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundColor(themeManager.accentColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(themeManager.accentColor.opacity(0.13)))

                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(width: 25, height: 25)
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open settings")
            }
            
            // Search bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
                
                TextField("Search applications...", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, design: .rounded))
                    .focused($isSearchFocused)
                    .onSubmit {
                        if !filteredApps.isEmpty {
                            selectCurrentApp()
                        }
                    }
                
                if !searchText.isEmpty {
                    Button(action: { searchText = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isSearchFocused ? themeManager.accentColor.opacity(0.5) : .clear, lineWidth: 1)
            )
        }
    }
    
    // MARK: - Empty State View
    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Spacer()
            
            VStack(spacing: 12) {
                Image(systemName: searchText.isEmpty ? "app.dashed" : "magnifyingglass")
                    .font(.system(size: 48, weight: .light))
                    .foregroundColor(themeManager.accentColor.opacity(0.6))
                    .accessibilityHidden(true)
                
                Text(searchText.isEmpty ? "No Apps Available" : "No Results Found")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundColor(.primary)
                
                Text(searchText.isEmpty ?
                     "Open some applications to pin them to the top." :
                     "Try adjusting your search terms.")
                    .font(.system(size: 14, weight: .regular, design: .rounded))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }
            .padding(24)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(themeManager.accentColor.opacity(0.2), lineWidth: 1)
            )
            
            Spacer()
        }
    }
    
    // MARK: - App Grid View
    private var appGridView: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: 10) {
                ForEach(Array(filteredApps.enumerated()), id: \.element.processIdentifier) { index, app in
                    if let appName = app.localizedName {
                        AppItemView(
                            app: app,
                            appName: appName,
                            windowCount: windowCounts[app.processIdentifier] ?? 0,
                            isSelected: index == selectedIndex,
                            isHovered: hoveredApp == appName,
                            themeManager: themeManager,
                            onTap: {
                                selectedIndex = index
                                choose(app)
                            },
                            onHover: { isHovered in
                                hoveredApp = isHovered ? appName : nil
                                if isHovered {
                                    selectedIndex = index
                                }
                            }
                        )
                    }
                }
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.never)
    }
    
    // MARK: - Footer View
    private var footerView: some View {
        VStack(spacing: 8) {
            Divider()
                .background(themeManager.accentColor.opacity(0.2))
            
            HStack(spacing: 14) {
                footerHint("\u{2191}\u{2193}", "navigate")
                footerHint("\u{21A9}", "pin")
                footerHint("esc", "dismiss")
            }
        }
        .padding(.top, 8)
    }
    
    // MARK: - Helper Methods
    private func handleKeyPress(keyCode: UInt16) -> Bool {
        let itemCount = expandedApp != nil ? appWindows.count : filteredApps.count
        switch keyCode {
        case 126: // Up arrow
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedIndex = max(0, selectedIndex - 1)
            }
            return true

        case 125: // Down arrow
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedIndex = min(max(itemCount - 1, 0), selectedIndex + 1)
            }
            return true

        case 36, 76: // Return or keypad Enter
            selectCurrentApp()
            return true

        case 53: // Escape
            if expandedApp != nil {
                collapseWindowList()
            } else {
                onCancel()
            }
            return true

        default:
            return false
        }
    }
    
    private func footerHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(themeManager.accentColor.opacity(0.9))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.08)))
            Text(label)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundColor(.secondary)
        }
    }

    private func selectCurrentApp() {
        if let expandedApp {
            guard appWindows.indices.contains(selectedIndex) else { return }
            onPick(expandedApp, appWindows[selectedIndex].element)
            return
        }
        guard filteredApps.indices.contains(selectedIndex) else { return }
        choose(filteredApps[selectedIndex])
    }

    // Single-window apps pin directly; multi-window apps get a window list
    private func choose(_ app: NSRunningApplication) {
        let windows = windowsFor(app)
        if windows.count > 1 {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                expandedApp = app
                appWindows = windows
                selectedIndex = 0
            }
            loadPreviews(for: windows)
        } else {
            onPick(app, windows.first?.element)
        }
    }

    // One still per window via SCScreenshotManager: a single screenshot, not a
    // stream, so it does not keep the system capture pill up
    private func loadPreviews(for windows: [PinnableWindow]) {
        guard #available(macOS 14.0, *), CGPreflightScreenCaptureAccess() else { return }
        let ids = windows.map(\.windowID).filter { $0 != 0 }
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return }
            for id in ids where windowPreviews[id] == nil {
                guard let scWindow = content.windows.first(where: { $0.windowID == id }),
                      scWindow.frame.width > 0 else { continue }
                let config = SCStreamConfiguration()
                let width = min(480, scWindow.frame.width)
                config.width = Int(width)
                config.height = Int(scWindow.frame.height * (width / scWindow.frame.width))
                config.showsCursor = false
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                guard let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { continue }
                let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                await MainActor.run { windowPreviews[id] = image }
            }
        }
    }

    private func collapseWindowList() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            expandedApp = nil
            appWindows = []
            selectedIndex = 0
        }
    }

    // MARK: - Window List
    private func windowListView(for app: NSRunningApplication) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Button(action: collapseWindowList) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(themeManager.accentColor)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to apps")

                if let icon = app.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                }
                Text(app.localizedName ?? "Windows")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundColor(.primary)

                Spacer()

                Text("\(appWindows.count)")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundColor(themeManager.accentColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(themeManager.accentColor.opacity(0.13)))
            }

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(appWindows.enumerated()), id: \.offset) { index, window in
                        Button(action: { onPick(app, window.element) }) {
                            HStack(spacing: 11) {
                                Group {
                                    if let preview = windowPreviews[window.windowID] {
                                        Image(nsImage: preview)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                    } else {
                                        ZStack {
                                            Color.white.opacity(0.05)
                                            Image(systemName: "macwindow")
                                                .font(.system(size: 16, weight: .medium))
                                                .foregroundColor(themeManager.accentColor.opacity(0.6))
                                        }
                                    }
                                }
                                .frame(width: 94, height: 58)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                                )

                                Text(window.title)
                                    .font(.system(size: 13, weight: .medium, design: .rounded))
                                    .foregroundColor(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .truncationMode(.middle)
                                Spacer()
                                Image(systemName: "arrow.up.right.square")
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary.opacity(index == selectedIndex ? 1 : 0))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(index == selectedIndex ? themeManager.accentColor.opacity(0.14) : Color.white.opacity(0.035))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10)
                                            .strokeBorder(index == selectedIndex ? themeManager.accentColor.opacity(0.85) : .clear, lineWidth: 1.5)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            if hovering { selectedIndex = index }
                        }
                    }
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 2)
            }
            .scrollIndicators(.never)
        }
        .transition(.asymmetric(
            insertion: .move(edge: .trailing).combined(with: .opacity),
            removal: .move(edge: .trailing).combined(with: .opacity)
        ))
    }
}

// MARK: - Individual App Item View
struct AppItemView: View {
    let app: NSRunningApplication
    let appName: String
    let windowCount: Int
    let isSelected: Bool
    let isHovered: Bool
    let themeManager: ThemeManager
    let onTap: () -> Void
    let onHover: (Bool) -> Void
    
    @State private var isPressed = false
    
    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 10) {
                Group {
                    if let nsImage = app.icon {
                        Image(nsImage: nsImage)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(systemName: "app.fill")
                            .font(.system(size: 32))
                            .foregroundColor(themeManager.accentColor.opacity(0.7))
                    }
                }
                .frame(width: 46, height: 46)
                .overlay(alignment: .topTrailing) {
                    if windowCount > 1 {
                        Text("\(windowCount)")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundColor(Color(hex: "#0B241E") ?? .black)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(themeManager.accentColor))
                            .offset(x: 8, y: -5)
                    }
                }

                Text(appName)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundColor(isSelected ? .primary : .primary.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 96)
            }
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 104)
            // strokeBorder stays inside the card bounds, so selection never
            // clips against the scroll view or window edge
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(
                        isSelected ? themeManager.accentColor.opacity(0.14) :
                        (isHovered ? Color.white.opacity(0.07) : Color.white.opacity(0.035))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(
                                isSelected ? themeManager.accentColor.opacity(0.85) : .clear,
                                lineWidth: 1.5
                            )
                    )
            )
            .scaleEffect(isPressed ? 0.96 : 1.0)
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isSelected)
        .animation(.easeInOut(duration: 0.2), value: isHovered)
        .onHover(perform: onHover)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in isPressed = true }
                .onEnded { _ in isPressed = false }
        )
        .accessibilityLabel("Pin \(appName)")
        .accessibilityHint("Double-tap to pin this application to stay on top")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

// Branded confirmation toast shown on pin and unpin
struct PinToast: View {
    let pinned: Bool
    @State private var appearing = false
    @EnvironmentObject private var themeManager: ThemeManager

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: pinned ? "square.3.layers.3d.top.filled" : "square.3.layers.3d")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(Color(hex: "#58E5AF") ?? .green)
            Text(pinned ? "Pinned on top" : "Unpinned")
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundColor(.white)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
        .background(
            Group {
                if #available(macOS 26.0, *) {
                    Color.clear
                        .glassEffect(.regular.tint((Color(hex: "#0B241E") ?? .black).opacity(0.5)), in: Capsule())
                } else {
                    Capsule()
                        .fill((Color(hex: "#10342B") ?? .black).opacity(0.94))
                        .overlay(Capsule().strokeBorder((Color(hex: "#58E5AF") ?? .green).opacity(0.25), lineWidth: 1))
                }
            }
        )
        .scaleEffect(appearing ? 1 : 0.88)
        .opacity(appearing ? 1 : 0)
        .offset(y: appearing ? 0 : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                appearing = true
            }
            withAnimation(.easeInOut(duration: 0.3).delay(1.15)) {
                appearing = false
            }
        }
        .preferredColorScheme(.dark)
        .accessibilityLabel(pinned ? "App pinned" : "App unpinned")
    }
}

// Helper view for NSVisualEffectView integration
struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}
