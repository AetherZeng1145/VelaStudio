import Foundation

/// Minimal RFB (VNC) client tuned for QEMU's built-in server.
///
/// Only what we need: RFB 3.8 handshake without authentication, a fixed
/// little-endian 32bpp pixel format, Raw/CopyRect updates and pointer/key
/// injection. QEMU redraws only dirty rectangles, so the traffic stays small
/// even at 60 fps.
public final class RFBClient: @unchecked Sendable {
    public struct Frame: Sendable {
        public var width: Int
        public var height: Int
        /// BGRA, 4 bytes per pixel, row-major, no padding.
        public var pixels: [UInt8]
        public var sequence: UInt64
    }

    public enum RFBError: LocalizedError {
        case protocolViolation(String)
        case unsupportedSecurity(UInt8)
        case io(String)

        public var errorDescription: String? {
            switch self {
            case .protocolViolation(let text): "VNC 协议错误：\(text)"
            case .unsupportedSecurity(let kind): "VNC 不支持的认证方式：\(kind)"
            case .io(let text): "VNC 连接错误：\(text)"
            }
        }
    }

    private let fd: Int32
    private let lock = NSLock()
    private var pixels: [UInt8]
    private var sequence: UInt64 = 0
    private var continuation: AsyncStream<Frame>.Continuation?
    private var readerThread: Thread?
    private var running = true
    public private(set) var lastError: String?

    public private(set) var width: Int
    public private(set) var height: Int
    public let name: String

    public static func connect(host: String = "127.0.0.1", port: UInt16) throws -> RFBClient {
        let fd = try openSocket(host: host, port: port)
        do {
            let client = try RFBClient(handshakeOn: fd)
            return client
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private init(handshakeOn fd: Int32) throws {
        self.fd = fd
        var version = [UInt8](repeating: 0, count: 12)
        try RFBClient.readExactly(fd: fd, into: &version, count: 12)
        guard String(bytes: version, encoding: .ascii)?.hasPrefix("RFB ") == true else {
            throw RFBError.protocolViolation("bad greeting")
        }
        try RFBClient.writeAll(fd: fd, Data("RFB 003.008\n".utf8))

        var count: UInt8 = 0
        try RFBClient.readByte(fd: fd, &count)
        if count == 0 {
            var reasonLength: UInt32 = 0
            try RFBClient.readUInt32(fd: fd, &reasonLength)
            var reason = [UInt8](repeating: 0, count: Int(reasonLength))
            if !reason.isEmpty { try RFBClient.readExactly(fd: fd, into: &reason, count: reason.count) }
            throw RFBError.protocolViolation(String(decoding: reason, as: UTF8.self))
        }
        var types = [UInt8](repeating: 0, count: Int(count))
        try RFBClient.readExactly(fd: fd, into: &types, count: Int(count))
        guard types.contains(1) else {
            throw RFBError.unsupportedSecurity(types.first ?? 0)
        }
        try RFBClient.writeAll(fd: fd, Data([1]))          // security: None
        var securityResult: UInt32 = 0
        try RFBClient.readUInt32(fd: fd, &securityResult)
        guard securityResult == 0 else {
            throw RFBError.protocolViolation("security result rejected")
        }
        try RFBClient.writeAll(fd: fd, Data([1]))          // shared session

        var header = [UInt8](repeating: 0, count: 4)
        try RFBClient.readExactly(fd: fd, into: &header, count: 4)
        let w = Int(header[0]) << 8 | Int(header[1])
        let h = Int(header[2]) << 8 | Int(header[3])
        var format = [UInt8](repeating: 0, count: 16)
        try RFBClient.readExactly(fd: fd, into: &format, count: 16)
        var nameLength: UInt32 = 0
        try RFBClient.readUInt32(fd: fd, &nameLength)
        var nameBytes = [UInt8](repeating: 0, count: Int(nameLength))
        if !nameBytes.isEmpty {
            try RFBClient.readExactly(fd: fd, into: &nameBytes, count: nameBytes.count)
        }
        self.width = w
        self.height = h
        self.pixels = [UInt8](repeating: 0, count: w * h * 4)
        self.name = String(decoding: nameBytes, as: UTF8.self)

        // Ask for BGRA (little-endian) so the buffer can go straight to Metal.
        var setFormat = Data([0, 0, 0, 0])
        setFormat.append(contentsOf: [32, 24, 0, 1])       // bpp, depth, big-endian, true colour
        setFormat.append(contentsOf: [0, 255, 0, 255, 0, 255]) // max r/g/b
        setFormat.append(contentsOf: [16, 8, 0])          // shifts
        setFormat.append(contentsOf: [0, 0, 0])           // padding
        try RFBClient.writeAll(fd: fd, setFormat)

        // Encodings: Raw, CopyRect, DesktopSize (pseudo).
        var encodings = Data([2, 0])                       // message type 2, padding
        let values: [Int32] = [0, 1, -223]                  // Raw, CopyRect, DesktopSize
        var countBytes = UInt16(values.count).bigEndian
        withUnsafeBytes(of: &countBytes) { encodings.append(contentsOf: $0) }
        for value in values {
            var be = value.bigEndian
            withUnsafeBytes(of: &be) { encodings.append(contentsOf: $0) }
        }
        try RFBClient.writeAll(fd: fd, encodings)
    }

    deinit {
        running = false
        Darwin.close(fd)
    }

    public func frames() -> AsyncStream<Frame> {
        AsyncStream { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.running = false
            }
            startReaderIfNeeded()
            requestUpdate(incremental: false)
        }
    }

    public func requestUpdate(incremental: Bool) {
        var message = Data([3, incremental ? 1 : 0])
        for value in [UInt16(0), UInt16(0), UInt16(width), UInt16(height)] {
            var be = value.bigEndian
            withUnsafeBytes(of: &be) { message.append(contentsOf: $0) }
        }
        try? RFBClient.writeAll(fd: fd, message)
    }

    public func sendPointer(x: Int, y: Int, buttons: UInt8) {
        var message = Data([5, buttons])
        for value in [UInt16(clamping: x), UInt16(clamping: y)] {
            var be = value.bigEndian
            withUnsafeBytes(of: &be) { message.append(contentsOf: $0) }
        }
        try? RFBClient.writeAll(fd: fd, message)
    }

    public func sendKey(keysym: UInt32, down: Bool) {
        var message = Data([4, down ? 1 : 0, 0, 0])
        var be = keysym.bigEndian
        withUnsafeBytes(of: &be) { message.append(contentsOf: $0) }
        try? RFBClient.writeAll(fd: fd, message)
    }

    public func close() {
        running = false
        lock.lock()
        continuation?.finish()
        continuation = nil
        lock.unlock()
    }

    // MARK: - Reader

    private func startReaderIfNeeded() {
        lock.lock()
        let alreadyRunning = readerThread != nil
        lock.unlock()
        guard !alreadyRunning else { return }
        let thread = Thread { [weak self] in self?.readLoop() }
        thread.stackSize = 1 << 20
        readerThread = thread
        thread.start()
    }

    private func readLoop() {
        while running {
            var type: UInt8 = 0
            do {
                try RFBClient.readByte(fd: fd, &type)
            } catch {
                break
            }
            if ProcessInfo.processInfo.environment["VELA_RFB_TRACE"] != nil {
                FileHandle.standardError.write(Data("msg type=\(type)\n".utf8))
            }
            switch type {
            case 0: // FramebufferUpdate
                do { try handleUpdate() } catch { lastError = "\(error)"; running = false }
            case 1: // SetColourMapEntries
                do { try skipColourMap() } catch { running = false }
            case 2: // Bell
                continue
            case 3: // ServerCutText
                do {
                    var header = [UInt8](repeating: 0, count: 7)
                    try RFBClient.readExactly(fd: fd, into: &header, count: 7)
                    let length = Int(header[3]) << 24 | Int(header[4]) << 16 | Int(header[5]) << 8 | Int(header[6])
                    try RFBClient.skip(fd: fd, count: length)
                } catch { running = false }
            default:
                lastError = "unsupported server message type \(type)"
                running = false
            }
        }
        lock.lock()
        continuation?.finish()
        continuation = nil
        lock.unlock()
    }

    private func skipColourMap() throws {
        var header = [UInt8](repeating: 0, count: 5)
        try RFBClient.readExactly(fd: fd, into: &header, count: 5)
        let count = (Int(header[3]) << 8 | Int(header[4])) * 6
        try RFBClient.skip(fd: fd, count: count)
    }

    private func handleUpdate() throws {
        var header = [UInt8](repeating: 0, count: 3)
        try RFBClient.readExactly(fd: fd, into: &header, count: 3)
        let rectCount = Int(header[1]) << 8 | Int(header[2])
        var dirty = false
        for _ in 0..<rectCount {
            var rect = [UInt8](repeating: 0, count: 12)
            try RFBClient.readExactly(fd: fd, into: &rect, count: 12)
            let x = Int(rect[0]) << 8 | Int(rect[1])
            let y = Int(rect[2]) << 8 | Int(rect[3])
            let w = Int(rect[4]) << 8 | Int(rect[5])
            let h = Int(rect[6]) << 8 | Int(rect[7])
            let encoding = Int32(bitPattern: UInt32(rect[8]) << 24 | UInt32(rect[9]) << 16 | UInt32(rect[10]) << 8 | UInt32(rect[11]))
            if ProcessInfo.processInfo.environment["VELA_RFB_TRACE"] != nil {
                FileHandle.standardError.write(Data("rect \(x),\(y) \(w)x\(h) enc=\(encoding)\n".utf8))
            }
            switch encoding {
            case 0: // Raw
                var data = [UInt8](repeating: 0, count: w * h * 4)
                try RFBClient.readExactly(fd: fd, into: &data, count: data.count)
                blit(data, x: x, y: y, w: w, h: h)
                dirty = true
            case 1: // CopyRect
                var src = [UInt8](repeating: 0, count: 4)
                try RFBClient.readExactly(fd: fd, into: &src, count: 4)
                let sx = Int(src[0]) << 8 | Int(src[1])
                let sy = Int(src[2]) << 8 | Int(src[3])
                copyRect(fromX: sx, fromY: sy, toX: x, toY: y, w: w, h: h)
                dirty = true
            case -223: // DesktopSize
                var screen = [UInt8](repeating: 0, count: 4)
                try RFBClient.readExactly(fd: fd, into: &screen, count: 4)
                resize(width: Int(screen[0]) << 8 | Int(screen[1]),
                       height: Int(screen[2]) << 8 | Int(screen[3]))
                dirty = true
            default:
                throw RFBError.protocolViolation("unsupported encoding \(encoding)")
            }
        }
        if dirty { publish() }
        requestUpdate(incremental: true)
    }

    private func blit(_ data: [UInt8], x: Int, y: Int, w: Int, h: Int) {
        lock.lock()
        defer { lock.unlock() }
        let stride = width * 4
        var source = 0
        for row in 0..<h {
            let destination = (y + row) * stride + x * 4
            let available = max(0, min(w * 4, pixels.count - destination))
            if available > 0 {
                pixels.replaceSubrange(destination..<(destination + available),
                                       with: data[source..<(source + available)])
            }
            source += w * 4
        }
    }

    private func copyRect(fromX: Int, fromY: Int, toX: Int, toY: Int, w: Int, h: Int) {
        lock.lock()
        defer { lock.unlock() }
        let stride = width * 4
        var scratch = [UInt8](repeating: 0, count: w * h * 4)
        for row in 0..<h {
            let base = (fromY + row) * stride + fromX * 4
            let safeBase = max(0, min(base, pixels.count))
            let length = max(0, min(w * 4, pixels.count - safeBase))
            if length > 0 {
                scratch.replaceSubrange((row * w * 4)..<(row * w * 4 + length),
                                        with: pixels[safeBase..<(safeBase + length)])
            }
        }
        blitLocked(scratch, x: toX, y: toY, w: w, h: h)
    }

    private func blitLocked(_ data: [UInt8], x: Int, y: Int, w: Int, h: Int) {
        let stride = width * 4
        var source = 0
        for row in 0..<h {
            let destination = (y + row) * stride + x * 4
            let length = max(0, min(w * 4, pixels.count - destination))
            if length > 0 {
                pixels.replaceSubrange(destination..<(destination + length),
                                       with: data[source..<(source + length)])
            }
            source += w * 4
        }
    }

    private func resize(width newWidth: Int, height newHeight: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard newWidth > 0, newHeight > 0, (newWidth != width || newHeight != height) else { return }
        width = newWidth
        height = newHeight
        pixels = [UInt8](repeating: 0, count: newWidth * newHeight * 4)
    }

    private func publish() {
        Latency.log("frame")
        lock.lock()
        sequence += 1
        let frame = Frame(width: width, height: height, pixels: pixels, sequence: sequence)
        let continuation = self.continuation
        lock.unlock()
        continuation?.yield(frame)
    }

    // MARK: - Socket helpers

    private static func openSocket(host: String, port: UInt16, timeout: TimeInterval = 8) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let first = info else {
            throw RFBError.io("getaddrinfo failed")
        }
        defer { freeaddrinfo(info) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let candidate = cursor {
            let fd = socket(candidate.pointee.ai_family, candidate.pointee.ai_socktype, 0)
            if fd >= 0, Darwin.connect(fd, candidate.pointee.ai_addr, candidate.pointee.ai_addrlen) == 0 {
                var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                return fd
            }
            if fd >= 0 { Darwin.close(fd) }
            cursor = candidate.pointee.ai_next
        }
        throw RFBError.io("cannot connect to \(host):\(port)")
    }

    static func writeAll(fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                if written <= 0 { throw RFBError.io("send failed (\(errno))") }
                offset += written
            }
        }
    }

    static func readByte(fd: Int32, _ value: inout UInt8) throws {
        var buffer = [UInt8](repeating: 0, count: 1)
        try readExactly(fd: fd, into: &buffer, count: 1)
        value = buffer[0]
    }

    static func readUInt32(fd: Int32, _ value: inout UInt32) throws {
        var buffer = [UInt8](repeating: 0, count: 4)
        try readExactly(fd: fd, into: &buffer, count: 4)
        value = UInt32(buffer[0]) << 24 | UInt32(buffer[1]) << 16 | UInt32(buffer[2]) << 8 | UInt32(buffer[3])
    }

    static func readExactly(fd: Int32, into buffer: inout [UInt8], count: Int) throws {
        var offset = 0
        while offset < count {
            let read = buffer.withUnsafeMutableBytes { raw -> Int in
                recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if read <= 0 {
                if read < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                throw RFBError.io("connection closed")
            }
            offset += read
        }
    }

    static func skip(fd: Int32, count: Int) throws {
        guard count > 0 else { return }
        var remaining = count
        var scratch = [UInt8](repeating: 0, count: min(count, 64 * 1024))
        while remaining > 0 {
            let chunk = min(remaining, scratch.count)
            try readExactly(fd: fd, into: &scratch, count: chunk)
            remaining -= chunk
        }
    }
}
