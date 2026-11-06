import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VelaCore

/// Local control port for testing the shipped app.
///
/// The port is the app's own interface: every command runs the *same*
/// `SessionStore` method the corresponding button runs, so a test through this
/// socket exercises the user path and nothing else.  It listens on 127.0.0.1
/// only and speaks one JSON object per line, in and out.  Watch-face install,
/// uninstall and switch have no commands: that path is disabled in the UI too.
///
///     {"cmd":"status"}
///     {"cmd":"install","path":"/abs/file.rpk"}
///     {"cmd":"uninstall","package":"com.example.app"}
///     {"cmd":"apps"}
///     {"cmd":"wflist"}          // read-only watch-face listing
///     {"cmd":"guest"}
///     {"cmd":"shot"}
///     {"cmd":"tap","x":168,"y":300}
///     {"cmd":"longpress","x":70,"y":300}
///     {"cmd":"swipe","up":true}
///     {"cmd":"boot"} / {"cmd":"restart"}
///     {"cmd":"quit"}
///
/// Disable with `--no-control-port`; change the port with `--control-port N`
/// or `VS_CONTROL_PORT=N`.
@MainActor
final class ControlPort {
    static let shared = ControlPort()
    static let defaultPort: UInt16 = 4731

    private weak var store: SessionStore?
    private var listenFD: Int32 = -1
    private(set) var port: UInt16 = 0
    private(set) var isListening = false

    /// Reads the port from the command line / environment.
    static func configuredPort() -> UInt16? {
        let args = CommandLine.arguments
        if args.contains("--no-control-port") { return nil }
        if let index = args.firstIndex(of: "--control-port"), index + 1 < args.count,
           let value = UInt16(args[index + 1]) {
            return value
        }
        if let raw = ProcessInfo.processInfo.environment["VS_CONTROL_PORT"], let value = UInt16(raw) {
            return value
        }
        return defaultPort
    }

    func start(store: SessionStore) {
        self.store = store
        guard let wanted = Self.configuredPort() else {
            FileHandle.standardError.write(Data("  [ctl] disabled\n".utf8))
            return
        }
        var fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = wanted.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            FileHandle.standardError.write(Data("  [ctl] bind \(wanted) failed\n".utf8))
            Darwin.close(fd)
            return
        }
        listenFD = fd
        port = wanted
        isListening = true
        FileHandle.standardError.write(Data("  [ctl] listening 127.0.0.1:\(wanted)\n".utf8))
        let queue = DispatchQueue(label: "vela.control.accept", qos: .userInitiated)
        queue.async { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { break }
                DispatchQueue.global(qos: .userInitiated).async {
                    self?.serve(client: client)
                }
            }
        }
    }

    func stop() {
        isListening = false
        if listenFD >= 0 { Darwin.close(listenFD); listenFD = -1 }
    }

    // MARK: - connection

    /// One line in, one line out, until the peer hangs up.
    nonisolated private func serve(client: Int32) {
        var noPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout<Int32>.size))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(client, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                guard !line.isEmpty else { continue }
                let reply = replySemaphore(for: Data(line))
                var out = reply
                out.append(0x0A)
                out.withUnsafeBytes { raw in
                    var offset = 0
                    while offset < raw.count {
                        let wrote = Darwin.write(client, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                        if wrote <= 0 { return }
                        offset += wrote
                    }
                }
                if reply.contains("\"quit\":true".utf8) {
                    Darwin.close(client)
                    return
                }
            }
        }
        Darwin.close(client)
    }

    /// Runs the command on the main actor and waits for it to finish.
    nonisolated private func replySemaphore(for line: Data) -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ReplyBox()
        Task { @MainActor in
            let reply = await self.handle(line: line)
            box.data = reply
            semaphore.signal()
        }
        semaphore.wait()
        return box.data ?? Data(#"{"ok":false,"error":"no reply"}"#.utf8)
    }

    private final class ReplyBox: @unchecked Sendable {
        var data: Data?
    }

    // MARK: - commands

    private func handle(line: Data) async -> Data {
        let response = await dispatch(line: line)
        // A GDB attach leaves the vCPU stopped in QEMU; hand it back so a
        // read can never look like a frozen device.
        await store?.resumeGuest()
        return response
    }

    private func dispatch(line: Data) async -> Data {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let cmd = object["cmd"] as? String else {
            return Self.encode(["ok": false, "error": "bad json"])
        }
        guard let store else { return Self.encode(["ok": false, "error": "no store"]) }
        let started = Date()

        switch cmd {
        case "status":
            return Self.encode(status(store))

        case "install":
            guard let path = object["path"] as? String else {
                return Self.encode(["ok": false, "error": "path?"])
            }
            guard !store.isInstalling else {
                return Self.encode(["ok": false, "error": "busy"])
            }
            // Native path only.  This is exactly what the 「安装」button does:
            // hand the file to `installPackage` and wait for the app to report
            // completion.  No readiness probes, no synthetic touches — the
            // number we measure has to be the install itself.
            let mark = store.logLines.count
            store.installPackage(from: URL(fileURLWithPath: path))
            let finished = await waitForIdle(store)
            var reply = status(store)
            let lines = Array(store.logLines.dropFirst(mark))
            let failed = lines.contains { $0.contains("失败") }
            reply["ok"] = finished && !failed
            reply["elapsed"] = Date().timeIntervalSince(started)
            reply["log"] = lines
            if !finished { reply["error"] = "install did not finish" }
            else if failed { reply["error"] = lines.last ?? "failed" }
            return Self.encode(reply)

        case "uninstall":
            guard let package = object["package"] as? String else {
                return Self.encode(["ok": false, "error": "package?"])
            }
            guard !store.isInstalling else {
                return Self.encode(["ok": false, "error": "busy"])
            }
            let mark = store.logLines.count
            let target = store.nativePackages.first { $0.package == package }
                ?? SessionStore.NativePackage(package: package, name: package, version: "")
            store.uninstallNative(target)
            let finished = await waitForIdle(store)
            var reply = status(store)
            let lines = Array(store.logLines.dropFirst(mark))
            let failed = lines.contains { $0.contains("失败") }
            reply["ok"] = finished && !failed
            reply["elapsed"] = Date().timeIntervalSince(started)
            reply["log"] = lines
            if !finished { reply["error"] = "uninstall did not finish" }
            else if failed { reply["error"] = lines.last ?? "failed" }
            return Self.encode(reply)

        case "rescan":
            await store.refreshPackages()
            return Self.encode(status(store))

        case "wflist":
            await store.refreshPackages()
            return Self.encode(["ok": true, "watchfaces": store.watchfaces.map {
                ["id": $0.id, "name": $0.name, "inUse": $0.inUse]
            }])

        case "console":
            let limit = object["chars"] as? Int ?? 4000
            return Self.encode(["ok": true,
                                "chars": store.console.count,
                                "text": String(store.console.suffix(limit))])

        case "shot":
            let directory = object["dir"] as? String ?? NSTemporaryDirectory()
            let name = object["name"] as? String ?? "shot-\(Int(Date().timeIntervalSince1970))"
            do {
                let path = try Self.writePNG(store: store, directory: directory, name: name)
                return Self.encode(["ok": true, "path": path,
                                    "frames": store.frameCount,
                                    "size": [Int(store.panelSize.width), Int(store.panelSize.height)]])
            } catch {
                return Self.encode(["ok": false, "error": error.localizedDescription])
            }

        case "tap", "longpress":
            guard let x = object["x"] as? Int, let y = object["y"] as? Int else {
                return Self.encode(["ok": false, "error": "x?/y?"])
            }
            if cmd == "tap" {
                await store.controlTap(x: x, y: y)
            } else {
                await store.controlLongPress(x: x, y: y)
            }
            return Self.encode(["ok": true])

        case "swipe":
            if let left = object["left"] as? Bool {
                await store.controlSwipe(left: left)
            } else {
                await store.controlSwipe(up: object["up"] as? Bool ?? true)
            }
            return Self.encode(["ok": true])

        case "boot":
            store.boot()
            return Self.encode(["ok": true])

        case "guestreboot":
            store.resetDevice()
            return Self.encode(["ok": true])

        case "reset":
            store.resetDeviceStorage()
            return Self.encode(["ok": true])

        case "restart":
            store.restart()
            return Self.encode(["ok": true])

        case "quit":
            store.shutdown()
            return Self.encode(["ok": true, "quit": true])

        default:
            return Self.encode(["ok": false, "error": "unknown cmd \(cmd)"])
        }
    }

    private func waitForIdle(_ store: SessionStore, limit: TimeInterval = 240) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        // The task may prepare first (refresh the device lists) before it flips
        // the busy flag, so give it a moment to start before watching for idle.
        for _ in 0..<30 {
            if store.isInstalling { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        while Date() < deadline {
            if !store.isInstalling { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private func status(_ store: SessionStore) -> [String: Any] {
        var reply: [String: Any] = [
            "ok": true,
            "phase": store.phase.label,
            "running": store.phase.isRunning,
            "installing": store.isInstalling,
            "frames": store.frameCount,
        ]
        if let stage = store.installStage { reply["stage"] = stage }
        if let fraction = store.installFraction { reply["fraction"] = fraction }
        reply["log"] = Array(store.logLines.suffix(6))
        reply["installed"] = store.nativePackages.map {
            ["package": $0.package, "name": $0.name, "version": $0.version]
        }
        return reply
    }

    // MARK: - helpers

    private static func encode(_ object: [String: Any]) -> Data {
        let clean = object.compactMapValues { value -> Any? in
            if let optional = value as? AnyOptional, optional.isNil { return nil }
            return value
        }
        return (try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys]))
            ?? Data(#"{"ok":false,"error":"encode"}"#.utf8)
    }

    private static func writePNG(store: SessionStore, directory: String, name: String) throws -> String {
        if let image = store.frame {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw NSError(domain: "ControlPort", code: 1, userInfo: [NSLocalizedDescriptionKey: "png destination"])
            }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else {
                throw NSError(domain: "ControlPort", code: 2, userInfo: [NSLocalizedDescriptionKey: "png write"])
            }
            return url.path
        }
        // No CGImage yet: write the raw BGRA buffer next to a PPM-friendly dump.
        let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).bgra")
        try Data(store.framePixels).write(to: url)
        return url.path
    }
}

/// Lets `encode` drop nil-valued optionals stored in `[String: Any]`.
private protocol AnyOptional {
    var isNil: Bool { get }
}

extension Optional: AnyOptional {
    var isNil: Bool { self == nil }
}
