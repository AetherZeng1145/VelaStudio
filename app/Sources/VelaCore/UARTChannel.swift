import Foundation

/// One emulated UART.
///
/// QEMU is started with `-chardev socket,host=127.0.0.1,port=N` (client mode),
/// so the host owns the listening socket. That gives us a clean place to add
/// flow control, journaling and reconnects without touching the firmware.
public final class UARTChannel: @unchecked Sendable {
    public let index: Int
    public private(set) var port: UInt16

    private let listener: Int32
    private let lock = NSLock()
    private var connection: Int32 = -1
    private var continuation: AsyncStream<Data>.Continuation?
    private var acceptThread: Thread?
    private var readThread: Thread?
    private var running = true

    public private(set) var receivedBytes: UInt64 = 0
    public private(set) var sentBytes: UInt64 = 0
    public private(set) var isConnected = false

    public init(index: Int, port: UInt16) throws {
        self.index = index
        self.port = port
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.ENFILE) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        listener = fd
        if port == 0 {
            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &actual) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &length)
                }
            }
            self.port = UInt16(bigEndian: actual.sin_port)
        }
    }

    deinit { close() }

    /// Starts accepting; the returned stream delivers raw bytes from the guest.
    public func stream() -> AsyncStream<Data> {
        AsyncStream { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            let thread = Thread { [weak self] in self?.acceptLoop() }
            thread.stackSize = 512 * 1024
            acceptThread = thread
            thread.start()
        }
    }

    public func write(_ data: Data) {
        lock.lock()
        let fd = connection
        lock.unlock()
        guard fd >= 0 else { return }
        do {
            try RFBClient.writeAll(fd: fd, data)
            lock.lock(); sentBytes += UInt64(data.count); lock.unlock()
        } catch {
            // A broken UART must not take the app down; the session surfaces it.
        }
    }

    public func write(text: String) {
        write(Data(text.utf8))
    }

    public var statistics: (received: UInt64, sent: UInt64, connected: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (receivedBytes, sentBytes, isConnected)
    }

    public func close() {
        running = false
        lock.lock()
        if connection >= 0 { Darwin.close(connection); connection = -1 }
        continuation?.finish()
        continuation = nil
        isConnected = false
        lock.unlock()
        Darwin.close(listener)
    }

    private func acceptLoop() {
        while running {
            var addr = sockaddr()
            var length = socklen_t(MemoryLayout<sockaddr>.size)
            let fd = accept(listener, &addr, &length)
            if fd < 0 { break }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            connection = fd
            isConnected = true
            lock.unlock()
            readLoop(fd: fd)
            lock.lock()
            connection = -1
            isConnected = false
            lock.unlock()
            Darwin.close(fd)
        }
    }

    private func readLoop(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        while running {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count <= 0 { break }
            let chunk = Data(buffer[0..<count])
            lock.lock()
            receivedBytes += UInt64(count)
            let continuation = self.continuation
            lock.unlock()
            continuation?.yield(chunk)
        }
    }
}
