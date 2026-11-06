import XCTest
@testable import VelaCore

final class ATTCodecTests: XCTestCase {
    func testWriteRequestRoundTrip() {
        let frame = ATTCodec.writeRequest(handle: 0x0012, value: Data([0xA1, 0xB2]))
        XCTAssertEqual(Array(frame), [0x05, 0x00, 0x04, 0x00, 0x12, 0x12, 0x00, 0xA1, 0xB2])
        let unwrapped = ATTCodec.unwrapL2CAP(frame)
        XCTAssertEqual(unwrapped?.cid, 4)
        XCTAssertEqual(unwrapped?.payload.count, 5)
    }

    func testParseNotification() {
        let frame = ATTCodec.notification(handle: 0x0025, value: Data([1, 2, 3]))
        let parsed = ATTCodec.parseNotification(frame)
        XCTAssertEqual(parsed?.handle, 0x0025)
        XCTAssertEqual(parsed?.value, Data([1, 2, 3]))
    }

    func testRejectsForeignCID() {
        var frame = ATTCodec.notification(handle: 1, value: Data([0]))
        frame[2] = 0x06  // CID 6 (SMP)
        XCTAssertNil(ATTCodec.parseNotification(frame))
    }
}
