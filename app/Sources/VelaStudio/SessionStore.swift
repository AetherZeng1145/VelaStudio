import CoreGraphics
import CryptoKit
import Foundation
import VelaCore

/// Observable state for the single device window.
@MainActor
@Observable
final class SessionStore {
    enum Phase: Equatable {
        case idle
        case booting
        case running
        case paused
        case failed(String)

        var label: String {
            switch self {
            case .idle: "已停止"
            case .booting: "启动中…"
            case .running: "运行中"
            case .paused: "已暂停"
            case .failed(let message): message
            }
        }

        var isBusy: Bool { self == .booting }
        var isRunning: Bool { self == .running || self == .paused }
    }

    private(set) var phase: Phase = .idle
    private(set) var frame: CGImage?
    private(set) var frameCount: UInt64 = 0
    private(set) var hasContent = false
    private(set) var framePixels: [UInt8] = []
    private(set) var frameSize = CGSize(width: 336, height: 480)
    private(set) var bootStartedAt: Date?
    private(set) var console = ""
    private let terminal = TerminalScreen(columns: 120, maxLines: 3000)
    private(set) var logLines: [String] = []
    var showConsole = false
    var showIdentity = false
    var rotation = 0
    private(set) var isRecording = false
    /// Level the firmware actually reports; it follows the charging state and
    /// ignores any host override, so the UI only exposes the charging switch.
    private(set) var reportedLevel = 0
    var isCharging = false
    private(set) var identity = DeviceIdentity()

    private var session: DeviceSession?
    private var lastConsoleRefresh = Date.distantPast
    private var frameTask: Task<Void, Never>?
    private var consoleTask: Task<Void, Never>?
    private let paths: StudioPaths

    var deviceName: String { "小米手环 10 Pro" }
    var deviceSubtitle: String { "p67cn · 3.101.043 · \(Int(panelSize.width))×\(Int(panelSize.height))" }

    /// Panel size taking host rotation into account.
    var panelSize: CGSize {
        rotation % 180 == 90 ? CGSize(width: 480, height: 336) : CGSize(width: 336, height: 480)
    }

    init(paths: StudioPaths = .resolve()) {
        self.paths = paths
        self.identity = identityStore.load()
        ControlPort.shared.start(store: self)
    }

    private var identityStore: IdentityStore {
        IdentityStore(instanceDirectory: paths.instancesDirectory.appendingPathComponent("band10pro", isDirectory: true))
    }

    func saveIdentity(_ value: DeviceIdentity) {
        identity = value
        do {
            try identityStore.save(value)
            append(value.isBindable ? "设备身份已保存" : "设备身份已保存（缺少 DID/Key，绑定会失败）")
        } catch {
            append("保存身份失败：\(error.localizedDescription)")
        }
    }

    func importIdentity(from url: URL) throws -> DeviceIdentity {
        let value = try identityStore.importProperties(from: url)
        identity = value
        append("已导入 factory.prop")
        return value
    }

    func boot() {
        guard phase != .booting, phase != .running else { return }
        phase = .booting
        hasContent = false
        bootStartedAt = Date()
        frame = nil
        console.removeAll()
        terminal.clear()
        frameCount = 0

        Task {
            do {
                var instance = try paths.makeInstance()
                instance.profile.machineOptions["display-rotation"] = String(rotation)
                // Every boot gets a freshly generated factory partition: the
                // activation bypass lives in `/misc/factory.prop`, so it has to
                // be written per instance. Without an imported identity the
                // demo one keeps the device self-contained.
                let seedIdentity = identity.merging(missingFrom: .demo)
                let seedURL = instance.directory.appendingPathComponent("nor-seed.bin")
                do {
                    try SeedBuilder.writeSeed(identity: seedIdentity, to: seedURL)
                    instance.profile.norSeed = seedURL
                    append(seedIdentity.skipBinding ? "已生成出厂分区（跳过激活）" : "已生成出厂分区")
                    // kvdb keeps the previous setup-wizard state, so a warm
                    // journal would shadow the new seed (device stays on the
                    // activation page). Drop it when the partition changes.
                    let stampURL = instance.directory.appendingPathComponent("seed.fingerprint")
                    let stamp = SeedFingerprint.of(seedIdentity.propertiesText())
                    let previous = (try? String(contentsOf: stampURL, encoding: .utf8)) ?? ""
                    if previous != stamp {
                        let journal = instance.profile.flashState
                        try? FileManager.default.removeItem(at: journal)
                        try? FileManager.default.removeItem(at: URL(fileURLWithPath: journal.path + ".lock"))
                        try? stamp.write(to: stampURL, atomically: true, encoding: .utf8)
                        append("出厂分区已变更，清空设备状态（本次为冷启动）")
                    }
                } catch {
                    append("生成出厂分区失败：\(error.localizedDescription)")
                }
                let session = DeviceSession(instance: instance, engineURL: paths.engine)
                await session.setOnUnexpectedExit { [weak self] message in
                    Task { @MainActor in
                        guard let self else { return }
                        self.phase = .failed(message)
                        self.append(message)
                    }
                }
                self.session = session
                let rfb = try await session.start()
                phase = .running
                append("固件已启动（\(Int(rfb.width))×\(Int(rfb.height))）")

                frameTask = Task { [weak self] in
                    for await update in rfb.frames() {
                        guard let self else { return }
                        await self.consume(update)
                    }
                }
                if let uart = await session.uart(0) {
                    consoleTask = Task { [weak self] in
                        for await chunk in uart.stream() {
                            guard let self else { return }
                            await self.consumeConsole(chunk)
                        }
                    }
                }
            } catch {
                phase = .failed(error.localizedDescription)
                append("启动失败：\(error.localizedDescription)")
            }
        }
    }

    func shutdown() {
        frameTask?.cancel(); frameTask = nil
        consoleTask?.cancel(); consoleTask = nil
        Task {
            await session?.shutdown()
            session = nil
            phase = .idle
        }
    }

    func restart() {
        shutdown()
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            boot()
        }
    }

    private(set) var runningMacro: String?
    private(set) var lastInstalledPackage = ""
    private(set) var packages: [DeviceSession.InstalledPackage] = []
    /// Quick-apps installed through the firmware itself (this session).
    struct NativePackage: Identifiable, Equatable {
        var package: String
        var name: String
        var version: String
        var id: String { package }
    }
    private(set) var nativePackages: [NativePackage] = []
    /// Watch faces reported by the device's own index.
    private(set) var watchfaces: [NativeInstaller.Watchface] = []
    /// Live install/uninstall feedback for the UI.
    private(set) var installStage: String?
    private var lastInstallStage = ""
    private(set) var installFraction: Double?
    var isInstalling: Bool { installStage != nil }
    var showPackages = false

    // MARK: - control port support
    //
    // The control port runs the same methods the buttons run; these are the
    // only extra hooks it needs.  Nothing here changes an install.

    func resumeGuest() async { await session?.resumeGuest() }


    func controlTap(x: Int, y: Int) async {
        await session?.tapPoint(x: x, y: y)
    }

    func controlLongPress(x: Int, y: Int) async {
        await session?.longPressPoint(x: x, y: y)
    }

    func controlSwipe(up: Bool) async {
        await session?.swipePanel(up: up)
    }

    func controlSwipe(left: Bool) async {
        await session?.swipeHorizontal(left: left)
    }


    /// MASS type 16 = watchface, 64 = quick app (the engine refuses others).
    ///
    /// The engine's `install-file` only files the payload into its MASS catalog;
    /// the firmware would have to receive it over Bluetooth to notice, which never
    /// happens in an emulated session. Quick-apps therefore go through
    /// `NativeInstaller`, which writes the package into the guest filesystem,
    /// runs the firmware installer and registers it in `rpk_info.json`.
    // FROZEN (2026-11-01): install path verified working; see NativeInstaller.
    func installPackage(from url: URL) {
        guard let session else { return }
        guard !isInstalling else {
            append("正在安装，请稍候…")
            return
        }
        let fileName = url.lastPathComponent
        let manifest = RPKManifest.read(from: url)
        Task {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if let manifest {
                await MainActor.run {
                    self.append("快应用清单：\(manifest.name) \(manifest.versionName)")
                }
            }
            await MainActor.run {
                self.installStage = "准备安装…"
                self.installFraction = nil
            }
            do {
                // MBS 方案：把包写进固件暂存区，然后调固件自己的安装入口，
                // 由固件解包、注册、写数据库；宿主不碰 /data。
                let started = Date()
                try await session.nativeInstall(path: url.path, manifest: manifest) { stage, fraction in
                    let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
                    Task { @MainActor in
                        self.installStage = stage
                        self.installFraction = fraction
                        // Phase timings are the only way to see where an
                        // install spends its minutes once the app is bundled.
                        if stage != self.lastInstallStage {
                            self.lastInstallStage = stage
                            self.append("⏱ +\(elapsed)s \(stage)")
                        }
                    }
                }
                await MainActor.run {
                    self.lastInstalledPackage = fileName
                    if let manifest {
                        self.nativePackages.removeAll { $0.package == manifest.package }
                        self.nativePackages.append(.init(package: manifest.package,
                                                         name: manifest.name,
                                                         version: manifest.versionName))
                    }
                    self.installStage = nil
                    self.installFraction = nil
                    self.append("已安装快应用：\(fileName)。已出现在应用列表里")
                }
                await refreshPackages()
            } catch {
                await MainActor.run {
                    self.installStage = nil
                    self.installFraction = nil
                    self.append("安装失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func uninstallNative(_ package: NativePackage) {
        guard let session else { return }
        guard !isInstalling else {
            append("正在处理上一个任务，请稍候…")
            return
        }
        Task {
            await MainActor.run {
                self.installStage = "准备卸载…"
                self.installFraction = nil
            }
            do {
                // The app uninstalls through the firmware's own request entry;
                // nothing is tapped on the panel.  See NativeInstaller.uninstall.
                try await session.nativeUninstall(package: package.package) { stage, fraction in
                    Task { @MainActor in
                        self.installStage = stage
                        self.installFraction = fraction
                    }
                }
                await MainActor.run {
                    self.nativePackages.removeAll { $0.package == package.package }
                    self.installStage = nil
                    self.installFraction = nil
                    self.append("已卸载：\(package.name)（固件已删除，应用列表里已消失）")
                }
            } catch {
                await MainActor.run {
                    self.installStage = nil
                    self.installFraction = nil
                    self.append("卸载失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func refreshPackages() async {
        guard let session else { return }
        let list = await session.installCatalog()
        let installed = await session.installedQuickApps()
        let faces = await session.watchfaces()
        await MainActor.run {
            self.packages = list
            self.nativePackages = installed.map {
                NativePackage(package: $0.package, name: $0.name, version: $0.version)
            }
            // A failed read (panel asleep) must not wipe the list on screen.
            if let faces { self.watchfaces = faces }
        }
    }

    /// Throws the device away and boots a brand-new one.
    ///
    /// Repeated failed installs leave the guest filesystem full of half-written
    /// trees, and the firmware then spends minutes in erase/reclaim while it
    /// unpacks.  A fresh seed + journal is the reliable way back to the ~15 s
    /// install we measure on a clean device.
    func resetDeviceStorage() {
        guard !isInstalling else {
            append("正在安装，等这次结束再重置")
            return
        }
        Task {
            // Stop the engine *and wait for it*: deleting the journal while the
            // engine still holds it open leaves the device writing into a
            // deleted inode, which looks exactly like a hung install.
            frameTask?.cancel(); frameTask = nil
            consoleTask?.cancel(); consoleTask = nil
            if let session { await session.shutdown() }
            session = nil
            phase = .idle
            try? await Task.sleep(for: .milliseconds(400))
            let directory = paths.instancesDirectory.appendingPathComponent("band10pro", isDirectory: true)
            let state = directory.appendingPathComponent("state", isDirectory: true)
            for name in ["flash.journal", "flash.journal.lock"] {
                try? FileManager.default.removeItem(at: state.appendingPathComponent(name))
            }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("nor-seed.bin"))
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("seed.fingerprint"))
            await MainActor.run {
                self.append("已重置设备：下次启动会重新生成出厂分区")
            }
            await MainActor.run { self.boot() }
        }
    }

    /// Guest reboot; the engine keeps running, so this is the way to make an
    /// install/uninstall visible to the firmware.
    func resetDevice() {
        guard let session else { return }
        Task {
            do {
                try await session.resetDevice()
                append("已重启设备（固件重新挂载 /data）")
            } catch {
                append("重启设备失败：\(error.localizedDescription)")
            }
        }
    }

    func runOOBE() {
        guard let session, phase == .running || phase == .paused else { return }
        runningMacro = Macro.oobe.name
        append("开始执行宏：\(Macro.oobe.name)")
        Task {
            let runner = MacroRunner(session: session)
            do {
                try await runner.run(Macro.oobe) { index, step in
                    Task { @MainActor in
                        self.append("  步骤 \(index + 1)：\(step.kind.rawValue)")
                    }
                }
                await MainActor.run {
                    self.runningMacro = nil
                    self.append("宏执行完成")
                }
            } catch {
                await MainActor.run {
                    self.runningMacro = nil
                    self.append("宏失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private var recordingTask: Task<Void, Never>?

    func toggleRecording() {
        if isRecording {
            recordingTask?.cancel()
            recordingTask = nil
            isRecording = false
            append("录制已停止")
            return
        }
        guard let session else { return }
        let stamp = Self.fileFormatter.string(from: Date())
        let directory = paths.root.appendingPathComponent("artifacts/recordings/\(stamp)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        isRecording = true
        append("开始录制到 artifacts/recordings/\(stamp)")
        recordingTask = Task { [weak self] in
            var index = 0
            while !Task.isCancelled {
                let url = directory.appendingPathComponent(String(format: "frame-%05d.ppm", index))
                try? await session.screenshot(to: url)
                index += 1
                try? await Task.sleep(for: .milliseconds(200)) // ~5 fps
                if index > 9000 { break }
                _ = self
            }
        }
    }

    func applyCharger() {
        Task {
            do {
                try await session?.setCharger(charging: isCharging)
                let state = await session?.chargerState()
                await MainActor.run {
                    self.reportedLevel = state?.level ?? self.reportedLevel
                    self.append("\(isCharging ? "已插电（充电中）" : "已拔电")"
                                + "，设备报告电量 \(self.reportedLevel)%")
                }
            } catch {
                append("设置充电状态失败：\(error.localizedDescription)")
            }
        }
    }

    func pointer(x: Int, y: Int, down: Bool) {
        Task { await session?.sendPointer(x: x, y: y, down: down) }
    }

    func send(text: String) {
        Task {
            if let uart = await session?.uart(0) {
                uart.write(text: text)
            }
        }
    }

    func screenshot(to url: URL) {
        Task {
            try? await session?.screenshot(to: url)
            append("已保存截图：\(url.lastPathComponent)")
        }
    }

    /// Captures the panel into artifacts/screenshots without a save panel.
    func quickScreenshot() {
        let stamp = Self.fileFormatter.string(from: Date())
        let directory = paths.root.appendingPathComponent("artifacts/screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // QEMU in this build writes PPM regardless of extension, so keep the
        // honest suffix until a PNG encoder is wired in.
        screenshot(to: directory.appendingPathComponent("shot-\(stamp).ppm"))
    }

    func togglePause() {
        Task {
            if phase == .paused {
                try? await session?.resume()
                phase = .running
                append("已继续")
            } else if phase == .running {
                try? await session?.pause()
                phase = .paused
                append("已暂停")
            }
        }
    }

    func exportLog() {
        let url = paths.root.appendingPathComponent("artifacts/logs/session-\(Self.fileFormatter.string(from: Date())).log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? logLines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        append("已导出日志：\(url.lastPathComponent)")
    }

    private func consume(_ update: RFBClient.Frame) {
        Latency.log("consume-seq-\(update.sequence)")
        frameCount = update.sequence
        frame = Self.makeImage(from: update)
        framePixels = update.pixels
        frameSize = CGSize(width: update.width, height: update.height)
        if !hasContent {
            var lit = 0
            var index = 0
            while index < update.pixels.count {
                if update.pixels[index] != 0 { lit += 1 }
                index += 997
            }
            if lit > 2 {
                hasContent = true
                append("首帧已到达（\(update.width)×\(update.height)）")
                quickScreenshot()
            }
        }
    }

    private func consumeConsole(_ chunk: Data) {
        terminal.feed(chunk)
        // Refresh at most ~6x per second; the parser keeps full state anyway.
        let now = Date()
        if now.timeIntervalSince(lastConsoleRefresh) > 0.15 {
            lastConsoleRefresh = now
            console = terminal.snapshot()
        }
    }

    private func append(_ line: String) {
        let stamp = Self.timeFormatter.string(from: Date())
        let entry = "[\(stamp)] \(line)"
        logLines.append(entry)
        if logLines.count > 500 { logLines.removeFirst(logLines.count - 500) }
        // Durable copy: diagnosing a launch failure needs a file we can read
        // after the app has gone away.
        let directory = paths.instancesDirectory.appendingPathComponent("band10pro/logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("app.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data((entry + "\n").utf8))
            try? handle.close()
        } else {
            try? Data((entry + "\n").utf8).write(to: url)
        }
    }

    private nonisolated static func makeImage(from frame: RFBClient.Frame) -> CGImage? {
        FrameImage.make(from: frame)
    }

    private static let fileFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
