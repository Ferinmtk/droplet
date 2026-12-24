import XCTest
@testable import DropletKit

final class SmokeTests: XCTestCase {
    func testVersion() { XCTAssertEqual(Droplet.protocolVersion, 1) }
}
