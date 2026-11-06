import Foundation

/// A recorded/replayable sequence of taps.
///
/// The panel only accepts absolute touches through QMP, so guided flows (the
/// OOBE, demos, regression runs) are expressed as coordinates plus delays
/// instead of key events — this machine has no keyboard input handler.
public struct Macro: Sendable, Identifiable, Codable, Equatable {
    public struct Step: Sendable, Codable, Equatable {
        public enum Kind: String, Sendable, Codable {
            case tap, wait
        }
        public var kind: Kind
        public var x: Int
        public var y: Int
        public var holdMilliseconds: Int
        public var waitMilliseconds: Int

        public static func tap(_ x: Int, _ y: Int, hold: Int = 120) -> Step {
            Step(kind: .tap, x: x, y: y, holdMilliseconds: hold, waitMilliseconds: 700)
        }
        public static func wait(_ milliseconds: Int) -> Step {
            Step(kind: .wait, x: 0, y: 0, holdMilliseconds: 0, waitMilliseconds: milliseconds)
        }
    }

    public var id: String
    public var name: String
    public var steps: [Step]

    public init(id: String, name: String, steps: [Step]) {
        self.id = id
        self.name = name
        self.steps = steps
    }

    /// Walks the language page (first entry) so the device reaches the pairing
    /// screen without a human. Binding itself still needs a phone: the phone
    /// performs a PSK challenge-response against the real device identity.
    public static let oobe = Macro(id: "oobe", name: "走过 OOBE（语言 → 配对）", steps: [
        .wait(3000),
        .tap(168, 120),      // 简体中文
        .wait(2500),
    ])

    public static let all: [Macro] = [.oobe]
}

/// Executes a macro against a running session.
public actor MacroRunner {
    public enum RunError: LocalizedError {
        case noDevice
        public var errorDescription: String? { "设备未在运行" }
    }

    private let session: DeviceSession
    public init(session: DeviceSession) { self.session = session }

    public func run(_ macro: Macro, onStep: (@Sendable (Int, Macro.Step) -> Void)? = nil) async throws {
        for (index, step) in macro.steps.enumerated() {
            onStep?(index, step)
            switch step.kind {
            case .wait:
                try? await Task.sleep(for: .milliseconds(step.waitMilliseconds))
            case .tap:
                await session.sendPointer(x: step.x, y: step.y, down: true)
                try? await Task.sleep(for: .milliseconds(step.holdMilliseconds))
                await session.sendPointer(x: step.x, y: step.y, down: false)
                try? await Task.sleep(for: .milliseconds(step.waitMilliseconds))
            }
        }
    }
}
