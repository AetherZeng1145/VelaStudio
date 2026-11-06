import Foundation

/// Minimal reader for the `manifest.json` of a quick-app `.rpk` package.
///
/// The package is a ZIP archive; the app only needs the handful of fields the
/// firmware's `rpk_info.json` carries, so it asks the system `unzip` for that
/// one member instead of linking a ZIP library. Failing to read the manifest is
/// not fatal: the package still installs, the firmware just will not register
/// it in the launcher.
public struct RPKManifest: Sendable, Equatable {
    public var package: String
    public var name: String
    public var versionName: String
    public var versionCode: Int

    public init(package: String, name: String, versionName: String, versionCode: Int) {
        self.package = package
        self.name = name
        self.versionName = versionName
        self.versionCode = versionCode
    }

    /// Extracts `manifest.json` from the archive.
    public static func read(from url: URL) -> RPKManifest? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", url.path, "manifest.json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let package = object["package"] as? String ?? ""
        guard !package.isEmpty else { return nil }
        return RPKManifest(
            package: package,
            name: object["name"] as? String ?? package,
            versionName: object["versionName"] as? String ?? "0",
            versionCode: object["versionCode"] as? Int ?? 0)
    }

    /// `rpk_info.json` as scanned by the firmware at boot.
    public func rpkInfoJSON(fileName: String) -> String {
        let entry: [String: Any] = [
            "fileName": fileName,
            "package": package,
            "versionName": versionName,
            "versionCode": versionCode,
        ]
        let root: [String: Any] = ["appinfo": [entry]]
        guard let data = try? JSONSerialization.data(withJSONObject: root,
                                                     options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
