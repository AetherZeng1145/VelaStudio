import Foundation

/// Records which renderer the app actually built.
///
/// The GUI is not capturable on this host, so a silent Metal→CG fallback would
/// be invisible. Writing a marker next to the instance logs makes the choice
/// checkable from the shell.
public enum RenderMarker {
    public static func record(_ line: String) {
        let root = StudioPaths.resolve().root
        let directory = root.appendingPathComponent("instances/band10pro/logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("render.log")
        let text = "\(Date()) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }
}
