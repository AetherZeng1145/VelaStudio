import XCTest
@testable import VelaCore

final class PortAllocatorTests: XCTestCase {
    func testFindsFreePort() throws {
        let port = try PortAllocator.freePort(in: 5700...5800)
        XCTAssertTrue(PortAllocator.isFree(port))
    }
}
