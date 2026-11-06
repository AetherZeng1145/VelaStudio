import CLittleFS
import Foundation

/// Builds the factory NOR image (and its NV partition) in-process.
///
/// The firmware mounts `/misc` as littlefs with 8 KiB blocks, 16 blocks and a
/// 96-byte name limit; this produces exactly that layout with the user's
/// `factory.prop` plus the backup copy the firmware expects.
public enum SeedBuilder {
    public enum SeedError: LocalizedError {
        case littlefs(Int32)
        case emptyIdentity

        public var errorDescription: String? {
            switch self {
            case .littlefs(let code): "LittleFS 写入失败（\(code)）"
            case .emptyIdentity: "设备身份为空，无法生成出厂分区"
            }
        }
    }

    public static var norSize: Int { Int(vela_nor_size()) }
    public static var nvOffset: Int { Int(vela_nv_offset()) }
    public static var nvSize: Int { Int(vela_nv_size()) }

    /// Full 16 MiB NOR seed with the NV partition populated.
    public static func norImage(identity: DeviceIdentity) throws -> Data {
        let content = identity.propertiesText()
        guard !content.isEmpty else { throw SeedError.emptyIdentity }

        var nv = [UInt8](repeating: 0xFF, count: nvSize)
        let status: Int32 = content.withCString { text in
            nv.withUnsafeMutableBufferPointer { buffer in
                Int32(vela_build_nv(text, content.utf8.count, buffer.baseAddress, buffer.count))
            }
        }
        guard status == 0 else { throw SeedError.littlefs(status) }

        var nor = [UInt8](repeating: 0xFF, count: norSize)
        nor.replaceSubrange(nvOffset..<(nvOffset + nvSize), with: nv)
        return Data(nor)
    }

    /// Just the 128 KiB NV partition (useful for diffing).
    public static func nvImage(identity: DeviceIdentity) throws -> Data {
        let full = try norImage(identity: identity)
        return full.subdata(in: nvOffset..<(nvOffset + nvSize))
    }

    public static func writeSeed(identity: DeviceIdentity, to url: URL) throws {
        let data = try norImage(identity: identity)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
