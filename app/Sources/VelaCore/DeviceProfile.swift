import Foundation

/// Static description of one emulated device (one board + one firmware).
public struct DeviceProfile: Sendable, Identifiable {
    public var id: String
    public var displayName: String
    /// Board id understood by the `bes1503` machine model.
    public var board: String
    public var firmwareVersion: String
    public var displaySize: CGSize

    public var hardwareConfig: URL
    public var kernel: URL
    public var resource: URL
    public var norSeed: URL
    /// Journal of flash writes performed by the guest; kept per instance.
    public var flashState: URL

    /// Extra `-M` properties (rotation, diagnostics, bluetooth backend...).
    public var machineOptions: [String: String]

    public init(
        id: String,
        displayName: String,
        board: String,
        firmwareVersion: String,
        displaySize: CGSize,
        hardwareConfig: URL,
        kernel: URL,
        resource: URL,
        norSeed: URL,
        flashState: URL,
        machineOptions: [String: String] = [:]
    ) {
        self.id = id
        self.displayName = displayName
        self.board = board
        self.firmwareVersion = firmwareVersion
        self.displaySize = displaySize
        self.hardwareConfig = hardwareConfig
        self.kernel = kernel
        self.resource = resource
        self.norSeed = norSeed
        self.flashState = flashState
        self.machineOptions = machineOptions
    }
}

/// A bootable instance: profile plus the directory that owns mutable state.
public struct Instance: Sendable, Identifiable {
    public var id: String
    public var profile: DeviceProfile
    public var directory: URL

    public init(id: String, profile: DeviceProfile, directory: URL) {
        self.id = id
        self.profile = profile
        self.directory = directory
    }

    public var logDirectory: URL { directory.appendingPathComponent("logs", isDirectory: true) }
    public var stateDirectory: URL { directory.appendingPathComponent("state", isDirectory: true) }

    public func prepareDirectories() throws {
        for url in [directory, logDirectory, stateDirectory] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }
}

public enum PortAllocator {
    /// Finds a free TCP port in the given range.
    public static func freePort(in range: ClosedRange<UInt16> = 5600...6600) throws -> UInt16 {
        for port in range {
            if isFree(port) { return port }
        }
        throw NSError(domain: "PortAllocator", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "no free port in \(range)"])
    }

    public static func isFree(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}
