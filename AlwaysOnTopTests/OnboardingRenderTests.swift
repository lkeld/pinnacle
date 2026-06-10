import XCTest
import SwiftUI
@testable import Pinnacle

@MainActor
final class OnboardingRenderTests: XCTestCase {

    func testOnboardingRendersNonBlank() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 600),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: OnboardingView(onFinished: {}))
        window.makeKeyAndOrderFront(nil)

        for _ in 0..<20 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        let hosting = try XCTUnwrap(window.contentView)
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)

        var colors = Set<String>()
        for x in stride(from: 0, to: Int(hosting.bounds.width), by: 10) {
            for y in stride(from: 0, to: Int(hosting.bounds.height), by: 10) {
                if let c = rep.colorAt(x: x, y: y) {
                    colors.insert(String(format: "%.2f-%.2f-%.2f", c.redComponent, c.greenComponent, c.blueComponent))
                }
            }
        }
        XCTAssertGreaterThan(colors.count, 5, "Onboarding rendered (near-)uniform pixels — blank window")

        window.close()
    }
}
