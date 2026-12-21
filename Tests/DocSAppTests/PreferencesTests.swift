import AppKit
import XCTest
@testable import DocSApp

final class PreferencesTests: XCTestCase {
    func testZeroSpacingIsNotReplacedByDefault() {
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: "docs.spacing")
        defer {
            if let old {
                defaults.set(old, forKey: "docs.spacing")
            } else {
                defaults.removeObject(forKey: "docs.spacing")
            }
        }

        defaults.removeObject(forKey: "docs.spacing")
        let prefs = Preferences.shared
        XCTAssertEqual(prefs.spacing, 5)

        prefs.spacing = 0
        XCTAssertEqual(prefs.spacing, 0)
    }
}
