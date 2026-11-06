import CryptoKit
import CoreGraphics
import Foundation

/// One entry of `catalog.json`.
public struct DeviceEntry: Codable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable {
        /// Boots, renders and accepts input on this build.
        case verified
        /// Machine model exists upstream, needs a board profile here.
        case portedUpstream = "ported-upstream"
        /// Planned: needs SoC modelling work.
        case planned
        /// No machine model exists yet.
        case unsupported
    }

    public var id: String
    public var name: String
    public var code: String
    public var family: String
    public var category: String
    public var display: [Int]?
    public var board: String?
    public var machine: String?
    public var firmware: String?
    public var status: Status
    public var identity: [String]

    public var displaySize: CGSize? {
        guard let display, display.count == 2 else { return nil }
        return CGSize(width: CGFloat(display[0]), height: CGFloat(display[1]))
    }
}

public struct DeviceCatalog: Codable, Sendable {
    public struct Engine: Codable, Sendable {
        public var machine: String
        public var family: String
    }

    public var schema: String
    public var updated: String
    public var engine: Engine
    public var devices: [DeviceEntry]

    public static func load(from url: URL) throws -> DeviceCatalog {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(DeviceCatalog.self, from: data)
    }

    public func devices(with status: DeviceEntry.Status) -> [DeviceEntry] {
        devices.filter { $0.status == status }
    }
}

/// The identity fields a profile needs before it can bind to a phone.
public struct DeviceIdentity: Codable, Sendable, Equatable {
    public var did: String
    public var psn: String
    /// Factory PSK. Never logged, never written into reports.
    public var key: String
    public var mac: String
    public var sku: String
    /// Skip the out-of-box activation gate and boot straight to the desktop.
    ///
    /// The firmware imports every entry of `/misc/factory.prop` (the NV
    /// partition we generate) into its kvdb on boot. `persist.setup_wizard` is
    /// the persisted setup-wizard state — 0 = NO_BOND, 1 = BONDED,
    /// 2 = BOND_NEW — so seeding `1` starts the launcher instead of
    /// `com.xiaomi.miwear.setupwizard`. Verified on p67cn 3.101.043: the band
    /// renders its watch face with no Bluetooth bond and no cloud account
    /// (evidence in `BLE-LINK.md`).
    public var skipBinding: Bool
    /// Keep the panel lit instead of dimming ~5 s after boot.
    ///
    /// The firmware persists the screen timeout in `persist.screen.dimmer_timeout`
    /// and the same `factory.prop` import applies it. A very large value keeps a
    /// simulator session observable; the real device behaviour stays one toggle
    /// away. Verified: the watch face is still lit at t+95 s with this value.
    public var keepAwake: Bool

    public init(did: String = "", psn: String = "", key: String = "", mac: String = "",
                sku: String = "", skipBinding: Bool = true, keepAwake: Bool = true) {
        self.did = did
        self.psn = psn
        self.key = key
        self.mac = mac
        self.sku = sku
        self.skipBinding = skipBinding
        self.keepAwake = keepAwake
    }

    public enum CodingKeys: String, CodingKey {
        case did, psn, key, mac, sku, skipBinding, keepAwake
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        did = try container.decode(String.self, forKey: .did)
        psn = try container.decode(String.self, forKey: .psn)
        key = try container.decode(String.self, forKey: .key)
        mac = try container.decode(String.self, forKey: .mac)
        sku = try container.decode(String.self, forKey: .sku)
        skipBinding = try container.decodeIfPresent(Bool.self, forKey: .skipBinding) ?? true
        keepAwake = try container.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? true
    }

    /// Identity used when the developer has not imported a real one.
    public static let demo = DeviceIdentity(
        did: "1000000010",
        psn: "00000/DEMO10P000001",
        key: "0000000000000000",
        mac: "02:00:00:10:00:01",
        sku: "BHR08WICN",
        skipBinding: true,
        keepAwake: true)

    public var isBindable: Bool {
        !did.isEmpty && !key.isEmpty && !mac.isEmpty
    }

    /// `factory.prop` text as consumed by the firmware.
    ///
    /// `persist.*` entries are always written, even when a feature is off: the
    /// instance keeps its flash journal between runs, so an omitted key would
    /// leave the previous value in kvdb and the toggle would look inert.
    public func propertiesText() -> String {
        var lines: [String] = []
        if !did.isEmpty { lines.append("ro.factory.did=\(did)") }
        if !psn.isEmpty { lines.append("ro.factory.psn=\(psn)") }
        if !key.isEmpty { lines.append("ro.factory.key=\(key)") }
        if !mac.isEmpty { lines.append("ro.factory.mac_bt=\(mac.uppercased())") }
        if !sku.isEmpty { lines.append("ro.factory.sku=\(sku)") }
        lines.append("persist.setup_wizard=\(skipBinding ? 1 : 0)")
        lines.append("persist.screen.dimmer_timeout=\(keepAwake ? Self.awakeTimeout : Self.defaultTimeout)")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Screen timeout used when "keep awake" is on (ms). Large enough that the
    /// panel never dims during a session.
    public static let awakeTimeout = 100_000_000
    /// Firmware default: the panel dims about five seconds after boot.
    public static let defaultTimeout = 5_000

    /// Fills empty identity fields from `fallback` so a partial identity still
    /// produces a bootable factory partition.
    public func merging(missingFrom fallback: DeviceIdentity) -> DeviceIdentity {
        var merged = self
        if merged.did.isEmpty { merged.did = fallback.did }
        if merged.psn.isEmpty { merged.psn = fallback.psn }
        if merged.key.isEmpty { merged.key = fallback.key }
        if merged.mac.isEmpty { merged.mac = fallback.mac }
        if merged.sku.isEmpty { merged.sku = fallback.sku }
        return merged
    }

    /// Parses a `factory.prop` file exported from a real device.
    public static func parse(properties text: String) -> DeviceIdentity {
        var values: [String: String] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
            guard let separator = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[trimmed.startIndex..<separator]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            values[key] = value
        }
        let timeout = values["persist.screen.dimmer_timeout"].flatMap(Int.init)
        return DeviceIdentity(
            did: values["ro.factory.did"] ?? "",
            psn: values["ro.factory.psn"] ?? "",
            key: values["ro.factory.key"] ?? "",
            mac: values["ro.factory.mac_bt"] ?? "",
            sku: values["ro.factory.sku"] ?? "",
            skipBinding: values["persist.setup_wizard"] != "0",
            keepAwake: (timeout ?? Self.awakeTimeout) > Self.defaultTimeout
        )
    }
}

/// Fingerprint of the generated `factory.prop`.
///
/// The instance keeps its flash journal between runs, and the firmware only
/// takes `persist.*` values from the factory partition into kvdb when it boots.
/// A journal that already holds the old setup-wizard state shadows the new
/// seed, so a changed fingerprint means "drop the device state".
public enum SeedFingerprint {
    public static func of(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
