import XCTest
@testable import IconiqSync

final class IconiqSyncTests: XCTestCase {
    func testModuleNamespaceExists() {
        XCTAssertNotNil(IconiqSync.self)
    }
}
