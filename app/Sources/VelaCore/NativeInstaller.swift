// ---------------------------------------------------------------------------
// FROZEN (2026-11-01): the quick-app install path in this file is the version
// that worked end-to-end.  Order: stage to /data/mass/<md5> via fopen/pwrite/
// fclose -> TRANSFER_STATE=2 -> install_from_path -> verify state 3 -> poll
// until 0.  Do not add pre-steps (cleanup calls corrupt the installer state
// machine), do not change the staging name, do not touch the call primitive
// without re-verifying a real install on a clean device.
// ---------------------------------------------------------------------------
import Foundation
import Darwin

/// Installs an RPK / watchface by talking to the guest CPU directly over the
/// engine's GDB stub.  The engine's MASS catalog only records the payload for a
/// Bluetooth transfer that never happens in an emulated session, so the guest
/// never sees those bytes; this path writes the file into `/data/mass` with the
/// firmware's own `pwrite` and then asks the installer to run.
///
/// Everything here is measured against vela_ap.bin 3.101.043 (p67cn).
public final class NativeInstaller {
    public enum Failure: Error, LocalizedError {
        case connect(String)
        case rsp(String)
        case timeout(String)
        case io(String)
        case install(Int32)

        public var errorDescription: String? {
            switch self {
            case .connect(let m): return "无法连接 GDB 通道：\(m)"
            case .rsp(let m): return "GDB 协议错误：\(m)"
            case .timeout(let m): return "等待超时：\(m)"
                    case .io(let m): return "写入失败：\(m)"
            case .install(let code): return "安装器返回错误 \(code)"
            }
        }
    }

    // MARK: - firmware constants

    /// `b .` right after the vector table; a call returns here so the stub can
    /// stop the CPU exactly once.
    private static let fnOpen: UInt32 = 0x2C1EADCC     // fopen(path, mode)
    private static let fnClose: UInt32 = 0x2C1EAEA0    // fclose(FILE*)
    private static let fnInstall: UInt32 = 0x2C546DC8  // quickapp_install_start(path)
    /// The vendor tooling's uninstall request entry (MiBand Studio profile for
    /// firmware 51930767…).  Unlike `quickapp_uninstall` (0x2C547000), which
    /// only unregisters the app and leaves every file behind, this one closes a
    /// running page and defers the real deletion until the app's VM stops.
    private static let fnUninstallApp: UInt32 = 0x0C5495D4
    private static let fnRead: UInt32 = 0x2C1EAFD0    // fread(ptr, size, n, FILE*)
    private static let fnWrite: UInt32 = 0x2C1EB54C   // fwrite(ptr, size, n, FILE*)
    /// Vendor payload area (profile `gdb.payload`): 60 KB below the top of the
    /// scratch window, used for large staging writes so one pwrite carries 60 KB.
    /// The vendor tooling's qualified stop point: the quick-app event loop.
    /// A native call is only issued when the CPU is parked exactly here, with
    /// `r4` still holding the loop object and the framework reporting ready —
    /// that is what keeps the call from deadlocking against the launcher.
    private static let safeContext: UInt32 = 0x0C2DBA66
    private static let eventLoopGuard: UInt32 = 0x2012567C
    private static let configReadyGuard: UInt32 = 0x2013FE6C
    private static let fnRenderer: UInt32 = 0x0C5F32A4   // get_renderer()
    // Watch-face service (vendor profile `band10pro-p67`, guards verified
    // against vela_ap.bin 51930767…).
    static let watchfaceListPath = "/data/app/watchface/watchface_list.json"

    /// Stack window of the launcher/JS task.  It is the task the CPU spends
    /// almost all of its user time in, so `pickContext` kept landing on it —
    /// and the firmware's installer waits for work that only that task can run,
    /// so the call never returned: `installState` stayed at 3, the journal
    /// stopped growing and the panel froze.  Measured on 3.101.043 (two dead
    /// installs parked at 0x3C2935C8 / 0x3C293670).  Every other task's stack
    /// is a safe host for the call.
    /// The firmware's idle/main thread stack, at the top of SRAM.

    static let installState: UInt32 = 0x20111818
    /// `install_start` asserts on this one (`ldr r6,[pc,#0xbc]` -> 0x20125700).
    /// The install context itself (`*(0x201117D8) + 0x40` is the state byte).

    private static let scratch: UInt32 = 0x2014A000    // strings
    private static let buffer: UInt32 = 0x2014E000     // payload staging
    // MBS stages 24 KB per call; small chunks turn one install into dozens of
    // GDB round trips (halt, ten register writes, resume, wait), which dominates
    // the wall clock under TCG.
    private static let chunk = 24_576
    private static let packageChunk = 8_192

    // MARK: - RSP

    /// Byte-level trace, enabled with VELA_RSP_TRACE=1 (or from the self test).
    nonisolated(unsafe) public static var trace = ProcessInfo.processInfo.environment["VELA_RSP_TRACE"] == "1"

    fileprivate static func note(_ text: String) {
        guard trace else { return }
        FileHandle.standardError.write(Data(text.utf8))
    }

    private var fd: Int32
    private let port: UInt16

    private init(port: UInt16) throws {
        self.port = port
        self.fd = try NativeInstaller.openSocket(port: port)
    }

    private static func openSocket(port: UInt16) throws -> Int32 {
        // The stub refuses new connections for a moment after a client detaches,
        // so back-to-back operations retry instead of failing outright.
        var lastError: Error = Failure.connect("connect(\(port)) failed")
        // The stub can stay unavailable for several seconds after a session
        // ends while the firmware rebuilds its UI.  Waiting is normal; failing
        // here used to surface as "device not connected" in the middle of a
        // perfectly healthy operation.
        for _ in 0..<3 {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else { throw Failure.connect("socket() failed") }
            var tv = timeval(tv_sec: 30, tv_usec: 0)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 {
                // The stub answers a status query as soon as the connection is
                // usable.  A socket that is accepted while the stub still owns
                // an earlier client is reset on first write; retrying here
                // turns that into a short wait instead of a failed operation.
                // A long single wait: while the firmware is busy the stub does
                // not answer, and reconnecting in a tight loop only adds work.
                var tv2 = timeval(tv_sec: 45, tv_usec: 0)
                setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv2, socklen_t(MemoryLayout<timeval>.size))
                var query: [UInt8] = [0x24, 0x3F, 0x23, 0x33, 0x66]   // $?#3f
                let sent = query.withUnsafeMutableBytes { Darwin.write(sock, $0.baseAddress, $0.count) }
                var probe = [UInt8](repeating: 0, count: 64)
                let got = sent > 0 ? Darwin.read(sock, &probe, probe.count) : -1
                if got > 0 {
                    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                    return sock
                }
            }
            Darwin.close(sock)
            lastError = Failure.connect("connect(127.0.0.1:\(port)) failed")
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw lastError
    }

    private var closed = false

    /// Detaches from the stub. While a GDB client is attached QEMU runs the
    /// guest markedly slower, so the installer phase is much faster without us.
    public func close() {
        guard !closed else { return }
        closed = true
        // Detach instead of dropping the socket: otherwise QEMU keeps the vCPU
        // stopped ("paused (debug)") and the panel never repaints again.  The
        // target is halted first because detaching a running vCPU leaves the
        // stub's packet state undecided, and the next client is reset.
        _ = try? halt()
        // Leave no breakpoint behind: a stale Z0 at the loop address keeps the
        // stub stopping a guest that has no client, and the next connection is
        // accepted but never answered.
        _ = try? command("z0,\(String(Self.safeContext, radix: 16)),2")
        drain(30)
        var detach: [UInt8] = [0x24, 0x44, 0x23, 0x34, 0x34]   // $D#44
        _ = detach.withUnsafeMutableBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        usleep(40_000)
        Darwin.close(fd)
    }

    deinit { if !closed { Darwin.close(fd) } }

    private func send(_ bytes: [UInt8]) throws {
        NativeInstaller.note(">> " + bytes.map { String(format: "%02x", $0) }.joined() + "\n")
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBufferPointer { buf in
                Darwin.write(fd, buf.baseAddress, buf.count)
            }
            if n <= 0 { throw Failure.rsp("write failed") }
            offset += n
        }
    }

    /// Buffered reader.  Reading a packet one byte per syscall made large
    /// replies (a 24 KB `m` is 48 KB of hex) take tens of milliseconds and left
    /// QEMU blocked writing into a socket the client drained far too slowly.
    private var rxBuffer: [UInt8] = []
    private var rxIndex = 0

    private func bufferedByte(deadline: Date) -> UInt8? {
        if rxIndex < rxBuffer.count {
            let byte = rxBuffer[rxIndex]
            rxIndex += 1
            return byte
        }
        rxBuffer.removeAll(keepingCapacity: true)
        rxIndex = 0
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while Date() < deadline {
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                rxBuffer = Array(chunk[0..<n])
                rxIndex = 1
                return rxBuffer[0]
            }
            if n == 0 { return nil }
            let code = errno
            if code != EAGAIN && code != EWOULDBLOCK && code != EINTR { return nil }
        }
        return nil
    }

    private func readByte(timeout: TimeInterval) -> UInt8? {
        bufferedByte(deadline: Date().addingTimeInterval(timeout))
    }

    private func readPacket(timeout: TimeInterval) throws -> String {
        setSocketTimeout(seconds: max(1, timeout))
        defer { setSocketTimeout(seconds: 30) }
        let deadline = Date().addingTimeInterval(timeout)
        // skip acknowledgements until the start of a packet
        while true {
            guard let byte = bufferedByte(deadline: deadline) else {
                throw Failure.timeout("no reply")
            }
            if byte == 0x24 { break }
            if byte == 0x2B || byte == 0x2D { continue }
        }
        var payload: [UInt8] = []
        while true {
            guard let byte = bufferedByte(deadline: deadline) else {
                throw Failure.timeout("truncated packet")
            }
            if byte == 0x23 { break }
            payload.append(byte)
        }
        _ = bufferedByte(deadline: deadline)   // checksum hi
        _ = bufferedByte(deadline: deadline)   // checksum lo
        try send([0x2B])
        let text = String(decoding: payload, as: UTF8.self)
        NativeInstaller.note("<< " + String(text.prefix(96)) + (text.count > 96 ? "…" : "") + "\n")
        return text
    }

    @discardableResult
    private func command(_ body: String) throws -> String {
        try commandOnce(body)
    }

    @discardableResult
    private func commandOnce(_ body: String) throws -> String {
        drain(2)                     // discard anything stale before we ask
        let bytes = Array(body.utf8)
        let checksum = bytes.reduce(0) { ($0 &+ UInt32($1)) & 0xFF }
        var packet: [UInt8] = [0x24]
        packet += bytes
        packet.append(0x23)
        packet += Array(String(format: "%02x", checksum).utf8)
        try send(packet)
        guard let ack = readByte(timeout: 30) else { throw Failure.timeout(body) }
        if ack == 0x2D { throw Failure.rsp("rejected: \(body.prefix(24))") }
        if ack != 0x2B {
            FileHandle.standardError.write(Data("  [rsp] unexpected byte \(String(format: "%02x", ack)) for \(body.prefix(12))\n".utf8))
        }
        return try readPacket(timeout: 30)
    }

    // MARK: - registers / memory

    private func setRegister(_ index: Int, _ value: UInt32) throws {
        // QEMU's ARM stub wants the value little-endian on the wire.
        let hex = String(format: "%02x%02x%02x%02x",
                         value & 0xFF, (value >> 8) & 0xFF,
                         (value >> 16) & 0xFF, (value >> 24) & 0xFF)
        try command("P\(String(index, radix: 16))=\(hex)")
    }

    private func register(_ index: Int) throws -> UInt32 {
        let raw = try command("p\(String(index, radix: 16))")
        let bytes = Array(hexBytes(raw))
        guard bytes.count >= 4 else { return 0 }
        return UInt32(bytes[0]) | UInt32(bytes[1]) << 8
            | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
    }

    private func readMemory(_ address: UInt32, _ count: Int) throws -> Data {
        let raw = try command("m\(String(address, radix: 16)),\(String(count, radix: 16))")
        return Data(hexBytes(raw))
    }

    private func writeMemory(_ address: UInt32, _ data: Data) throws {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        try command("M\(String(address, radix: 16)),\(String(data.count, radix: 16)):\(hex)")
    }

    private func readU32(_ address: UInt32) throws -> UInt32 {
        let data = try readMemory(address, 4)
        guard data.count >= 4 else { return 0 }
        let b = [UInt8](data)
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }

    private func halt() throws {
        drain(2)
        try send([0x03])
        // QEMU only answers an interrupt while the vCPU is running; an already
        // stopped target stays silent, which is not an error.
        _ = try? readPacket(timeout: 0.6)
    }

    /// Reads and discards whatever is pending, so a late `+`/stop packet from a
    /// previous command cannot desynchronise the next one.
    private func setSocketTimeout(seconds: TimeInterval) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func drain(_ milliseconds: Int32) {
        var short = timeval(tv_sec: 0, tv_usec: milliseconds * 1000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &short, socklen_t(MemoryLayout<timeval>.size))
        var buffer = [UInt8](repeating: 0, count: 1024)
        while Darwin.read(fd, &buffer, buffer.count) > 0 { }
        var normal = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &normal, socklen_t(MemoryLayout<timeval>.size))
    }

    private func resume() throws {
        let bytes = Array("c".utf8)
        let checksum = bytes.reduce(0) { ($0 &+ UInt32($1)) & 0xFF }
        var packet: [UInt8] = [0x24]
        packet += bytes
        packet.append(0x23)
        packet += Array(String(format: "%02x", checksum).utf8)
        try send(packet)
        // Wait for the stub to acknowledge: it only enters the running state
        // once it has done so, and an interrupt sent before that is ignored.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            guard let byte = readByte(timeout: 5) else { break }
            if byte == 0x2B { return }          // '+'
            if byte == 0x2D { throw Failure.rsp("continue rejected") }
            if byte == 0x24 {                   // '$': an unsolicited stop
                while let inner = readByte(timeout: 5), inner != 0x23 { }
                _ = readByte(timeout: 1); _ = readByte(timeout: 1)
                return
            }
        }
    }

    private var hexBytes: (String) -> [UInt8] {
        { text in
            var out: [UInt8] = []
            var index = text.startIndex
            while index < text.endIndex {
                let next = text.index(index, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex
                if let byte = UInt8(text[index..<next], radix: 16) { out.append(byte) }
                index = next
            }
            return out
        }
    }

    // MARK: - public API

    public typealias Progress = (String, Double?) -> Void

    /// Protocol smoke test: N halt / read / continue cycles with no firmware
    /// calls, used to diff this client against the reference implementation.
    public static func selfTest(gdbPort: UInt16, cycles: Int) throws {
        trace = true
        let rsp = try NativeInstaller(port: gdbPort)
        FileHandle.standardError.write(Data("connected\n".utf8))
        try rsp.resume()
        for index in 0..<cycles {
            try rsp.halt()
            let registers = (0..<16).map { try? rsp.register($0) }.map { $0 ?? 0 }
            let xpsr = try rsp.register(25)
            FileHandle.standardError.write(Data(String(
                format: "cycle %d pc=%08x sp=%08x xpsr=%08x\n",
                index, registers[15], registers[13], xpsr).utf8))
            try rsp.resume()
            usleep(250_000)
        }
    }

    /// Writes `payload` to the firmware's staging path and runs the firmware's
    /// own installer.  Registration (the database entry and `rpk_info.json`) is
    /// the firmware's job; the host never fabricates it.
    public static func install(payload: Data, guestPath: String, fileName: String,
                               manifest: RPKManifest?,
                               gdbPort: UInt16,
                               settle: TimeInterval = 60,
                               progress: @escaping Progress) throws {
        var pathBytes = Array(guestPath.utf8)
        pathBytes.append(0)
        guard pathBytes.count <= 0x40 else { throw Failure.io("路径过长") }
        var modeBytes = Array("wb".utf8)
        modeBytes.append(0)

        let rsp = try NativeInstaller(port: gdbPort)
        defer {
            try? rsp.resume()
            rsp.close()
        }
        try rsp.resume()
        if settle > 0 { Thread.sleep(forTimeInterval: settle) }

        // Vendor recipe: only ever touch the firmware from its own event loop,
        // with the framework reported ready.  This is what keeps the call from
        // deadlocking against the launcher (the old "borrow any task" path used
        // to hang here and leave `installState` at 3 until the timeout).
        progress("等待快应用事件循环…", nil)
        let sp = try rsp.waitForSafeContext()

        progress("检查界面就绪…", nil)
        guard try rsp.callSafe(Self.fnRenderer, args: [], sp: sp) != 0 else {
            throw Failure.io("快应用界面还没就绪，请稍后再试")
        }
        let stateNow = (try? rsp.readMemory(Self.installState, 1).first ?? 0) ?? 0
        guard stateNow == 0 else {
            throw Failure.io("上一次安装还没收尾（state=\(stateNow)），请先重启设备")
        }

        progress("写入 \(payload.count) 字节…", 0)
        try rsp.writeMemory(Self.scratch, Data(pathBytes))
        try rsp.writeMemory(Self.scratch + 0x40, Data(modeBytes))
        let handle = try rsp.callSafe(Self.fnOpen,
                                      args: [Self.scratch, Self.scratch + 0x40], sp: sp)
        guard handle != 0, (handle & 0x8000_0000) == 0 else {
            throw Failure.io("open(\(guestPath)) 失败")
        }
        var offset = 0
        while offset < payload.count {
            let end = min(offset + Self.packageChunk, payload.count)
            let block = payload.subdata(in: offset..<end)
            try rsp.writeMemory(Self.buffer, block)
            let written = try rsp.callSafe(Self.fnWrite,
                                           args: [Self.buffer, 1, UInt32(block.count), handle], sp: sp)
            guard Int(Int32(bitPattern: written)) == block.count else {
                throw Failure.io("fwrite 短写 @\(offset)")
            }
            offset = end
            progress("写入 \(offset)/\(payload.count) 字节", Double(offset) / Double(payload.count))
        }
        guard try rsp.callSafe(Self.fnClose, args: [handle], sp: sp) == 0 else {
            throw Failure.io("fclose 失败")
        }

        progress("安装器解包中…", nil)
        try rsp.writeMemory(Self.installState, Data([2]))
        try rsp.writeMemory(Self.scratch, Data(pathBytes))
        let result = try rsp.callSafe(Self.fnInstall, args: [Self.scratch], sp: sp)
        let signed = Int32(bitPattern: result)
        FileHandle.standardError.write(Data("  [inst] install_from_path -> \(signed)\n".utf8))
        guard signed == 0 else { throw Failure.install(signed) }

        // The entry always sets 3 before dispatching; 0 without 3 means the call
        // never really ran (the old false-success bug).
        var accepted = false
        for _ in 0..<20 {
            if (try? rsp.readMemory(Self.installState, 1).first ?? 0) == 3 { accepted = true; break }
            try? rsp.resume()
            usleep(150_000)
            try? rsp.halt()
        }
        guard accepted else {
            throw Failure.io("固件没有接受安装（状态没有进入解包）")
        }

        // Detach: the unpack runs on the guest CPU and a GDB client slows it
        // down (and, worse, halts it whenever it attaches).
        try rsp.resume()
        rsp.close()
        progress("固件解包中…", nil)
    }

    private func waitForSafeContext(timeout: TimeInterval = 45) throws -> UInt32 {
        let deadline = Date().addingTimeInterval(timeout)
        // The stub only accepts a breakpoint while the target is stopped.
        try halt()
        try command("Z0,\(String(Self.safeContext, radix: 16)),2")
        defer { _ = try? command("z0,\(String(Self.safeContext, radix: 16)),2") }
        try resume()
        var lastPC: UInt32 = 0
        var lastNote = ""
        var stops = 0
        while Date() < deadline {
            // Only inspect registers after an actual stop packet.  Reading them
            // while the guest runs returns whatever the stub has, which is how
            // a "qualified frame" used to be reported on a running CPU.
            guard (try? readPacket(timeout: 2.5)) != nil else { continue }
            let pc = (try? register(15)) ?? 0
            lastPC = pc
            stops += 1
            if (pc & ~UInt32(1)) == Self.safeContext {
                let xpsr = (try? register(25)) ?? 1
                let r4 = (try? register(4)) ?? 0
                let loop = (try? readU32(Self.eventLoopGuard)) ?? 0
                let ready = (try? readU32(Self.configReadyGuard)) ?? 0
                lastNote = "xpsr=" + String(xpsr, radix: 16) + " r4=" + String(r4, radix: 16)
                    + " loop=" + String(loop, radix: 16) + " ready=" + String(ready, radix: 16)
                // The vendor guard also compares r4 with the loop pointer, but on
                // this build the event loop is entered with a different r4
                // (measured: r4=0x3C507808 / 0x3C3E4EB0 while loop=0x3C3E3438),
                // so that check rejected every hit — 1151 stops in 15 s.  The
                // address itself is only executed by the loop thread, which is
                // the property that matters.
                // Vendor condition: only the loop entry that carries the loop
                // pointer in r4 is the qualified frame.  Measured: our own call
                // returns carry a different r4 (0x3C3DB570) while the natural
                // entries carry the loop pointer, so calling from the qualified
                // entry is what keeps the return address in sync.
                if (xpsr & 0x1FF) == 0, loop != 0, ready != 0, r4 == loop {
                    return try register(13)
                }
            }
            try resume()
        }
        FileHandle.standardError.write(Data(
            "  [ctx] timeout stops=\(stops) lastPC=\(String(lastPC, radix: 16)) \(lastNote)\n".utf8))
        throw Failure.timeout("固件没有进入快应用事件循环（safe_context）")
    }

    /// True while a call has been issued and its verified return has not been
    /// seen.  An in-flight call owns the guest stack; issuing a second one
    /// corrupts it, so callers must stop instead of retrying.
    private var inFlight = false

    /// A call may only be issued from a healthy frame; cleanup calls check this
    /// so a failed call is never followed by more traffic.
    var canCall: Bool { !inFlight && !closed }


    /// Runs `target(args…)` and returns only when the CPU is back at the
    /// qualified event-loop frame with the *same* stack pointer — the vendor
    /// tooling's verified native return.
    ///
    /// The stub has no conditional breakpoints, so the stop is inspected here:
    /// a stop that does not restore our frame is either another task's loop
    /// entry or a fault, and is never treated as this call's return.
    ///
    /// Stack discipline is the part that matters: the call runs on the loop's
    /// own frame (`sp` untouched, return address `safe_context|1`).  Moving SP
    /// down by a frame "to be safe" breaks the loop frame the firmware returns
    /// into, and the damage only surfaces tens of calls later as a dead device.
    private func callSafe(_ target: UInt32, args: [UInt32], sp: UInt32,
                          timeout: TimeInterval = 20) throws -> UInt32 {
        _ = sp   // kept for call-site readability; the live frame decides
        guard !inFlight else {
            throw Failure.rsp("上一次原生调用尚未返回，拒绝继续调用")
        }
        try command("Z0,\(String(Self.safeContext, radix: 16)),2")
        defer { _ = try? command("z0,\(String(Self.safeContext, radix: 16)),2") }
        // The parked stack pointer is read fresh for every call: registering a
        // face can rebuild the UI task, and the loop then parks on a different
        // stack.  Comparing against a value captured once per session reported
        // a healthy return as a fault.
        let started = Date()
        let returnSP = try register(13)
        for (index, value) in args.enumerated() { try setRegister(index, value) }
        try setRegister(14, Self.safeContext | 1)
        try setRegister(15, target | 1)
        inFlight = true
        try resume()
        let deadline = Date().addingTimeInterval(timeout)
        var resumes = 0
        while Date() < deadline {
            _ = try? readPacket(timeout: max(1, deadline.timeIntervalSinceNow))
            let pc = try register(15)
            let spNow = try register(13)
            if (pc & ~UInt32(1)) == Self.safeContext {
                // Another task (or a preempted loop) can reach the same
                // address while our callee runs.  That is not a fault and not
                // our return: let the guest continue until the frame that
                // carries our own stack pointer comes back.
                if spNow != returnSP {
                    resumes += 1
                    if resumes > 100_000 { throw Failure.timeout("原生调用没有回到事件循环") }
                    try resume()
                    continue
                }
                let xpsr = try register(25)
                let r4 = try register(4)
                let loop = (try? readU32(Self.eventLoopGuard)) ?? 0
                if (xpsr & 0x1FF) == 0, loop != 0, r4 == loop {
                    inFlight = false
                    let value = try register(0)
                    let spent = Date().timeIntervalSince(started)
                    if spent > 0.25 {
                        FileHandle.standardError.write(Data(String(
                            format: "  [slow] %08x -> %08x  %.2fs\n", target, value, spent).utf8))
                    }
                    return value
                }
                resumes += 1
                if resumes > 100_000 { throw Failure.timeout("原生调用没有回到事件循环") }
                try resume()
                continue
            }
            // A stop anywhere else while a call is in flight is a fault: keep
            // the CPU halted, never write registers, and report the address.
            inFlight = false
            throw Failure.rsp("原生调用在 \(String(pc, radix: 16)) 停下（sp=\(String(spNow, radix: 16))）")
        }
        inFlight = false
        try? halt()
        throw Failure.timeout("原生调用没有回到事件循环")
    }

    /// Removes an installed quick-app through the firmware's own request entry.
    ///
    /// Success is only reported after `/data/apps.json` — read back through the
    /// firmware's own `fopen`/`fread` — no longer lists the package.  Nothing is
    /// tapped on the panel and the device is not rebooted.
    public static func uninstall(package: String, gdbPort: UInt16,
                                 progress: @escaping Progress) throws {
        var bytes = Array(package.utf8)
        bytes.append(0)
        guard bytes.count <= 200 else { throw Failure.io("包名过长") }

        do {
            let rsp = try NativeInstaller(port: gdbPort)
            defer { rsp.close() }
            try rsp.resume()

            progress("等待快应用事件循环…", nil)
            let sp = try rsp.waitForSafeContext()

            progress("检查界面就绪…", nil)
            let renderer = try rsp.callSafe(Self.fnRenderer, args: [], sp: sp)
            guard renderer != 0 else {
                throw Failure.io("快应用界面还没就绪，请稍后再试")
            }

            try rsp.writeMemory(Self.scratch, Data(bytes))
            progress("请求固件卸载…", nil)
            let result = try rsp.callSafe(Self.fnUninstallApp, args: [Self.scratch], sp: sp)
            let accepted = Int32(bitPattern: result)
            FileHandle.standardError.write(Data("  [qapp] uninstall -> \(accepted)\n".utf8))
            guard accepted != 0 else {
                throw Failure.io("固件拒绝了卸载请求（应用可能没在运行列表里）")
            }
            try rsp.resume()
        }

        // The deletion is deferred until the app's VM stops, so the registry is
        // the only honest completion signal.
        progress("等待固件删除…", nil)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.6)
            if let listing = try? Self.readGuestFile("/data/apps.json", port: gdbPort,
                                                     maxBytes: 256 * 1024),
               !String(decoding: listing, as: UTF8.self).contains(package) {
                progress("已卸载", 1.0)
                return
            }
        }
        throw Failure.io("固件接受了卸载，但 /data/apps.json 里仍能读到 \(package)")
    }

    /// Reads a guest file through the firmware's own stdio, using the same
    /// qualified call primitive (no borrowed task, no landing breakpoint).
    static func readGuestFile(_ path: String, port: UInt16, maxBytes: Int,
                              timeout: TimeInterval = 45) throws -> Data {
        let rsp = try NativeInstaller(port: port)
        defer { rsp.close() }
        try rsp.resume()
        let sp = try rsp.waitForSafeContext(timeout: timeout)

        var pathBytes = Array(path.utf8); pathBytes.append(0)
        var modeBytes = Array("rb".utf8); modeBytes.append(0)
        guard pathBytes.count <= 0x40 else { throw Failure.io("路径过长") }
        try rsp.writeMemory(Self.scratch, Data(pathBytes))
        try rsp.writeMemory(Self.scratch + 0x40, Data(modeBytes))
        let handle = try rsp.callSafe(Self.fnOpen,
                                      args: [Self.scratch, Self.scratch + 0x40], sp: sp)
        guard handle != 0, (handle & 0x8000_0000) == 0 else {
            throw Failure.io("open(\(path)) 失败")
        }
        defer { if rsp.canCall { _ = try? rsp.callSafe(Self.fnClose, args: [handle], sp: sp) } }

        var out = Data()
        while out.count < maxBytes {
            let want = min(Self.chunk, maxBytes - out.count)
            let got = try rsp.callSafe(Self.fnRead,
                                       args: [Self.buffer, 1, UInt32(want), handle], sp: sp)
            let n = Int(Int32(bitPattern: got))
            guard n > 0 else { break }
            out.append(try rsp.readMemory(Self.buffer, n))
            if n < want { break }
        }
        return out
    }

    // MARK: - watch faces

    public struct Watchface: Sendable, Identifiable, Equatable {
        public var id: String
        public var name: String
        public var inUse: Bool
        public init(id: String, name: String, inUse: Bool) {
            self.id = id
            self.name = name
            self.inUse = inUse
        }
    }

    /// `/data/app/watchface/watchface_list.json` entries.  The root object also
    /// carries firmware/update bookkeeping; only the list matters here.
    static func watchfaceEntries(_ data: Data) -> [[String: Any]] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["watchface_list"] as? [[String: Any]] else { return [] }
        return list
    }

    /// The entry marked `in_use` is the face the firmware is showing.
    /// Factory faces carry a plain `name`; downloaded ones read back empty there
    /// and keep the display name in `name_translation` (`language` 0 = English,
    /// 1/2 = Chinese).  Reading only `name` is why the list showed nothing for
    /// every market face.
    static func displayName(_ entry: [String: Any]) -> String? {
        if let name = entry["name"] as? String, !name.isEmpty { return name }
        if let items = entry["name_translation"] as? [[String: Any]] {
            for language in ["1", "2", "0"] {
                if let hit = items.first(where: { ($0["language"] as? String) == language }),
                   let text = hit["translation"] as? String, !text.isEmpty {
                    return text
                }
            }
            if let hit = items.first(where: { !(($0["translation"] as? String) ?? "").isEmpty }),
               let text = hit["translation"] as? String {
                return text
            }
        }
        return nil
    }

    /// Reads the firmware's own watch-face index.
    public static func listWatchfaces(gdbPort: UInt16, timeout: TimeInterval = 20) throws -> [Watchface] {
        let data = try readGuestFile(watchfaceListPath, port: gdbPort, maxBytes: 1 << 20, timeout: timeout)
        return watchfaceEntries(data).compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
            if (entry["is_delete"] as? String) == "1" { return nil }
            if (entry["type"] as? String) == "2" { return nil }   // always-on faces
            let name = displayName(entry) ?? id
            return Watchface(id: id, name: name, inUse: (entry["in_use"] as? String) == "1")
        }
    }

}
