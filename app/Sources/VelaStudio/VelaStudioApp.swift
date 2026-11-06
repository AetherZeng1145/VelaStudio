import SwiftUI
import VelaCore
import Darwin

/// Keeps the engine warm: closing the window hides it instead of terminating,
/// so reopening the app returns to a running device immediately (~51 s cold
/// boot is paid once per app launch, not per window).
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // A test client may hang up mid-reply; writing to that socket must not
        // take the whole app down with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@main
struct VelaStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = SessionStore()

    var body: some Scene {
        WindowGroup("Vela Studio") {
            ContentView()
                .environment(store)
                .frame(minWidth: 980, minHeight: 720)
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("设备") {
                Button("启动") { store.boot() }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(store.phase.isBusy || store.phase.isRunning)
                Button("重启") { store.restart() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("停止") { store.shutdown() }
                    .keyboardShortcut(".", modifiers: [.command])
                    .disabled(!store.phase.isRunning)

            }
        }
    }
}
