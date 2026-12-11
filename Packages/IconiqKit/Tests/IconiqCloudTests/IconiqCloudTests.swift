import XCTest
@testable import IconiqCloud

final class IconiqCloudTests: XCTestCase {
    func testModuleNamespaceExists() {
        XCTAssertNotNil(IconiqCloud.self)
    }
}
