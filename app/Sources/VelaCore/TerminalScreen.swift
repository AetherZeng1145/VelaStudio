import Foundation

/// Incremental UTF-8 decoder + a small VT100 screen model.
///
/// The guest writes raw bytes that may split multi-byte characters across
/// `recv` calls and mixes CRLF with ANSI sequences; decoding per chunk is what
/// produces mojibake. This type keeps decoder state and interprets the subset
/// of VT100 that NuttX NSH actually uses.
public final class TerminalScreen: @unchecked Sendable {
    public struct Cell: Equatable, Sendable {
        public var scalar: Character = " "
        public var bold = false
    }

    private let lock = NSLock()
    private var decoder = UTF8Decoder()
    private var parser = EscapeParser()
    private var lines: [[Character]] = [[]]
    private var row = 0
    private var column = 0
    private let columns: Int
    private let maxLines: Int

    public init(columns: Int = 100, maxLines: Int = 2000) {
        self.columns = columns
        self.maxLines = maxLines
    }

    public func feed(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        for scalar in decoder.decode(data) {
            handle(scalar)
        }
    }

    /// Full screen as text, trailing blanks trimmed.
    public func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        var output: [String] = []
        output.reserveCapacity(lines.count)
        for line in lines {
            var text = String(line)
            while text.hasSuffix(" ") { text.removeLast() }
            output.append(text)
        }
        while output.first?.isEmpty == true { output.removeFirst() }
        while output.last?.isEmpty == true { output.removeLast() }
        return output.joined(separator: "\n")
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        lines = [[]]
        row = 0
        column = 0
    }

    // MARK: - Parsing

    private func handle(_ scalar: Unicode.Scalar) {
        switch parser.state {
        case .ground:
            switch scalar {
            case "\r": column = 0
            case "\n": newline()
            case "\u{08}": column = max(0, column - 1)
            case "\u{07}": break
            case "\u{1B}": parser.state = .escape
            case "\t": column = min(columns - 1, (column / 8 + 1) * 8)
            default:
                if scalar.value < 0x20 { return }
                put(Character(scalar))
            }
        case .escape:
            if scalar == "[" {
                parser.state = .csi
                parser.parameter = ""
            } else {
                parser.state = .ground
            }
        case .csi:
            let value = scalar.value
            if value >= 0x40 && value <= 0x7E {
                applyCSI(final: Character(scalar), parameter: parser.parameter)
                parser.state = .ground
                parser.parameter = ""
            } else if parser.parameter.count < 12 {
                parser.parameter.append(Character(scalar))
            }
        }
    }

    private func put(_ character: Character) {
        if column >= columns { newline() }
        if lines[row].count < column {
            lines[row].append(contentsOf: repeatElement(" ", count: column - lines[row].count))
        }
        if column < lines[row].count {
            lines[row][column] = character
        } else {
            lines[row].append(character)
        }
        column += 1
    }

    private func newline() {
        column = 0
        row += 1
        if row >= lines.count {
            lines.append([])
            if lines.count > maxLines { lines.removeFirst(lines.count - maxLines); row -= 1 }
        }
    }

    private func applyCSI(final: Character, parameter: String) {
        let numbers = parameter.split(separator: ";").map { Int($0) ?? 0 }
        switch final {
        case "K": // erase in line
            let mode = numbers.first ?? 0
            switch mode {
            case 0: if lines[row].count > column { lines[row].removeSubrange(column...) }
            case 1: for index in 0..<min(column + 1, lines[row].count) { lines[row][index] = " " }
            default: lines[row].removeAll()
            }
        case "J": // erase in display
            let mode = numbers.first ?? 0
            if mode == 2 {
                lines = [[]]
                row = 0
                column = 0
            } else if mode == 0 {
                if lines[row].count > column { lines[row].removeSubrange(column...) }
                if row + 1 < lines.count { lines.removeSubrange((row + 1)...) }
            }
        case "H", "f": // cursor position
            let targetRow = max(1, numbers.first ?? 1) - 1
            let targetColumn = max(1, numbers.count > 1 ? numbers[1] : 1) - 1
            row = min(targetRow, maxLines - 1)
            while lines.count <= row { lines.append([]) }
            column = min(targetColumn, columns - 1)
        case "A": row = max(0, row - max(1, numbers.first ?? 1))
        case "B": row = min(lines.count, row + max(1, numbers.first ?? 1))
        case "C": column = min(columns - 1, column + max(1, numbers.first ?? 1))
        case "D": column = max(0, column - max(1, numbers.first ?? 1))
        case "m": break // SGR is not rendered in the text model
        default: break
        }
    }
}

/// Stateful UTF-8 decoder: keeps partial sequences between chunks.
struct UTF8Decoder {
    private var pending: [UInt8] = []
    private var expected = 0

    mutating func decode(_ data: Data) -> [Unicode.Scalar] {
        var scalars: [Unicode.Scalar] = []
        for byte in data {
            if expected == 0 {
                if byte < 0x80 {
                    if let scalar = Unicode.Scalar(UInt32(byte)) { scalars.append(scalar) }
                } else if byte & 0xE0 == 0xC0 {
                    pending = [byte]; expected = 2
                } else if byte & 0xF0 == 0xE0 {
                    pending = [byte]; expected = 3
                } else if byte & 0xF8 == 0xF0 {
                    pending = [byte]; expected = 4
                } else {
                    if let scalar = Unicode.Scalar(0xFFFD) { scalars.append(scalar) }
                }
            } else {
                pending.append(byte)
                if pending.count == expected {
                    let text = String(decoding: pending, as: UTF8.self)
                    if let scalar = text.unicodeScalars.first { scalars.append(scalar) }
                    pending = []
                    expected = 0
                }
            }
        }
        return scalars
    }
}

struct EscapeParser {
    enum State { case ground, escape, csi }
    var state: State = .ground
    var parameter: String = ""
}
