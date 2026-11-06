import Foundation

/// Request/response helper on top of a UART channel.
///
/// The firmware's UARTs carry log traffic rather than an NSH prompt, so a
/// command is "send bytes, then collect output until it goes quiet or a
/// predicate matches". Pacing keeps a burst from overrunning the guest's
/// software FIFO, which is what made bulk writes lossy before.
public actor SerialTransaction {
    public struct Reply: Sendable {
        public var bytes: Data
        public var matched: Bool
        public var timedOut: Bool
    }

    private let channel: UARTChannel
    private var buffer = Data()
    private var pump: Task<Void, Never>?

    public init(channel: UARTChannel) {
        self.channel = channel
    }

    public func start() {
        guard pump == nil else { return }
        let stream = channel.stream()
        pump = Task { [weak self] in
            for await chunk in stream {
                await self?.append(chunk)
            }
        }
    }

    private func append(_ chunk: Data) {
        buffer.append(chunk)
        if buffer.count > 1 << 20 { buffer.removeFirst(buffer.count - (1 << 20)) }
    }

    public func clear() { buffer.removeAll(keepingCapacity: true) }

    public var pending: Data { buffer }

    /// Sends `payload` in paced slices, then waits for a match or quiet period.
    public func transact(_ payload: Data,
                         match: (@Sendable (Data) -> Bool)? = nil,
                         quiet: Duration = .milliseconds(400),
                         timeout: Duration = .seconds(5)) async -> Reply {
        await send(payload)
        let deadline = ContinuousClock.now + timeout
        var lastCount = -1
        var lastChange = ContinuousClock.now
        while ContinuousClock.now < deadline {
            if let match, match(buffer) {
                return Reply(bytes: buffer, matched: true, timedOut: false)
            }
            if buffer.count != lastCount {
                lastCount = buffer.count
                lastChange = ContinuousClock.now
            } else if ContinuousClock.now - lastChange > quiet {
                return Reply(bytes: buffer, matched: false, timedOut: false)
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return Reply(bytes: buffer, matched: false, timedOut: true)
    }

    /// Paced write: 64 bytes every 4 ms, mirroring typical MCU FIFO drains.
    public func send(_ payload: Data) async {
        let slice = 64
        var offset = 0
        while offset < payload.count {
            let end = min(offset + slice, payload.count)
            channel.write(payload.subdata(in: offset..<end))
            offset = end
            try? await Task.sleep(for: .milliseconds(4))
        }
    }
}
