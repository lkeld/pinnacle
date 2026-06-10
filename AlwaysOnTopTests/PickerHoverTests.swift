import XCTest
import SwiftUI
@testable import Pinnacle

@MainActor
final class PickerHoverTests: XCTestCase {

    // Guards against hover dying on lower grid rows (LazyVGrid used to drop
    // its children's reported frames, starving the manual hit-testing)
    func testHoverReachesThirdRow() throws {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        try XCTSkipIf(apps.count < 9, "needs at least three grid rows")

        let window = PickerWindow(contentRect: NSRect(x: 100, y: 100, width: 400, height: 480),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("appSelectionPopup")
        window.isOpaque = false
        window.backgroundColor = .clear
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        let view = AppSelectionView(
            apps: apps, pinnedIDs: [],
            windowsFor: { _ in nil },
            onPick: { _, _ in }, onCancel: {}, onOpenSettings: {},
            pinnedItems: [], onUnpin: { _ in }
        ).environmentObject(ThemeManager.shared)
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<30 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

        func hover(atViewY y: CGFloat) -> Data {
            let event = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 200, y: 480 - y),
                                           modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           eventNumber: 0, clickCount: 0, pressure: 0)!
            NSApp.sendEvent(event)
            for _ in 0..<8 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            let contentView = window.contentView!
            let rep = contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds)!
            contentView.cacheDisplay(in: contentView.bounds, to: rep)
            return rep.representation(using: .png, properties: [:])!
        }

        let row1 = hover(atViewY: 158)
        let row3 = hover(atViewY: 375)
        XCTAssertNotEqual(row1, row3, "selection ring did not follow hover to the third row")

        window.close()
    }
}
