import AppKit
import XCTest
@testable import DocSApp

final class WindowInsetTests: XCTestCase {
    func testMeasuredChromeAndCodeFrames() {
        let cases: [(CGRect, CGRect)] = [
            (CGRect(x: -813, y: 1114, width: 1512, height: 948), CGRect(x: -813, y: 1112, width: 1512, height: 950)),
            (CGRect(x: -1920, y: 31, width: 1920, height: 1049), CGRect(x: -1920, y: 31, width: 1920, height: 1049)),
            (CGRect(x: 0, y: 31, width: 1920, height: 1049), CGRect(x: 0, y: 31, width: 1920, height: 1049)),
        ]
        for (window, workArea) in cases {
            let size = WindowInset.correctedSize(window: window, workArea: workArea, bottom: workArea.maxY - 40)
            XCTAssertNotNil(size)
            XCTAssertEqual(window.minY + (size?.height ?? 0), workArea.maxY - 40, accuracy: 0.01)
        }
    }

    func testLeavesOrdinaryAndAlreadyInsetWindowsAlone() {
        let area = CGRect(x: 0, y: 31, width: 1920, height: 1049)
        XCTAssertNil(WindowInset.correctedSize(window: CGRect(x: 100, y: 100, width: 800, height: 980), workArea: area, bottom: 1040))
        XCTAssertNil(WindowInset.correctedSize(window: CGRect(x: 0, y: 31, width: 1920, height: 1009), workArea: area, bottom: 1040))
        XCTAssertNil(WindowInset.correctedSize(window: CGRect(x: 0, y: 0, width: 1920, height: 1080), workArea: area, bottom: 1040))
    }
}
