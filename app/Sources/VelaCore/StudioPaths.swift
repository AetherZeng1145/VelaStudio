import Foundation

/// Resolves engine + firmware assets.
///
/// Search order:
///  1. `VELA_STUDIO_ROOT` environment variable (development)
///  2. `~/Library/Application Support/VelaStudio`
///  3. the app bundle's `Resources`
public struct StudioPaths: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public static func resolve() -> StudioPaths {
        if let value = ProcessInfo.processInfo.environment["VELA_STUDIO_ROOT"], !value.isEmpty {
            return StudioPaths(root: URL(fileURLWithPath: value, isDirectory: true))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("VelaStudio", isDirectory: true)
        if let support, FileManager.default.fileExists(atPath: support.path) {
            return StudioPaths(root: support)
        }
        if let resources = Bundle.main.resourceURL {
            let bundled = resources.appendingPathComponent("runtime", isDirectory: true)
            if FileManager.default.fileExists(atPath: bundled.appendingPathComponent("engine").path) {
                return StudioPaths(root: bundled)
            }
            return StudioPaths(root: resources)
        }
        return StudioPaths(root: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
    }

    public var engine: URL { root.appendingPathComponent("engine/qemu-system-arm") }
    public var firmwareDirectory: URL { root.appendingPathComponent("firmware", isDirectory: true) }
    public var factoryDirectory: URL { root.appendingPathComponent("factory", isDirectory: true) }
    public var instancesDirectory: URL { root.appendingPathComponent("instances", isDirectory: true) }

    /// Builds the p67 (Mi Band 10 Pro) profile from the on-disk layout.
    public func band10ProProfile(instanceName: String = "band10pro") throws -> DeviceProfile {
        let firmware = firmwareDirectory
        let instanceDirectory = instancesDirectory.appendingPathComponent(instanceName, isDirectory: true)
        let kernel = firmware.appendingPathComponent("vela_ap.bin")
        let resource = firmware.appendingPathComponent("vela_resource.bin")
        let seed = factoryDirectory.appendingPathComponent("nor-seed.bin")
        let hardware = root.appendingPathComponent("models/band10pro/hardware.json")
        for url in [kernel, resource, seed, hardware] {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw NSError(domain: "StudioPaths", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "缺少运行资源：\(url.path)"
                ])
            }
        }
        return DeviceProfile(
            id: "band10pro",
            displayName: "小米手环 10 Pro",
            board: "p67cn",
            firmwareVersion: "3.101.043",
            displaySize: CGSize(width: 336, height: 480),
            hardwareConfig: hardware,
            kernel: kernel,
            resource: resource,
            norSeed: seed,
            flashState: instanceDirectory.appendingPathComponent("state/flash.journal"),
            machineOptions: ["display-rotation": "0"]
        )
    }

    public func makeInstance(named name: String = "band10pro") throws -> Instance {
        let directory = instancesDirectory.appendingPathComponent(name, isDirectory: true)
        let profile = try band10ProProfile(instanceName: name)
        let instance = Instance(id: name, profile: profile, directory: directory)
        try instance.prepareDirectories()
        return instance
    }
}
