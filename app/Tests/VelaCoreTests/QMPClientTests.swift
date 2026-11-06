import XCTest
@testable import VelaCore

/// Regression tests for the crash that killed the app when the virtual phone
/// trace was refreshed: re-serialising a top-level JSON string raises an
/// Objective-C exception that Swift cannot catch.
final class QMPClientTests: XCTestCase {
    func testStringReturnIsEncoded() {
        let data = QMPClient.encodeReturn("link ready tx=22 rx=25")
        XCTAssertNotNil(data)
        let text = QMPClient.decodeReturn(data) as? String
        XCTAssertEqual(text, "link ready tx=22 rx=25")
    }

    func testEmptyStringReturnIsEncoded() {
        let data = QMPClient.encodeReturn("")
        XCTAssertNotNil(data)
        let text = QMPClient.decodeReturn(data) as? String
        XCTAssertEqual(text, "")
    }

    func testBoolAndNumberReturns() {
        XCTAssertNotNil(QMPClient.encodeReturn(true))
        XCTAssertNotNil(QMPClient.encodeReturn(42))
    }

    func testNullReturnIsNil() {
        XCTAssertNil(QMPClient.encodeReturn(NSNull()))
    }

    func testDictionaryReturn() {
        let data = QMPClient.encodeReturn(["charging": true, "level": 42])
        XCTAssertNotNil(data)
        let object = QMPClient.decodeReturn(data) as? [String: Any]
        XCTAssertEqual(object?["level"] as? Int, 42)
    }

    func testNewlineHeavyString() {
        let trace = "  8.7 8.7 link ready\n  9.1 9.1 V2 > type=2\n"
        let data = QMPClient.encodeReturn(trace)
        let text = QMPClient.decodeReturn(data) as? String
        XCTAssertEqual(text, trace)
    }
}
