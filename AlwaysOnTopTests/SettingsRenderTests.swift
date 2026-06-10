import XCTest
import SwiftUI
@testable import AlwaysOnTop

@MainActor
final class SettingsRenderTests: XCTestCase {

    // Guards against the settings window rendering blank, as the v1.0.0
    // release binary does on macOS 26 (built against the 14.2 SDK)
    func testSettingsViewRendersNonBlank() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView().environmentObject(ThemeManager.shared))
        window.makeKeyAndOrderFront(nil)

        for _ in 0..<20 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        let hosting = try XCTUnwrap(window.contentView)
        let bounds = hosting.bounds
        XCTAssertGreaterThan(bounds.width, 0)
        XCTAssertGreaterThan(bounds.height, 0)

        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: bounds))
        hosting.cacheDisplay(in: bounds, to: rep)

        var colors = Set<String>()
        for x in stride(from: 0, to: Int(bounds.width), by: 10) {
            for y in stride(from: 0, to: Int(bounds.height), by: 10) {
                if let c = rep.colorAt(x: x, y: y) {
                    colors.insert(String(format: "%.2f-%.2f-%.2f", c.redComponent, c.greenComponent, c.blueComponent))
                }
            }
        }
        XCTAssertGreaterThan(colors.count, 5, "Settings window rendered (near-)uniform pixels — blank window")

        window.close()
    }
}
