import Foundation

/// Owns one `qemu-system-arm` child process and the sockets it exposes.
public actor QEMUProcess {
    public enum LaunchError: LocalizedError {
        case engineMissing(URL)
        case exitedEarly(code: Int32, log: String)
        case qmpTimeout
        case vncTimeout

        public var errorDescription: String? {
            switch self {
            case .engineMissing(let url): "找不到 QEMU 引擎：\(url.path)"
            case .exitedEarly(let code, let log): "QEMU 提前退出（\(code)）：\n\(log.suffix(1200))"
            case .qmpTimeout: "等待 QMP 就绪超时"
            case .vncTimeout: "等待 VNC 就绪超时"
            }
        }
    }

    public struct Endpoints: Sendable {
        public var qmpPort: UInt16
        public var vncPort: UInt16
        public var uartPorts: [UInt16]
        /// GDB stub port; the native installer drives the guest CPU through it.
        public var gdbPort: UInt16
    }

    public private(set) var endpoints: Endpoints?
    public private(set) var isRunning = false
    public private(set) var processIdentifier: Int32 = 0

    private var process: Process?
    /// Boxed so the (nonisolated) Process termination handler can read it.
    private final class ExitBox: @unchecked Sendable {
        var handler: (@Sendable (Int32) -> Void)?
    }
    private let exitBox = ExitBox()
    private var logHandle: FileHandle?
    private let instance: Instance
    private let engineURL: URL
    private let extraArguments: [String]

    public init(instance: Instance, engineURL: URL, extraArguments: [String] = []) {
        self.instance = instance
        self.engineURL = engineURL
        self.extraArguments = extraArguments
    }

    public var logURL: URL { instance.logDirectory.appendingPathComponent("qemu.log") }

    /// Called when the engine exits after `start()` returned. The session uses
    /// it to flip the UI out of "running" instead of showing a frozen device.
    public func setExitHandler(_ handler: @escaping @Sendable (Int32) -> Void) {
        exitBox.handler = handler
        process?.terminationHandler = { finished in
            self.exitBox.handler?(finished.terminationStatus)
        }
    }

    /// Engines left behind by a previous session keep their ports bound and
    /// burn CPU, which makes the next launch race and fail.  Match only this
    /// engine binary plus this instance directory, so other applications'
    /// emulators are never touched.
    public static func reapOrphans(enginePath: String, instancePath: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-A", "-o", "pid=,args="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            guard line.contains(enginePath), line.contains(instancePath) else { continue }
            let fields = line.split(separator: " ", maxSplits: 1)
            guard let pid = Int32(fields[0]), pid != getpid() else { continue }
            kill(pid, SIGTERM)
            usleep(250_000)
            kill(pid, SIGKILL)
        }
    }

    public func start(vncDisplay: UInt16? = nil, uartPorts boundPorts: [UInt16] = [], paused: Bool = true) async throws -> Endpoints {
        guard FileManager.default.isExecutableFile(atPath: engineURL.path) else {
            throw LaunchError.engineMissing(engineURL)
        }
        try instance.prepareDirectories()
        // A stale engine from a previous session still owns its ports and CPU;
        // clear this instance's leftovers before competing with them.
        QEMUProcess.reapOrphans(enginePath: engineURL.path, instancePath: instance.directory.path)

        let qmp = try PortAllocator.freePort()
        // freePort() returns the first free port in 5600...6600 and releases it,
        // so a second call hands out the same number and QEMU cannot bind the
        // gdb stub. Pick explicitly, skipping what is already taken.
        var gdb: UInt16 = 0
        for candidate in UInt16(5600)...UInt16(6600)
        where candidate != qmp && !boundPorts.contains(candidate) && PortAllocator.isFree(candidate) {
            gdb = candidate
            break
        }
        guard gdb != 0 else {
            throw LaunchError.qmpTimeout
        }
        let display: UInt16
        if let vncDisplay {
            display = vncDisplay
        } else {
            // Keep the VNC listener away from the QMP/GDB ports.
            var chosen: UInt16 = 5901
            for candidate in UInt16(5901)...UInt16(5999)
            where candidate != qmp && candidate != gdb && PortAllocator.isFree(candidate) {
                chosen = candidate
                break
            }
            display = chosen - 5900
        }
        let vncPort = 5900 + display
        let uartPorts = boundPorts

        var machine = "bes1503"
        var options: [(String, String)] = [
            ("hardware-config", instance.profile.hardwareConfig.path),
            ("resource-image", instance.profile.resource.path),
            ("nor-fs-image", instance.profile.norSeed.path),
            ("flash-state", instance.profile.flashState.path),
            ("gpu-scanout-bridge", "off"),
        ]
        for (key, value) in instance.profile.machineOptions.sorted(by: { $0.key < $1.key }) {
            options.append((key, value))
        }
        machine += options.map { ",\($0.0)=\($0.1)" }.joined()

        var arguments: [String] = [
            "-L", engineURL.deletingLastPathComponent().appendingPathComponent("share/qemu").path,
            "-M", machine,
            "-kernel", instance.profile.kernel.path,
            "-display", "vnc=127.0.0.1:\(display)",
            "-monitor", "none",
            "-qmp", "tcp:127.0.0.1:\(qmp),server=on,wait=off",
            "-gdb", "tcp:127.0.0.1:\(gdb),server=on,wait=off",
            "-name", "\(instance.profile.displayName) — \(instance.profile.firmwareVersion)",
            // No -d/-D: the engine logs per-MSR and per-AON-register at these
            // masks, which is a hot-path write per instruction and dominated
            // the frame budget (tens of KB/s of log while idle).
        ]
        // Single-threaded TCG: the firmware is one Cortex-M33 core, and the
        // multi-threaded translation path spends its time on cross-vCPU locking.
        // This is the same accel mode the vendor tooling launches with.
        arguments += ["-accel", "tcg,thread=single"]
        if paused { arguments.append("-S") }
        for (index, port) in uartPorts.enumerated() {
            arguments += [
                "-chardev", "socket,id=uart\(index),host=127.0.0.1,port=\(port)",
                "-serial", "chardev:uart\(index)",
            ]
        }
        arguments += extraArguments

        let process = Process()
        process.executableURL = engineURL
        process.arguments = arguments
        process.currentDirectoryURL = instance.directory
        // Idle throttling: macOS demotes long-idle processes to background QoS
        // and coalesces their timers, which showed up as "first touch after a
        // pause is seconds late, then it speeds up".  Ask for interactive
        // service explicitly instead.
        process.qualityOfService = .userInteractive
        // No DYLD_LIBRARY_PATH: it forced the engine to pick up the bundled
        // (older) dylibs ahead of the ones it was actually linked against,
        // which aborted dyld on a missing symbol.
        process.environment = ProcessInfo.processInfo.environment

        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: logURL)
        // Both streams land in the same file: QEMU prints some startup errors
        // to stdout, and losing them makes a silent exit undiagnosable.
        process.standardOutput = handle
        process.standardError = handle

        process.terminationHandler = { finished in
            self.exitBox.handler?(finished.terminationStatus)
        }
        try process.run()
        self.process = process
        self.logHandle = handle
        self.processIdentifier = process.processIdentifier
        self.isRunning = true
        self.endpoints = Endpoints(qmpPort: qmp, vncPort: vncPort, uartPorts: uartPorts, gdbPort: gdb)

        try await waitForQMP(port: qmp, timeout: 15)
        return Endpoints(qmpPort: qmp, vncPort: vncPort, uartPorts: uartPorts, gdbPort: gdb)
    }

    private func waitForQMP(port: UInt16, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let process, !process.isRunning {
                throw LaunchError.exitedEarly(code: process.terminationStatus, log: logText())
            }
            if Self.canConnect(port: port) { return }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw LaunchError.qmpTimeout
    }

    /// A QMP server accepts a single client, so probing must not keep the socket.
    private static func canConnect(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    public func logText() -> String {
        (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    }

    public func terminate(gracefully: Bool = true) {
        guard let process else { return }
        if process.isRunning {
            if gracefully {
                process.terminate()
                let deadline = Date().addingTimeInterval(5)
                while process.isRunning && Date() < deadline {
                    usleep(50_000)
                }
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        try? logHandle?.close()
        self.process = nil
        isRunning = false
    }
}
