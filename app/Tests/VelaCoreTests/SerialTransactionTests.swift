import XCTest
@testable import VelaCore

final class SerialTransactionTests: XCTestCase {
    private func connect(to channel: UARTChannel) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = channel.port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(result, 0)
        return fd
    }

    func testCollectsGuestOutput() async throws {
        let channel = try UARTChannel(index: 0, port: 0)
        let transaction = SerialTransaction(channel: channel)
        await transaction.start()
        let fd = try connect(to: channel)
        defer { Darwin.close(fd); channel.close() }

        Task.detached {
            try? await Task.sleep(for: .milliseconds(120))
            [UInt8]("boot ok\n".utf8).withUnsafeBytes { _ = send(fd, $0.baseAddress, $0.count, 0) }
        }

        let reply = await transaction.transact(Data("\r".utf8),
                                               match: { String(decoding: $0, as: UTF8.self).contains("boot ok") },
                                               timeout: .seconds(3))
        XCTAssertTrue(reply.matched)
        XCTAssertTrue(String(decoding: reply.bytes, as: UTF8.self).contains("boot ok"))
    }

    func testTimesOutWhenGuestIsSilent() async throws {
        let channel = try UARTChannel(index: 1, port: 0)
        let transaction = SerialTransaction(channel: channel)
        await transaction.start()
        defer { channel.close() }
        let reply = await transaction.transact(Data("\r".utf8), quiet: .milliseconds(50), timeout: .milliseconds(300))
        XCTAssertFalse(reply.matched)
        XCTAssertTrue(reply.bytes.isEmpty)
    }
}
