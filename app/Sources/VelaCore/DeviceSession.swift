import Foundation
import CryptoKit

/// Drives one device instance end to end: QEMU process, QMP control,
/// VNC display and the two UART channels.
public actor DeviceSession {
    public enum State: String, Sendable {
        case idle, starting, running, paused, stopping, failed
    }

    public private(set) var state: State = .idle
    public private(set) var lastError: String?
    /// Invoked when the engine dies while the session believes it is running.
    public var onUnexpectedExit: (@Sendable (String) -> Void)?

    private let instance: Instance
    private let engineURL: URL
    private var process: QEMUProcess?
    private var qmp: QMPClient?
    private var rfb: RFBClient?
    private var uarts: [UARTChannel] = []
    /// An idle sleep freezes the guest mid-boot: the emulated clock stops, the
    /// firmware's timeouts fire late and the UI can take minutes to appear.
    /// Hold an activity assertion for as long as a session is live.
    private var activity: NSObjectProtocol?

    public init(instance: Instance, engineURL: URL) {
        self.instance = instance
        self.engineURL = engineURL
    }

    /// Panel size after the machine's host-side rotation.
    public var displaySize: CGSize {
        let rotation = Int(instance.profile.machineOptions["display-rotation"] ?? "0") ?? 0
        let base = instance.profile.displaySize
        return rotation % 180 == 90 ? CGSize(width: base.height, height: base.width) : base
    }
    public private(set) var qmpPort: UInt16?
    public private(set) var gdbPort: UInt16?

    /// Boots the firmware. Returns once the guest is running and VNC is up.
    public func start() async throws -> RFBClient {
        guard state == .idle || state == .failed else {
            throw NSError(domain: "DeviceSession", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "实例已在运行"])
        }
        state = .starting
        do {
            // The activation bypass is data, not a machine option: it ships
            // inside the generated `/misc/factory.prop` (see DeviceIdentity).
            let profile = instance.profile

            // The UART chardevs are QEMU-side clients: the listeners must exist
            // before QEMU starts, otherwise it exits on connect failure.
            var channels: [UARTChannel] = []
            for index in 0..<2 { channels.append(try UARTChannel(index: index, port: 0)) }
            // The virtual phone lives inside the engine: it opens the LE link
            // from the peripheral side once the firmware advertises, so there
            // is no host-side HCI socket to race with the boot.
            let process = QEMUProcess(instance: Instance(id: instance.id, profile: profile, directory: instance.directory),
                                      engineURL: engineURL)
            await process.setExitHandler { [weak self] status in
                Task { await self?.handleEngineExit(status) }
            }
            // The virtual phone is opt-in: the developer attaches it from the
            // pairing screen, so the machine starts without one.
            let endpoints = try await process.start(uartPorts: channels.map(\.port), paused: true)
            self.process = process
            self.qmpPort = endpoints.qmpPort
            self.gdbPort = endpoints.gdbPort

            // The stub needs a moment to listen; a single connect attempt made
            // the first launch fail unless the user clicked start again.
            var connected: QMPClient?
            var connectError: Error?
            for _ in 0..<40 {
                do {
                    let candidate = try QMPClient(port: endpoints.qmpPort)
                    try await candidate.handshake()
                    connected = candidate
                    break
                } catch {
                    connectError = error
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            guard let qmp = connected else {
                throw connectError ?? NSError(domain: "DeviceSession", code: 2,
                                              userInfo: [NSLocalizedDescriptionKey: "控制通道未就绪"])
            }
            self.qmp = qmp

            uarts = channels

            var rfb: RFBClient?
            for _ in 0..<40 {
                if let client = try? RFBClient.connect(port: endpoints.vncPort) { rfb = client; break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard let rfb else {
                throw NSError(domain: "DeviceSession", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "显示通道未就绪"])
            }
            self.rfb = rfb

            _ = try await qmp.call("cont")
            state = .running
            beginActivity()
            return rfb
        } catch {
            state = .failed
            lastError = error.localizedDescription
            await shutdown()
            throw error
        }
    }

    public func setOnUnexpectedExit(_ handler: @escaping @Sendable (String) -> Void) {
        onUnexpectedExit = handler
    }

    private func handleEngineExit(_ status: Int32) {
        guard state == .running || state == .paused else { return }
        state = .failed
        let message = "引擎意外退出（exit \(status)），请重新启动"
        lastError = message
        onUnexpectedExit?(message)
    }

    /// Temporarily stops the guest (QMP `stop`), keeping state intact.
    public func pause() async throws {
        guard let qmp else { return }
        _ = try await qmp.call("stop")
        state = .paused
    }

    public func resume() async throws {
        guard let qmp else { return }
        _ = try await qmp.call("cont")
        state = .running
    }

    public func reset() async throws {
        guard let qmp else { return }
        _ = try await qmp.call("system_reset")
        state = .running
    }

    public func screenshot(to url: URL) async throws {
        guard let qmp else { return }
        _ = try await qmp.call("screendump", ["filename": url.path])
    }

    /// Charger/battery injection. `charger-state` is a QOM struct with exactly
    /// `charging:Bool` and `level:Int` (discovered from the property's errors).
    /// Only the charging state is meaningful: the firmware derives the level
    /// from it, so a host-supplied level is ignored by the guest.
    public func setCharger(charging: Bool) async throws {
        guard let qmp else { return }
        let payload: [String: Any] = ["value": ["charging": charging, "level": charging ? 100 : 62]]
        let data = try JSONSerialization.data(withJSONObject: [
            "path": "/machine", "property": "charger-state",
        ].merging(payload) { $1 })
        guard let json = String(data: data, encoding: .utf8) else { return }
        _ = try await qmp.callRaw("qom-set", argumentsJSON: json)
    }

    /// Reads back what the firmware reports after a charger change.
    public func chargerState() async -> (charging: Bool, level: Int)? {
        guard let json = await chargerStateJSON(), let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let charging = object["charging"] as? Bool ?? false
        let level = object["level"] as? Int ?? 0
        return (charging, level)
    }

    /// JSON-encoded so the value can cross the actor boundary.
    public func chargerStateJSON() async -> String? {
        guard let qmp else { return nil }
        do {
            let data = try await qmp.callRaw("qom-get", argumentsJSON: #"{"path":"/machine","property":"charger-state"}"#)
            return data.flatMap { String(data: $0, encoding: .utf8) } ?? "empty"
        } catch {
            return "ERR \(error.localizedDescription)"
        }
    }

    /// Installs a quick-app by driving the guest CPU directly (see
    /// `NativeInstaller`). This is the path that actually reaches the firmware:
    /// the MASS catalog only records a Bluetooth transfer that never happens in
    /// an emulated session.
    public func nativeInstall(path: String,
                              guestName: String? = nil,
                              manifest: RPKManifest? = nil,
                              settle: TimeInterval = 0,
                              progress: @escaping @Sendable (String, Double?) -> Void) async throws {
        guard let gdbPort else {
            throw NSError(domain: "DeviceSession", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "设备还没启动"])
        }
        let url = URL(fileURLWithPath: path)
        let payload = try Data(contentsOf: url)
        // The firmware names staged packages by their MD5.  Staging under the
        // original file name makes the installer accept the file and then do
        // nothing (no directory is created), so match MBS and use the digest.
        let digest = Insecure.MD5.hash(data: payload)
            .map { String(format: "%02x", $0) }.joined()
        let name = guestName ?? digest
        let guestPath = "/data/mass/\(name)"

        // No input during the install.  Work/re/INSTALL-NOTES.md §10.5 measured
        // what a periodic tap does here: touch reloads the UI module, the
        // unpack thread is interrupted and restarted, `installState` sticks at
        // 3 and the unpack never finishes.  The screen is woken *before* the
        // install starts, by the user, and then left alone.
        try await Task.detached(priority: .userInitiated) {
            try NativeInstaller.install(payload: payload, guestPath: guestPath,
                                        fileName: name, manifest: manifest,
                                        gdbPort: gdbPort, settle: settle,
                                        progress: { stage, fraction in
                                            progress(stage, fraction)
                                        })
        }.value

        // The installer's last GDB calls can leave QEMU holding the vCPU
        // stopped; release it before waiting for the unpack to finish.
        await resumeGuest()

        // The firmware unpacks on its own from here.  Watch the journal file
        // instead of the guest: a host-side `stat` costs the emulated CPU
        // nothing, while every QMP read competes for QEMU's lock and measurably
        // stretches the unpack.  One state read settles the result once the
        // file stops growing.
        let journal = instance.directory.appendingPathComponent("state/flash.journal")
        func journalSize() -> Int {
            (try? FileManager.default.attributesOfItem(atPath: journal.path)[.size] as? Int) ?? 0
        }
        let started = Date()
        var size = journalSize()
        var lastChange = Date()
        var settled = false
        while Date().timeIntervalSince(started) < 120 {
            try? await Task.sleep(for: .milliseconds(300))
            let now = journalSize()
            if now != size {
                size = now
                lastChange = Date()
                progress("固件解包中…（\(now / 1024) KB）", nil)
                continue
            }
            // Quiet for a few seconds: ask the firmware once whether it is done.
            guard Date().timeIntervalSince(lastChange) > 4,
                  Date().timeIntervalSince(started) > 6 else { continue }
            if let state = await guestByte(at: NativeInstaller.installState) {
                if state == 0 { settled = true; break }
                lastChange = Date()   // still unpacking; keep waiting
            }
        }
        guard settled else {
            throw NSError(domain: "Install", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "固件没有在预期时间内完成解包"])
        }
        progress("安装完成", 1.0)
    }

    /// Reads one guest byte through the QMP monitor.
    ///
    /// `human-monitor-command` + `xp` dumps guest memory without stopping the
    /// vCPU, which is the whole point: the install/uninstall state machines run
    /// on that CPU, so every GDB attach froze the thing we wanted to observe.
    /// One guest byte read through QMP (does not halt the guest).
    public func guestByte(at address: UInt32) async -> UInt8? {
        guard let qmp else { return nil }
        let line = String(format: "xp /1xb 0x%08x", address)
        let arguments = #"{"command-line":"\#(line)"}"#
        guard let data = try? await qmp.callRaw("human-monitor-command", argumentsJSON: arguments),
              let text = QMPClient.decodeReturn(data) as? String,
              let colon = text.lastIndex(of: ":") else { return nil }
        var hex = text[text.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("0x") { hex = String(hex.dropFirst(2)) }
        return UInt8(hex, radix: 16)
    }

    /// Puts the guest back in the running state.
    ///
    /// QEMU stops the vCPU when a GDB client attaches and does **not** clear
    /// that stop when the client detaches: the firmware keeps its tasks and its
    /// display frozen until something resumes it.  Every GDB user therefore has
    /// to hand the CPU back over QMP, not just by closing the stub.
    public func resumeGuest() async {
        guard let qmp else { return }
        _ = try? await qmp.call("cont")
    }

    // MARK: - watch faces

    /// One native operation at a time.  The GDB stub accepts a single client,
    /// so a list read racing an install used to fight over the port and leave
    /// both sides confused.
    private var nativeBusy = false

    /// Serialises native work.  A second request waits for the first instead of
    /// failing: the list refresh that follows every operation overlaps the next
    /// button press, and "busy" is not something the user should ever see.
    private func beginNative() async throws {
        var waited = 0
        while nativeBusy, waited < 480 {
            try? await Task.sleep(for: .milliseconds(250))
            waited += 1
        }
        guard !nativeBusy else {
            throw NSError(domain: "Native", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "设备正在执行上一个操作，请稍候"])
        }
        nativeBusy = true
    }

    /// Read-only listing.  `nil` means "could not read" (the panel slept and
    /// the firmware stopped servicing the call path); callers keep the last
    /// good list instead of showing an empty device.
    public func watchfaces() async -> [NativeInstaller.Watchface]? {
        guard let gdbPort else { return nil }
        if nativeBusy {
            for _ in 0..<240 where nativeBusy {
                try? await Task.sleep(for: .milliseconds(250))
            }
            if nativeBusy { return nil }
        }
        nativeBusy = true
        defer { nativeBusy = false }
        var list: [NativeInstaller.Watchface]?
        for attempt in 0..<2 {
            list = try? await Task.detached(priority: .userInitiated) {
                try NativeInstaller.listWatchfaces(gdbPort: gdbPort)
            }.value
            if list != nil { break }
            if attempt == 0 { try? await Task.sleep(for: .seconds(2)) }
        }
        await resumeGuest()
        return list
    }

    public struct InstalledQuickApp: Sendable, Identifiable, Equatable {
        public var package: String
        public var name: String
        public var version: String
        public var id: String { package }
    }

    /// The device's own installed list (`/data/apps.json`), read through the
    /// firmware's stdio so the UI shows what the watch really has — not what
    /// this process remembers installing.
    public func installedQuickApps() async -> [InstalledQuickApp] {
        guard let gdbPort else { return [] }
        let data = try? await Task.detached(priority: .userInitiated) {
            try NativeInstaller.readGuestFile("/data/apps.json", port: gdbPort,
                                              maxBytes: 256 * 1024)
        }.value
        await resumeGuest()
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["InstalledApps"] as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let package = entry["package"] as? String, !package.isEmpty else { return nil }
            let version = entry["versionName"] as? String ?? ""
            var name = package
            if let names = entry["names"] as? [[String: Any]],
               let value = names.first?["value"] as? String, !value.isEmpty {
                name = value
            }
            return InstalledQuickApp(package: package, name: name, version: version)
        }
    }

    /// Removes an installed quick-app through the firmware's own uninstaller.
    public func nativeUninstall(package: String,
                                progress: @escaping @Sendable (String, Double?) -> Void) async throws {
        guard let gdbPort else {
            throw NSError(domain: "DeviceSession", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "设备还没启动"])
        }
        try await Task.detached(priority: .userInitiated) {
            try NativeInstaller.uninstall(package: package, gdbPort: gdbPort,
                                          progress: { stage, fraction in
                                              progress(stage, fraction)
                                          })
        }.value
        // A GDB attach leaves QEMU holding the vCPU stopped.
        await resumeGuest()
    }

    /// One committed MASS record: `type:length:sha256`.
    public struct InstalledPackage: Sendable, Equatable, Identifiable {
        public var massType: Int
        public var length: Int
        public var digest: String
        public var id: String { "\(massType):\(digest)" }
        public var isWatchface: Bool { massType == 16 }
        public var kindName: String { isWatchface ? "表盘" : massType == 64 ? "快应用" : "类型 \(massType)" }
    }

    /// Reads back the engine's install catalog (never the payload bytes).
    public func installCatalog() async -> [InstalledPackage] {
        guard let qmp else { return [] }
        do {
            let data = try await qmp.callRaw(
                "qom-get",
                argumentsJSON: #"{"path":"/machine","property":"install-catalog"}"#)
            guard let text = QMPClient.decodeReturn(data) as? String, !text.isEmpty else { return [] }
            return text.split(separator: ",").compactMap { entry in
                let parts = entry.split(separator: ":")
                guard parts.count == 3,
                      let type = Int(parts[0]), let length = Int(parts[1]) else { return nil }
                return InstalledPackage(massType: type, length: length, digest: String(parts[2]))
            }
        } catch {
            return []
        }
    }

    /// Guest-side reboot (QMP `system_reset`); the process keeps running, so the
    /// VNC session and the flash journal survive.
    public func resetDevice() async throws {
        guard let qmp else { return }
        _ = try await qmp.call("system_reset")
    }

    public func uart(_ index: Int) -> UARTChannel? {
        guard index >= 0 && index < uarts.count else { return nil }
        return uarts[index]
    }

    // MARK: - latency trace

    /// Appends one line to `<instance>/logs/latency.log`.  Kept deliberately
    /// dumb: this exists to answer "where did those seconds go" with data
    /// instead of guesses.
    private static let latencyLock = NSLock()
    static func traceLatency(_ directory: URL, _ line: String) {
        latencyLock.lock()
        defer { latencyLock.unlock() }
        let url = directory.appendingPathComponent("logs/latency.log")
        let stamp = String(format: "%.3f", Date().timeIntervalSince1970)
        let text = stamp + " " + line + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }

    /// A short tap near the bottom edge: enough to reset the screen-timeout
    /// timer without landing on a launcher control.
    public func tapDevice() async {
        await sendPointer(x: 180, y: 452, down: true)
        try? await Task.sleep(for: .milliseconds(120))
        await sendPointer(x: 180, y: 452, down: false)
    }

    /// Touch is injected through QMP, matching how the board's absolute
    /// pointing device is wired. VNC pointer events bypass that handler.
    public func sendPointer(x: Int, y: Int, down: Bool) async {
        guard let qmp else { return }
        let width = max(Int(displaySize.width), 1)
        let height = max(Int(displaySize.height), 1)
        let ax = Int((Double(max(0, min(width - 1, x))) * 32767.0 / Double(width - 1)).rounded())
        let ay = Int((Double(max(0, min(height - 1, y))) * 32767.0 / Double(height - 1)).rounded())
        var events: [[String: Any]] = [
            ["type": "abs", "data": ["axis": "x", "value": ax]],
            ["type": "abs", "data": ["axis": "y", "value": ay]],
        ]
        if down {
            events.append(["type": "btn", "data": ["button": "left", "down": true]])
        } else {
            events.append(["type": "btn", "data": ["button": "left", "down": false]])
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["events": events]),
              let json = String(data: data, encoding: .utf8) else { return }
        _ = try? await qmp.callRaw("input-send-event", argumentsJSON: json)
    }

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            // Use latencyCritical as well: plain userInitiated still allows
            // timer coalescing, which is what made the first input after an
            // idle period arrive seconds late.
            options: [.idleSystemSleepDisabled, .userInitiated, .latencyCritical],
            reason: "Running the emulated wearable")
    }

    private func endActivity() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        activity = nil
    }

    public func shutdown() async {
        state = .stopping
        endActivity()
        rfb?.close(); rfb = nil
        uarts.forEach { $0.close() }; uarts = []

        if let qmp {
            _ = try? await qmp.call("quit")
            await qmp.close()
        }
        qmp = nil
        await process?.terminate()
        process = nil
        if state != .failed { state = .idle }
    }
}
