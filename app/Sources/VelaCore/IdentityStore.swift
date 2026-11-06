import Foundation

/// Per-instance factory identity.
///
/// The values must come from the user's own device: the phone performs a
/// PSK challenge-response during binding, so a made-up DID/key cannot bind.
/// We only store and stage them; nothing is uploaded anywhere.
public struct IdentityStore: Sendable {
    public let directory: URL

    public init(instanceDirectory: URL) {
        self.directory = instanceDirectory
    }

    private var fileURL: URL { directory.appendingPathComponent("identity.json") }
    public var propertiesURL: URL { directory.appendingPathComponent("factory.prop") }

    public func load() -> DeviceIdentity {
        guard let data = try? Data(contentsOf: fileURL),
              let identity = try? JSONDecoder().decode(DeviceIdentity.self, from: data)
        else { return DeviceIdentity() }
        return identity
    }

    public func save(_ identity: DeviceIdentity) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(identity).write(to: fileURL, options: [.atomic])
        // Owner-only: the factory key is a device secret.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)

        try identity.propertiesText().write(to: propertiesURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: propertiesURL.path)
    }

    /// Imports a `factory.prop` exported from a physical device.
    public func importProperties(from url: URL) throws -> DeviceIdentity {
        let text = try String(contentsOf: url, encoding: .utf8)
        let identity = DeviceIdentity.parse(properties: text)
        try save(identity)
        return identity
    }
}
