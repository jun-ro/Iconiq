import XCTest
@testable import IconiqCleanup

final class IconiqCleanupTests: XCTestCase {
    func testModuleNamespaceExists() {
        XCTAssertNotNil(IconiqCleanup.self)
    }
}
