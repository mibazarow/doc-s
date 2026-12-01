import AppKit
import XCTest
@testable import DocSApp

final class DockWindowTests: XCTestCase {
    @MainActor
    func testFullscreenHideLeavesWindowGeometryAndDisablesHitTesting() {
        _ = NSApplication.shared
        let window = DockWindow()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 40))
        window.contentView = content
        window.setFrame(NSRect(x: -800, y: -900, width: 800, height: 40), display: false)
        let frame = window.frame

        window.setFullscreenHidden(true, animated: false)

        XCTAssertTrue(window.fullscreenHidden)
        XCTAssertTrue(window.ignoresMouseEvents)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(content.frame.origin.y, -40)

        window.setFullscreenHidden(true, animated: false)
        XCTAssertEqual(content.frame.origin.y, -40)
        window.setFullscreenHidden(false, animated: false)
        XCTAssertFalse(window.fullscreenHidden)
        XCTAssertFalse(window.ignoresMouseEvents)
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(content.frame.origin.y, 0)
        window.orderOut(nil)
        window.close()
    }
}
