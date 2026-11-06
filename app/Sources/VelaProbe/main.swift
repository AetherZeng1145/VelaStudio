import Foundation
import ImageIO
import UniformTypeIdentifiers
import VelaCore

/// Headless end-to-end probe: boot a device, connect over VNC with the same
/// RFB client the app uses, and write decoded frames to PNG.
final class FrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: PanelFrame?
    func store(_ frame: PanelFrame) { lock.lock(); value = frame; lock.unlock() }
    func latest() -> PanelFrame? { lock.lock(); defer { lock.unlock() }; return value }
}

let frameBox = FrameBox()

@main
struct VelaProbe {
    static func main() async {
        let arguments = CommandLine.arguments
        var runtimePath = "runtime"
        var enginePath: String? = nil
        var seconds = 70.0
        var outputPath = "artifacts/probe"
        var clickAt: (Int, Int)? = nil
        var chargerArg: String? = nil
        var seedProp: String? = nil
        var seedOut: String? = nil
        var installPath: String? = nil
        var rspSelfTest = 0
        var uninstallPackage: String? = nil
        var index = 1
        while index < arguments.count {
            switch arguments[index] {
            case "--runtime": runtimePath = arguments[index + 1]; index += 2
            case "--engine": enginePath = arguments[index + 1]; index += 2
            case "--seconds": seconds = Double(arguments[index + 1]) ?? seconds; index += 2
            case "--out": outputPath = arguments[index + 1]; index += 2
            case "--charger": chargerArg = arguments[index + 1]; index += 2
            case "--seed-prop": seedProp = arguments[index + 1]; index += 2
            case "--seed-out": seedOut = arguments[index + 1]; index += 2
            case "--install": installPath = arguments[index + 1]; index += 2
            case "--rsp-selftest": rspSelfTest = Int(arguments[index + 1]) ?? 4; index += 2
            case "--uninstall": uninstallPackage = arguments[index + 1]; index += 2
            case "--click":
                let parts = arguments[index + 1].split(separator: ",")
                if parts.count == 2, let x = Int(parts[0]), let y = Int(parts[1]) { clickAt = (x, y) }
                index += 2
            default: index += 1
            }
        }

        if let seedProp, let seedOut {
            do {
                let text = try String(contentsOfFile: seedProp, encoding: .utf8)
                let identity = DeviceIdentity.parse(properties: text)
                try SeedBuilder.writeSeed(identity: identity, to: URL(fileURLWithPath: seedOut))
                print("seed written: \(seedOut) (\(SeedBuilder.norSize) bytes)")
                return
            } catch {
                print("seed FAILED: \(error.localizedDescription)")
                exit(1)
            }
        }

        let paths = StudioPaths(root: URL(fileURLWithPath: runtimePath, isDirectory: true))
        let engine = enginePath.map { URL(fileURLWithPath: $0) } ?? paths.engine
        let output = URL(fileURLWithPath: outputPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        do {
            let instance = try paths.makeInstance(named: "probe")
            let session = DeviceSession(instance: instance, engineURL: engine)
            print("engine: \(engine.path)")
            print("booting…")
            let started = Date()
            let rfb = try await session.start()
            print("vnc connected: \(Int(rfb.width))x\(Int(rfb.height)) name=\(rfb.name) in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
            if let chargerArg {
                let parts = chargerArg.split(separator: ",")
                let charging = parts.count > 1 ? parts[1] == "true" : parts.first == "1"
                try await Task.sleep(for: .seconds(5))
                do { try await session.setCharger(charging: charging) }
                catch { print("charger set error: \(error.localizedDescription)") }
                let port = await session.qmpPort
                print("qmpPort=\(String(describing: port))")
                let state = await session.chargerStateJSON()
                print("charger readback: \(state ?? "nil")")
            }

            // The guest's own console is the only place the firmware explains
            // what it is doing, so every probe run keeps it on disk.
            for index in 0..<2 {
                guard let channel = await session.uart(index) else { continue }
                let url = output.appendingPathComponent("uart\(index).log")
                FileManager.default.createFile(atPath: url.path, contents: nil)
                Task.detached(priority: .utility) {
                    guard let handle = try? FileHandle(forWritingTo: url) else { return }
                    for await chunk in channel.stream() {
                        try? handle.write(contentsOf: chunk)
                    }
                }
            }


            if rspSelfTest > 0, let port = await session.gdbPort {
                do { try NativeInstaller.selfTest(gdbPort: port, cycles: rspSelfTest) }
                catch { print("selftest FAILED: \(error.localizedDescription)") }
                await session.shutdown()
                return
            }

            if let uninstallPackage {
                Task.detached {
                    try? await Task.sleep(for: .seconds(3))
                    print("uninstalling \(uninstallPackage)…")
                    do {
                        try await session.nativeUninstall(package: uninstallPackage) { note, _ in
                            print("  \(note)")
                        }
                        print("uninstall OK")
                    } catch {
                        print("uninstall FAILED: \(error.localizedDescription)")
                    }
                }
            }

            if let installPath {
                Task.detached {
                    // The installer drives the boot itself: with -S the guest only
                    // runs while the GDB stub is continuing it.
                    try? await Task.sleep(for: .seconds(3))
                    print("installing \(installPath)…")
                    do {
                        let manifest = RPKManifest.read(from: URL(fileURLWithPath: installPath))
                        try await session.nativeInstall(path: installPath,
                                                        manifest: manifest,
                                                        settle: 60) { note, fraction in
                            if let fraction {
                                print("  \(note) (\(String(format: "%.0f", fraction * 100))%)")
                            } else {
                                print("  \(note)")
                            }
                        }
                        print("install OK")
                    } catch {
                        print("install FAILED: \(error.localizedDescription)")
                    }
                }
            }

            // The panel can go idle (no damage) and stop producing frames, so a
            // wall-clock watchdog ends the run instead of waiting for a frame.
            let watchdog = Task {
                try? await Task.sleep(for: .seconds(seconds))
                rfb.close()
            }

            var saved = 0
            var lastSave = Date.distantPast
            if let point = clickAt {
                Task.detached {
                    try? await Task.sleep(for: .seconds(56))
                    await session.sendPointer(x: point.0, y: point.1, down: true)
                    try? await Task.sleep(for: .milliseconds(150))
                    await session.sendPointer(x: point.0, y: point.1, down: false)
                    print("clicked at \(point.0),\(point.1)")
                }
            }
            for await frame in rfb.frames() {
                frameBox.store(PanelFrame(width: frame.width, height: frame.height, pixels: frame.pixels))
                let elapsed = Date().timeIntervalSince(started)
                var sampled = 0
                var nonBlack = 0
                var cursor = 0
                while cursor < frame.pixels.count {
                    sampled += 1
                    if frame.pixels[cursor] != 0 { nonBlack += 1 }
                    cursor += 97
                }
                let ratio = Double(nonBlack) / Double(max(sampled, 1))
                if Date().timeIntervalSince(lastSave) > 2 || saved == 0 {
                    let url = output.appendingPathComponent(String(format: "frame-%03d.png", saved))
                    writePNG(frame: frame, to: url)
                    saved += 1
                    lastSave = Date()
                    print(String(format: "t=%5.1fs frame=%llu non-black=%.3f -> %@",
                                 elapsed, frame.sequence, ratio, url.lastPathComponent))
                }
            }
            watchdog.cancel()
            await session.shutdown()
            print("RESULT saved=\(saved)")
        } catch {
            print("FAILED: \(error.localizedDescription)")
            exit(1)
        }
    }

    static func writePNG(frame: RFBClient.Frame, to url: URL) {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                | CGBitmapInfo.byteOrder32Little.rawValue)
        let pixels = frame.pixels
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: frame.width, height: frame.height,
                                  bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: frame.width * 4, space: colorSpace,
                                  bitmapInfo: info, provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}
