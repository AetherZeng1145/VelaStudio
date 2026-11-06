import Foundation

/// Minimal timestamped trace used to locate stalls between an input event and
/// the frame that answers it.  Writes to a single file so it can be read while
/// the app keeps running.
public enum Latency {
    private static let lock = NSLock()
    public static let url = URL(fileURLWithPath: "/tmp/vela-latency.log")

    public static func log(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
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
}
