// Panel input primitives.
//
// The app never uses these to install or uninstall anything — those go through
// the firmware's own entry points — they only serve the operator-facing
// `tap` / `longpress` / `swipe` control-port commands.

/// A screen snapshot in the display's BGRA layout.
public struct PanelFrame: Sendable {
    public var width: Int
    public var height: Int
    public var pixels: [UInt8]
    public init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width; self.height = height; self.pixels = pixels
    }
}

public extension DeviceSession {
    func tapPoint(x: Int, y: Int) async {
        await sendPointer(x: x, y: y, down: true)
        try? await Task.sleep(for: .milliseconds(110))
        await sendPointer(x: x, y: y, down: false)
        try? await Task.sleep(for: .milliseconds(280))
    }

    func longPressPoint(x: Int, y: Int, hold: Duration = .milliseconds(900)) async {
        await sendPointer(x: x, y: y, down: true)
        try? await Task.sleep(for: hold)
        await sendPointer(x: x, y: y, down: false)
        try? await Task.sleep(for: .milliseconds(450))
    }

    /// Horizontal swipe.  The launcher opens its app list on a left swipe from
    /// the watch face; an upward swipe opens the widget stream instead.
    func swipeHorizontal(left: Bool) async {
        let y = 240
        let from = left ? 300 : 40
        let to = left ? 40 : 300
        await sendPointer(x: from, y: y, down: true)
        try? await Task.sleep(for: .milliseconds(60))
        var x = from
        while left ? (x > to) : (x < to) {
            x = left ? max(to, x - 32) : min(to, x + 32)
            await sendPointer(x: x, y: y, down: true)
            try? await Task.sleep(for: .milliseconds(16))
        }
        await sendPointer(x: to, y: y, down: false)
        try? await Task.sleep(for: .milliseconds(420))
    }

    func swipePanel(up: Bool) async {
        let x = 168
        let from = up ? 430 : 110
        let to = up ? 90 : 430
        await sendPointer(x: x, y: from, down: true)
        try? await Task.sleep(for: .milliseconds(60))
        var y = from
        while up ? (y > to) : (y < to) {
            y = up ? max(to, y - 34) : min(to, y + 40)
            await sendPointer(x: x, y: y, down: true)
            try? await Task.sleep(for: .milliseconds(18))
        }
        await sendPointer(x: x, y: to, down: false)
        try? await Task.sleep(for: .milliseconds(380))
    }
}


