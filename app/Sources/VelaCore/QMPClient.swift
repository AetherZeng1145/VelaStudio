import Foundation

/// Minimal QEMU Machine Protocol client.
///
/// QMP is a line-delimited JSON protocol over a stream socket:
/// the server greets with `{"QMP": {...}}`, the client sends
/// `qmp_capabilities`, and afterwards every command returns either
/// `{"return": ...}` or `{"error": {...}}`, possibly preceded by
/// asynchronous `{"event": ...}` messages.
public actor QMPClient {
    public struct Error: LocalizedError {
        public let command: String
        public let detail: String
        public var errorDescription: String? { "QMP \(command): \(detail)" }
    }

    private var fd: Int32
    private var buffer = Data()
    private var events: [String] = []
    private var closed = false

    public private(set) var version: String = "unknown"

    private let host: String
    private let port: UInt16
    private let timeout: TimeInterval

    public init(host: String = "127.0.0.1", port: UInt16, timeout: TimeInterval = 5) throws {
        self.host = host
        self.port = port
        self.timeout = timeout
        self.fd = try Self.connect(host: host, port: port, timeout: timeout)
    }

    private static func connect(host: String, port: UInt16, timeout: TimeInterval) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &info)
        guard status == 0, let first = info else {
            throw Error(command: "connect", detail: "getaddrinfo \(status)")
        }
        defer { freeaddrinfo(info) }

        var socketFD: Int32 = -1
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let candidate = cursor {
            socketFD = socket(candidate.pointee.ai_family, candidate.pointee.ai_socktype, 0)
            if socketFD >= 0, Darwin.connect(socketFD, candidate.pointee.ai_addr, candidate.pointee.ai_addrlen) == 0 {
                break
            }
            if socketFD >= 0 { Darwin.close(socketFD); socketFD = -1 }
            cursor = candidate.pointee.ai_next
        }
        guard socketFD >= 0 else {
            throw Error(command: "connect", detail: "connection refused on \(host):\(port)")
        }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(socketFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return socketFD
    }

    /// Drops a desynchronised session and starts a fresh one.
    ///
    /// QMP is strictly request/response.  If one reply is lost (a timeout under
    /// load), every later command reads its predecessor's answer and the whole
    /// channel stalls until something forces a timeout — which the user sees as
    /// "it hangs for a while, then recovers".  Reconnecting is cheap and puts
    /// the stream back in step.
    public func reconnect() throws {
        if fd >= 0 { Darwin.close(fd) }
        buffer.removeAll()
        closed = false
        fd = try Self.connect(host: host, port: port, timeout: timeout)
        try handshake()
    }

    /// Reads the greeting and negotiates capabilities.
    public func handshake() throws {
        guard let greeting = try readLine() else {
            throw Error(command: "greeting", detail: "connection closed")
        }
        if let object = try? JSONSerialization.jsonObject(with: greeting) as? [String: Any],
           let qmp = object["QMP"] as? [String: Any],
           let v = qmp["version"] as? [String: Any],
           let qemu = v["qemu"] as? [String: Any] {
            let major = qemu["major"] as? Int ?? 0
            let minor = qemu["minor"] as? Int ?? 0
            let micro = qemu["micro"] as? Int ?? 0
            version = "\(major).\(minor).\(micro)"
        }
        _ = try call("qmp_capabilities")
    }

    /// Sends a command and returns the JSON-encoded `return` value.
    /// The result is `Data` (not `Any`) so it can cross actor boundaries.
    @discardableResult
    public func call(_ command: String, _ arguments: [String: String]? = nil) throws -> Data? {
        do {
            return try performCall(command, arguments)
        } catch {
            // One automatic resync: a lost reply must not poison the channel.
            guard (try? reconnect()) != nil else { throw error }
            return try performCall(command, arguments)
        }
    }

    private func performCall(_ command: String, _ arguments: [String: String]? = nil) throws -> Data? {
        let traced = command.contains("input-send-event")
        if traced { Latency.log("qmp-begin \(command)") }
        var message: [String: Any] = ["execute": command]
        if let arguments { message["arguments"] = arguments }
        let payload = try JSONSerialization.data(withJSONObject: message)
        try write(payload + Data([0x0A]))

        while true {
            guard let line = try readLine() else {
                throw Error(command: command, detail: "connection closed")
            }
            guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                continue
            }
            if let event = object["event"] as? String {
                events.append(event)
                if events.count > 256 { events.removeFirst(events.count - 256) }
                continue
            }
            if let error = object["error"] as? [String: Any] {
                let desc = error["desc"] as? String ?? "\(error)"
                throw Error(command: command, detail: desc)
            }
            if let value = object["return"] {
                if traced { Latency.log("qmp-done \(command)") }
                return Self.encodeReturn(value)
            }
        }
    }

    /// Sends a command whose arguments are already JSON-encoded, for nested
    /// messages such as `input-send-event`.
    @discardableResult
    public func callRaw(_ command: String, argumentsJSON: String?) throws -> Data? {
        do {
            return try performCallRaw(command, argumentsJSON: argumentsJSON)
        } catch {
            guard (try? reconnect()) != nil else { throw error }
            return try performCallRaw(command, argumentsJSON: argumentsJSON)
        }
    }

    private func performCallRaw(_ command: String, argumentsJSON: String?) throws -> Data? {
        let traced = command.contains("input-send-event")
        if traced { Latency.log("qmp-begin \(command)") }
        var text = "{\"execute\":\"" + command + "\""
        if let argumentsJSON, !argumentsJSON.isEmpty {
            text += ",\"arguments\":" + argumentsJSON
        }
        text += "}"
        try write(Data(text.utf8) + Data([0x0A]))
        while true {
            guard let line = try readLine() else {
                throw Error(command: command, detail: "connection closed")
            }
            guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if let event = object["event"] as? String {
                events.append(event)
                if events.count > 256 { events.removeFirst(events.count - 256) }
                continue
            }
            if let error = object["error"] as? [String: Any] {
                throw Error(command: command, detail: error["desc"] as? String ?? "\(error)")
            }
            if let value = object["return"] {
                return Self.encodeReturn(value)
            }
        }
    }

    /// Re-encodes a `return` value as JSON bytes.
    ///
    /// `JSONSerialization.data(withJSONObject:)` raises an **Objective-C**
    /// exception for a top-level fragment such as the string returned by
    /// `qom-get bt-phone-log`. Swift's `try?` cannot catch that, so the process
    /// aborted (SIGABRT inside `dataWithJSONObject`) whenever the trace was
    /// refreshed. Encoding fragments explicitly avoids the exception entirely.
    static func encodeReturn(_ value: Any) -> Data? {
        if value is NSNull { return nil }
        let options: JSONSerialization.WritingOptions = [.fragmentsAllowed]
        guard JSONSerialization.isValidJSONObject(value) || value is String
                || value is NSNumber || value is NSNull else {
            return nil
        }
        return try? JSONSerialization.data(withJSONObject: value, options: options)
    }

    /// Decodes a `return` payload.  Fragments must be allowed here too, or a
    /// string reply (again: `qom-get bt-phone-log`) decodes to nil.
    public static func decodeReturn(_ data: Data?) -> Any? {
        guard let data else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    public func drainEvents() -> [String] {
        defer { events.removeAll() }
        return events
    }

    public func close() {
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }

    // MARK: - Transport

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                if written <= 0 {
                    throw Error(command: "write", detail: "send failed (\(errno))")
                }
                offset += written
            }
        }
    }

    private func readLine() throws -> Data? {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                if line.isEmpty { continue }
                return Data(line)
            }
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            let count = recv(fd, &chunk, chunk.count, 0)
            if count <= 0 {
                if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    // SO_RCVTIMEO expired. This used to `continue`, which spun
                    // in a tight loop with no suspension: the actor never
                    // yielded, the UI froze and the app had to be killed.
                    throw Error(command: "read", detail: "timed out waiting for a reply")
                }
                if count < 0 && errno == EINTR { continue }
                return nil
            }
            buffer.append(contentsOf: chunk[0..<count])
            if buffer.count > 8 * 1024 * 1024 {
                buffer.removeAll(keepingCapacity: true)
                throw Error(command: "read", detail: "reply buffer overflow")
            }
        }
    }
}
