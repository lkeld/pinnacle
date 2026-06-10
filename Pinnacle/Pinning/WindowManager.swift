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

// One pinned window and its enforcement state
final class Pin {
    let app: NSRunningApplication
    let window: AXUIElement
    let windowID: CGWindowID
    let title: String
    var overlay: PinOverlay?
    var ineffectiveRaises = 0

    init(app: NSRunningApplication, window: AXUIElement, windowID: CGWindowID, title: String) {
        self.app = app
        self.window = window
        self.windowID = windowID
        self.title = title
    }
}

// Borderless windows refuse key status by default; the picker needs it for typing
final class PickerWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

class WindowManager {
    var runningApps: [NSRunningApplication] = []
    var statusText: String = "Nothing pinned"

    private var pins: [Pin] = []
    private var statusItem: NSStatusItem?
    private var statusMenu = NSMenu()
    private var pickerPopover: NSPopover?
    private var pinTimer: Timer?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var onboardingCloseObserver: Any?
    private var appSelectionWindow: NSWindow?
    private var pickerResignObserver: Any?
    private var toastWindow: NSWindow?
    private let pinCheckInterval: TimeInterval = 0.5 // Check pinning every 0.5 seconds
    private let defaults = UserDefaults.standard
    private let themeManager = ThemeManager.shared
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

    // MARK: - Pinning

    var pinnedWindowIDs: Set<CGWindowID> {
        Set(pins.map(\.windowID))
    }

    var pinnedItems: [PinnedItem] {
        pins.map { PinnedItem(windowID: $0.windowID, appName: $0.app.localizedName ?? "App", icon: $0.app.icon, title: $0.title) }
    }

    func unpin(windowID: CGWindowID) {
        guard let pin = pins.first(where: { $0.windowID == windowID }) else { return }
        unpin(pin)
    }

    private var pinSummary: String {
        pins.isEmpty ? "Nothing pinned" : "\(pins.count) pinned"
    }

    // Pins the window, or unpins it if it already is — one path for both so
    // every picker click is a toggle
    func pin(app: NSRunningApplication, window: AXUIElement?) {
        guard AXIsProcessTrusted() else {
            statusText = "Error: Accessibility permissions required"
            print("Pin failed: Accessibility permissions not granted")
            // A pin that silently does nothing reads as a broken app
            showOnboarding()
            return
        }
        guard let target = window ?? getAccessibleWindow(from: AXUIElementCreateApplication(app.processIdentifier)) else {
            statusText = "Error: Cannot access window"
            print("Pin failed: Error accessing window")
            updateMenuItems()
            return
        }

        let windowID = resolveWindowID(for: target, pid: app.processIdentifier)
        if let existing = pins.first(where: { CFEqual($0.window, target) || ($0.windowID != 0 && $0.windowID == windowID) }) {
            unpin(existing)
            return
        }

        let pin = Pin(app: app, window: target, windowID: windowID,
                      title: windowTitle(of: target) ?? app.localizedName ?? "Window")
        pins.append(pin)

        raiseWindow(target)
        app.activate(options: [])
        // Activation fronts the app's last-focused window; for multi-window
        // apps like Chrome that is often not the one being pinned
        raiseWithinApp(target)

        if let bundleID = app.bundleIdentifier {
            defaults.set(bundleID, forKey: "lastPinnedAppBundleID")
        }

        // Mirror immediately wherever raising is known dead: macOS 26 always
        // ignores it, and raiseIneffective records it proven on this system
        if Permissions.screenRecordingRequired || defaults.bool(forKey: "raiseIneffective") {
            startOverlay(for: pin)
        }
        if pins.contains(where: { $0.overlay == nil }) {
            startPinTimer()
        }

        statusText = pinSummary
        showToast(pinned: true)
        updateStatusBarItem()
        updateMenuItems()
        print("Pinned \(pin.title) (windowID \(windowID)), total pins: \(pins.count)")
    }

    private func unpin(_ pin: Pin, toast: Bool = true) {
        pin.overlay?.stop()
        pin.overlay = nil
        pins.removeAll { $0 === pin }
        if pins.isEmpty {
            stopPinTimer()
            defaults.removeObject(forKey: "lastPinnedAppBundleID")
        } else if let bundleID = pins.last?.app.bundleIdentifier {
            // Keep the restore key pointing at a window that is still pinned
            defaults.set(bundleID, forKey: "lastPinnedAppBundleID")
        }
        statusText = pinSummary
        if toast {
            showToast(pinned: false)
        }
        updateStatusBarItem()
        updateMenuItems()
        print("Unpinned \(pin.title), remaining pins: \(pins.count)")
    }

    private func unpinAll() {
        for pin in pins.reversed() {
            unpin(pin, toast: false)
        }
        showToast(pinned: false)
    }

    // _AXUIElementGetWindow occasionally returns 0; fall back to matching the
    // AX frame against the app's entries in the window list
    private func resolveWindowID(for window: AXUIElement, pid: pid_t) -> CGWindowID {
        var windowID: CGWindowID = 0
        _AXUIElementGetWindow(window, &windowID)
        if windowID != 0 { return windowID }
        // No onScreenOnly here: the purpose is ID discovery, and the window
        // may be minimised or on another Space at pin time
        guard let frame = windowFrame(of: window),
              let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return 0
        }
        for entry in list {
            guard let entryPID = entry[kCGWindowOwnerPID as String] as? pid_t, entryPID == pid,
                  let number = entry[kCGWindowNumber as String] as? Int,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            if abs(bounds.midX - frame.midX) < 5, abs(bounds.midY - frame.midY) < 5 {
                return CGWindowID(number)
            }
        }
        return 0
    }

    // Make a specific window the app's main window so activation fronts it,
    // not whichever window the app last focused
    private func raiseWithinApp(_ window: AXUIElement) {
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    private func windowTitle(of window: AXUIElement) -> String? {
        var titleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef)
        guard let title = titleRef as? String, !title.isEmpty else { return nil }
        return title
    }

    // Restore last pinned app if persistence is enabled
    private func restoreLastPinnedApp() {
        guard defaults.bool(forKey: "isAppPersistenceEnabled"),
              let bundleID = defaults.string(forKey: "lastPinnedAppBundleID") else {
            print("No persisted app to restore or persistence disabled")
            return
        }
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
              app.activationPolicy == .regular else {
            defaults.removeObject(forKey: "lastPinnedAppBundleID")
            print("Persisted app not running or invalid: \(bundleID)")
            return
        }
        guard AXIsProcessTrusted() else {
            print("Restore skipped: Accessibility permissions not granted")
            return
        }
        print("Restoring persisted app: \(bundleID)")
        pin(app: app, window: nil)
    }

    // MARK: - Enforcement (pre-macOS 26 raise path)

    private func startPinTimer() {
        guard pinTimer == nil else { return }
        pinTimer = Timer.scheduledTimer(withTimeInterval: pinCheckInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            let raisePins = self.pins.filter { $0.overlay == nil }
            guard !raisePins.isEmpty else {
                self.stopPinTimer()
                return
            }
            // Raise without activating so keyboard focus stays where the user is working (issue #3)
            // macOS 26 accepts the raise but does nothing: still obscured next
            // tick. After a few of those, switch that pin to mirroring for good.
            for pin in raisePins {
                if self.isWindowObscured(pin.window, ownerPID: pin.app.processIdentifier) {
                    self.raiseWindow(pin.window)
                    pin.ineffectiveRaises += 1
                    if pin.ineffectiveRaises >= 3 {
                        self.defaults.set(true, forKey: "raiseIneffective")
                        self.startOverlay(for: pin)
                    }
                } else {
                    pin.ineffectiveRaises = 0
                }
            }
        }
    }

    private func stopPinTimer() {
        pinTimer?.invalidate()
        pinTimer = nil
    }

    // MARK: - Overlay (mirror / snapshot / ghost)

    private func startOverlay(for pin: Pin) {
        guard pin.overlay == nil else { return }

        // Ghost pins draw a name chip (no Screen Recording, no capture pill);
        // snapshot pins show a one-shot still (capture for an instant only)
        let styleKey = defaults.string(forKey: "pinStyle") ?? "snapshot"
        let ghost = styleKey == "ghost"

        if !ghost {
            guard CGPreflightScreenCaptureAccess() else {
                if !requestedScreenCapture {
                    requestedScreenCapture = true
                    print("Overlay: screen recording needed, showing setup guide")
                    statusText = "Grant Screen Recording in the setup guide"
                    showOnboarding()
                    updateMenuItems()
                }
                return
            }
        }

        let windowID = pin.windowID != 0 ? pin.windowID : resolveWindowID(for: pin.window, pid: pin.app.processIdentifier)
        guard windowID != 0, let frame = windowFrame(of: pin.window) else {
            statusText = "Error: Cannot mirror this window"
            print("Overlay failed for \(pin.title): no window ID")
            updateMenuItems()
            return
        }

        var style: PinOverlay.Style = .mirror
        if ghost {
            style = .ghost
        } else if styleKey == "snapshot", #available(macOS 14.0, *) {
            style = .snapshot
        }

        let overlay = PinOverlay()
        overlay.isPinnedPeer = { [weak self] candidateID in
            guard candidateID != 0 else { return false }
            return self?.pins.contains(where: { $0.windowID == candidateID }) ?? false
        }
        overlay.onActivateTarget = { [weak self, weak pin] in
            guard let pin else { return }
            pin.app.activate(options: [])
            self?.raiseWithinApp(pin.window)
            // The real window is coming forward; no reason to keep capturing
            pin.overlay?.hide(keepWarm: false)
        }
        overlay.onTargetGone = { [weak self, weak pin] in
            guard let self, let pin, self.pins.contains(where: { $0 === pin }) else { return }
            print("Overlay: target window gone, unpinning \(pin.title)")
            self.unpin(pin, toast: false)
        }
        overlay.start(windowID: windowID, ownerPID: pin.app.processIdentifier, frame: frame,
                      style: style, appName: pin.app.localizedName, appIcon: pin.app.icon)
        pin.overlay = overlay
        print("Overlay engaged for \(pin.title) (windowID \(windowID)), style: \(styleKey)")
    }

    // MARK: - Keyboard shortcut

    private func setupKeyboardShortcut() {
        KeyboardShortcuts.onKeyUp(for: .pinAppShortcut) { [weak self] in
            guard let self = self else { return }
            if self.appSelectionWindow != nil || self.pickerPopover?.isShown == true {
                self.closePicker()
                print("App selection closed via shortcut")
            } else {
                self.showAppSelectionPopup()
            }
        }
        print("Keyboard shortcut listener set up for pinAppShortcut")
    }

    // MARK: - Pickers

    private func makePickerView() -> some View {
        AppSelectionView(
            apps: runningApps,
            pinnedIDs: pinnedWindowIDs,
            windowsFor: { [weak self] app in self?.standardWindows(for: app) },
            onPick: { [weak self] app, axWindow in
                self?.pin(app: app, window: axWindow)
                self?.closePicker()
            },
            onCancel: { [weak self] in self?.closePicker() },
            onOpenSettings: { [weak self] in
                self?.closePicker()
                self?.openSettingsWindow()
            },
            pinnedItems: pinnedItems,
            onUnpin: { [weak self] windowID in self?.unpin(windowID: windowID) }
        )
        .environmentObject(themeManager)
    }

    private func closePicker() {
        if let observer = pickerResignObserver {
            NotificationCenter.default.removeObserver(observer)
            pickerResignObserver = nil
        }
        appSelectionWindow?.close()
        appSelectionWindow = nil
        pickerPopover?.close()
        pickerPopover = nil
    }

    // Show popup for app selection
    private func showAppSelectionPopup() {
        // Refresh so apps launched after Pinnacle show up in the list
        updateRunningApps()
        closePicker()

        // Borderless: a titlebar (even hidden) insets the safe area, which
        // skews hover tracking inside the scroll view; the glass card draws
        // its own chrome anyway
        let window = PickerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 480),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.title = "Pin a Window"
        window.identifier = NSUserInterfaceItemIdentifier("appSelectionPopup")
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = .clear // Transparent to allow glass effect

        window.contentView = NSHostingView(rootView: makePickerView())
        window.acceptsMouseMovedEvents = true
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        appSelectionWindow = window

        // Clicking anywhere else dismisses, like a menu would
        pickerResignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            self?.closePicker()
        }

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
        popover.contentSize = NSSize(width: 400, height: 480)
        popover.contentViewController = NSHostingController(rootView: makePickerView())

        guard let button = statusItem?.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // Same identifier as the popup window so the picker's key monitor applies
        popover.contentViewController?.view.window?.identifier = NSUserInterfaceItemIdentifier("appSelectionPopup")
        popover.contentViewController?.view.window?.acceptsMouseMovedEvents = true
        NSApp.activate(ignoringOtherApps: true)
        pickerPopover = popover

        print("Picker popover opened")
    }

    // MARK: - Toast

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

    // MARK: - Running apps

    func updateRunningApps() {
        runningApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != NSRunningApplication.current.bundleIdentifier }
        let runningPIDs = Set(runningApps.map(\.processIdentifier))
        for pin in pins where !runningPIDs.contains(pin.app.processIdentifier) {
            unpin(pin, toast: false)
        }
        updateMenuItems()
        print("Updated running apps: \(runningApps.map { $0.localizedName ?? "Unknown" })")
    }

    // Standard (pinnable) windows of an app with their titles, for the picker.
    // nil means the AX query failed (unknown), distinct from genuinely none.
    func standardWindows(for app: NSRunningApplication) -> [PinnableWindow]? {
        guard AXIsProcessTrusted() else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        return windows.compactMap { window in
            var subroleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subroleRef)
            guard (subroleRef as? String) == kAXStandardWindowSubrole as String else { return nil }
            var windowID: CGWindowID = 0
            _AXUIElementGetWindow(window, &windowID)
            return PinnableWindow(element: window, windowID: windowID,
                                  title: windowTitle(of: window) ?? (app.localizedName ?? "Untitled window"))
        }
    }

    // MARK: - Status item and menu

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

    // Left click opens the picker; right click shows the menu with per-pin unpinning
    @objc private func statusItemClicked() {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            statusItem?.menu = statusMenu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil // keep left clicks reaching the action
        } else {
            togglePickerPopover()
        }
    }

    private func updateMenuItems() {
        let menu = NSMenu()

        if pins.isEmpty {
            let none = NSMenuItem(title: "Nothing pinned", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            for pin in pins {
                var label = "\(pin.app.localizedName ?? "App") — \(pin.title)"
                if label.count > 44 {
                    label = String(label.prefix(43)) + "…"
                }
                let item = NSMenuItem(title: "Unpin \(label)", action: #selector(unpinMenuItem(_:)), keyEquivalent: "")
                item.target = self
                // Reference the pin itself: positional tags go stale when pins
                // change between menu build and click
                item.representedObject = pin
                if let icon = pin.app.icon?.copy() as? NSImage {
                    icon.size = NSSize(width: 16, height: 16)
                    item.image = icon
                }
                menu.addItem(item)
            }
            if pins.count > 1 {
                let all = NSMenuItem(title: "Unpin All", action: #selector(unpinAllMenuItem), keyEquivalent: "")
                all.target = self
                all.image = NSImage(systemSymbolName: "pin.slash", accessibilityDescription: "Unpin All")
                menu.addItem(all)
            }
        }

        menu.addItem(.separator())

        let pinItem = NSMenuItem(title: "Pin a Window…", action: #selector(openPickerFromMenu), keyEquivalent: "")
        pinItem.target = self
        pinItem.image = NSImage(systemSymbolName: "plus.square.on.square", accessibilityDescription: "Pin a Window")
        menu.addItem(pinItem)

        let settingsMenuItem = NSMenuItem(title: "Preferences", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsMenuItem.target = self
        settingsMenuItem.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Preferences")
        menu.addItem(settingsMenuItem)

        let setupMenuItem = NSMenuItem(title: "Setup Guide", action: #selector(openOnboarding), keyEquivalent: "")
        setupMenuItem.target = self
        setupMenuItem.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Setup Guide")
        menu.addItem(setupMenuItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Pinnacle", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: "Quit Pinnacle")
        menu.addItem(quitItem)

        // Held for right-click only; assigning it to the status item permanently
        // would swallow the left-click action
        statusMenu = menu
    }

    @objc private func unpinMenuItem(_ sender: NSMenuItem) {
        guard let pin = sender.representedObject as? Pin, pins.contains(where: { $0 === pin }) else { return }
        unpin(pin)
    }

    @objc private func unpinAllMenuItem() {
        unpinAll()
    }

    @objc private func openPickerFromMenu() {
        showAppSelectionPopup()
    }

    private func updateStatusBarItem() {
        if let button = statusItem?.button {
            // No title: a square status item clips text to a stray glyph; the
            // filled/outline icon carries the pinned state
            button.image = NSImage(systemSymbolName: pins.isEmpty ? "square.3.layers.3d" : "square.3.layers.3d.top.filled", accessibilityDescription: "Pinnacle")
        } else {
            print("Cannot update status bar item: button is nil")
        }
    }

    // MARK: - Onboarding and settings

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
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 620),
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

        let hosting = NSHostingView(rootView: SettingsView().environmentObject(themeManager))
        hosting.sizingOptions = []
        window.contentView = hosting

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window

        print("Settings window opened")
    }

    // MARK: - Window helpers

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

    // Raise a window above others without giving it keyboard focus
    @discardableResult
    private func raiseWindow(_ window: AXUIElement) -> Bool {
        let raiseError = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        if raiseError != .success {
            print("Failed to raise window, error: \(raiseError)")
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
        // Not on screen (minimised or another Space): don't fight the user by raising it
        return false
    }

    // MARK: - Lifecycle

    private func setupAppTerminationObserver() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let terminatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            for pin in self.pins.reversed() where pin.app.processIdentifier == terminatedApp.processIdentifier {
                self.unpin(pin, toast: false)
            }
            print("App terminated: \(terminatedApp.localizedName ?? "Unknown")")
        }
    }

    deinit {
        stopPinTimer()
        for pin in pins {
            pin.overlay?.stop()
        }
        if let observer = onboardingCloseObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = pickerResignObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        settingsWindow?.close()
        appSelectionWindow?.close()
        toastWindow?.close()
    }
}

// MARK: AppSelectionView
// A currently-pinned window, for the picker's manage section
struct PinnedItem: Identifiable {
    let windowID: CGWindowID
    let appName: String
    let icon: NSImage?
    let title: String
    var id: CGWindowID { windowID }
}

// A pinnable standard window of a running app
struct PinnableWindow {
    let element: AXUIElement
    let windowID: CGWindowID
    let title: String
}

// Live on-screen frames of picker items, for manual hover hit-testing:
// AppKit's tracking areas inside a scroll view stick to the initial viewport
private struct ItemFramesKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct AppSelectionView: View {
    let apps: [NSRunningApplication]
    let pinnedIDs: Set<CGWindowID>
    let windowsFor: (NSRunningApplication) -> [PinnableWindow]?
    let onPick: (NSRunningApplication, AXUIElement?) -> Void
    let onCancel: () -> Void
    let onOpenSettings: () -> Void
    let pinnedItems: [PinnedItem]
    let onUnpin: (CGWindowID) -> Void

    @State private var locallyUnpinned: Set<CGWindowID> = []
    @State private var expandedApp: NSRunningApplication?
    @State private var appWindows: [PinnableWindow] = []
    @State private var windowCounts: [pid_t: Int] = [:]
    @State private var appWindowIDs: [pid_t: Set<CGWindowID>] = [:]
    @State private var windowPreviews: [CGWindowID: NSImage] = [:]
    @State private var dismissing = false
    @State private var selectedIndex: Int = 0
    @State private var isAppearing = false
    @State private var searchText = ""
    @State private var keyMonitor: Any?
    @State private var mouseMonitor: Any?
    @State private var itemFrames: [Int: CGRect] = [:]
    @EnvironmentObject private var themeManager: ThemeManager
    @FocusState private var isSearchFocused: Bool
    
    private var filteredApps: [NSRunningApplication] {
        // Hide apps that have no pinnable window (running but all windows closed)
        var visible = windowCounts.isEmpty
            ? apps
            : apps.filter { (windowCounts[$0.processIdentifier] ?? 1) > 0 }
        if !searchText.isEmpty {
            visible = visible.filter { $0.localizedName?.localizedCaseInsensitiveContains(searchText) ?? false }
        }
        // Pinned apps lead, so shortcut-then-Return reaches them fastest
        return visible.filter { appIsPinned($0.processIdentifier) }
            + visible.filter { !appIsPinned($0.processIdentifier) }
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

                    if !visiblePins.isEmpty {
                        pinnedSection
                    }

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
        .frame(width: 400, height: 480)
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
            // Off the main thread: an AX query per app (some apps answer
            // slowly) used to block the popover from painting. The picker
            // shows all apps immediately; counts, badges, and the windowless
            // filter fill in a beat later.
            let snapshot = apps
            let resolve = windowsFor
            DispatchQueue.global(qos: .userInitiated).async {
                var counts: [pid_t: Int] = [:]
                var ids: [pid_t: Set<CGWindowID>] = [:]
                for app in snapshot {
                    guard let windows = resolve(app) else { continue } // unknown: stays visible
                    counts[app.processIdentifier] = windows.count
                    ids[app.processIdentifier] = Set(windows.map(\.windowID))
                }
                DispatchQueue.main.async {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        windowCounts = counts
                        appWindowIDs = ids
                    }
                }
            }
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
            if mouseMonitor == nil {
                mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
                    guard event.window?.identifier?.rawValue == "appSelectionPopup",
                          let content = event.window?.contentView,
                          let hosting = Self.findHostingView(content) else { return event }
                    // NSHostingView is flipped, so its local space matches
                    // SwiftUI's .global space the item frames are reported in
                    let point = hosting.convert(event.locationInWindow, from: nil)
                    let hit = itemFrames.first(where: { $0.value.contains(point) })?.key
                    if let hit, hit != selectedIndex {
                        selectedIndex = hit
                    }
                    return event
                }
            }
        }
        .onDisappear {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
            keyMonitor = nil
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
            }
            mouseMonitor = nil
        }
        .onPreferenceChange(ItemFramesKey.self) { frames in
            // A transient relayout can report an empty set; keep the last
            // good geometry rather than starving the hover hit-testing
            if !frames.isEmpty {
                itemFrames = frames
            }
        }
        .onChange(of: expandedApp == nil) { _ in
            itemFrames = [:]
        }
        .onChange(of: searchText) { _ in
            selectedIndex = 0
        }
        .preferredColorScheme(.dark)
    }

    static func findHostingView(_ view: NSView) -> NSView? {
        if String(describing: type(of: view)).contains("NSHostingView") { return view }
        for subview in view.subviews {
            if let found = findHostingView(subview) { return found }
        }
        return nil
    }

    private func dismiss() {
        guard !dismissing else { return }
        dismissing = true
        withAnimation(.easeOut(duration: 0.15)) {
            isAppearing = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.17) {
            onCancel()
        }
    }

    private var visiblePins: [PinnedItem] {
        pinnedItems.filter { !locallyUnpinned.contains($0.windowID) }
    }

    private var effectivePinnedIDs: Set<CGWindowID> {
        pinnedIDs.subtracting(locallyUnpinned)
    }

    private func appIsPinned(_ pid: pid_t) -> Bool {
        guard let ids = appWindowIDs[pid] else { return false }
        return !ids.isDisjoint(with: effectivePinnedIDs)
    }

    // MARK: - Pinned (manage) section — makes the hotkey a full control centre
    // even when the menu bar icon is hidden by the recording indicator
    private var pinnedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PINNED")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundColor(.secondary)
                .padding(.leading, 2)

            VStack(spacing: 5) {
                ForEach(visiblePins) { item in
                    HStack(spacing: 9) {
                        if let icon = item.icon {
                            Image(nsImage: icon).resizable().scaledToFit().frame(width: 22, height: 22)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            Text(item.appName)
                                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Text(item.title)
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 6)
                        Button(action: {
                            locallyUnpinned.insert(item.windowID)
                            onUnpin(item.windowID)
                        }) {
                            HStack(spacing: 4) {
                                Image(systemName: "pin.slash.fill").font(.system(size: 9, weight: .bold))
                                Text("Unpin").font(.system(size: 11, weight: .semibold, design: .rounded))
                            }
                            .foregroundColor(themeManager.accentColor)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(themeManager.accentColor.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Unpin \(item.appName)")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.04)))
                }
            }
        }
        .padding(.bottom, 14)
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
        let columns = gridColumns.count
        let indexed = Array(filteredApps.enumerated())
        let rows: [[(offset: Int, element: NSRunningApplication)]] = stride(from: 0, to: indexed.count, by: columns).map {
            Array(indexed[$0..<min($0 + columns, indexed.count)])
        }
        // Plain stacks, not LazyVGrid: lazy containers drop their children's
        // reported frames on re-layout, starving the hover hit-testing
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(rows, id: \.first!.offset) { row in
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(row, id: \.offset) { index, app in
                                if let appName = app.localizedName {
                                    AppItemView(
                                        app: app,
                                        appName: appName,
                                        windowCount: windowCounts[app.processIdentifier] ?? 0,
                                        isPinnedApp: appIsPinned(app.processIdentifier),
                                        isSelected: index == selectedIndex,
                                        themeManager: themeManager,
                                        onTap: {
                                            selectedIndex = index
                                            choose(app)
                                        }
                                    )
                                    .background(
                                        GeometryReader { geometry in
                                            Color.clear.preference(key: ItemFramesKey.self, value: [index: geometry.frame(in: .global)])
                                        }
                                    )
                                    .id(index)
                                }
                            }
                            if row.count < columns {
                                ForEach(0..<(columns - row.count), id: \.self) { _ in
                                    Color.clear.frame(maxWidth: .infinity)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 2)
            }
            .scrollIndicators(.never)
            .onChange(of: selectedIndex) { index in
                guard expandedApp == nil else { return }
                withAnimation(.easeInOut(duration: 0.15)) {
                    proxy.scrollTo(index)
                }
            }
        }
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
        // In the grid, vertical arrows move by a full row
        let rowStride = expandedApp != nil ? 1 : max(1, gridColumns.count)
        switch keyCode {
        case 126: // Up arrow
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedIndex = max(0, selectedIndex - rowStride)
            }
            return true

        case 125: // Down arrow
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedIndex = min(max(itemCount - 1, 0), selectedIndex + rowStride)
            }
            return true

        case 123: // Left arrow
            if expandedApp != nil {
                collapseWindowList()
            } else {
                withAnimation(.easeInOut(duration: 0.15)) {
                    selectedIndex = max(0, selectedIndex - 1)
                }
            }
            return true

        case 124: // Right arrow
            if expandedApp == nil {
                withAnimation(.easeInOut(duration: 0.15)) {
                    selectedIndex = min(max(itemCount - 1, 0), selectedIndex + 1)
                }
            }
            return true

        case 36, 76: // Return or keypad Enter
            selectCurrentApp()
            return true

        case 53: // Escape
            if expandedApp != nil {
                collapseWindowList()
            } else {
                dismiss()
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
        let windows = windowsFor(app) ?? []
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
                let width = min(720, scWindow.frame.width)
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

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(Array(appWindows.enumerated()), id: \.offset) { index, window in
                            Button(action: { onPick(app, window.element) }) {
                                VStack(spacing: 9) {
                                    Group {
                                        if let preview = windowPreviews[window.windowID] {
                                            Image(nsImage: preview)
                                                .resizable()
                                                .aspectRatio(contentMode: .fill)
                                        } else {
                                            ZStack {
                                                Color.white.opacity(0.05)
                                                Image(systemName: "macwindow")
                                                    .font(.system(size: 26, weight: .medium))
                                                    .foregroundColor(themeManager.accentColor.opacity(0.55))
                                            }
                                        }
                                    }
                                    .frame(width: 318, height: 192)
                                    .clipShape(RoundedRectangle(cornerRadius: 9))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9)
                                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                                    )

                                    HStack(spacing: 8) {
                                        Text(window.title)
                                            .font(.system(size: 12.5, weight: .medium, design: .rounded))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        if effectivePinnedIDs.contains(window.windowID) {
                                            Text("Pinned")
                                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                                .foregroundColor(Color(hex: "#0B241E") ?? .black)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2.5)
                                                .background(Capsule().fill(themeManager.accentColor))
                                        }
                                    }
                                    .padding(.horizontal, 2)
                                }
                                .padding(10)
                                .background(
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(index == selectedIndex ? themeManager.accentColor.opacity(0.12) : Color.white.opacity(0.03))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12)
                                                .strokeBorder(index == selectedIndex ? themeManager.accentColor.opacity(0.85) : .clear, lineWidth: 1.5)
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                            .background(
                                GeometryReader { geometry in
                                    Color.clear.preference(key: ItemFramesKey.self, value: [index: geometry.frame(in: .global)])
                                }
                            )
                            .id(index)
                        }
                    }
                    .padding(.vertical, 10)
                    .padding(.horizontal, 2)
                }
                .scrollIndicators(.never)
                .onChange(of: selectedIndex) { index in
                    guard expandedApp != nil else { return }
                    withAnimation(.easeInOut(duration: 0.15)) {
                        proxy.scrollTo(index)
                    }
                }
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
    let isPinnedApp: Bool
    let isSelected: Bool
    let themeManager: ThemeManager
    let onTap: () -> Void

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
                .overlay(alignment: .topLeading) {
                    if isPinnedApp {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(Color(hex: "#0B241E") ?? .black)
                            .padding(4)
                            .background(Circle().fill(themeManager.accentColor))
                            .offset(x: -8, y: -5)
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
                    .fill(isSelected ? themeManager.accentColor.opacity(0.14) : Color.white.opacity(0.035))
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
