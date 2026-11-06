import Foundation

/// L2CAP + ATT framing for the BLE bridge.
///
/// The firmware's GATT server lives behind the HCI link. CoreBluetooth speaks
/// GATT to us, so writes are wrapped into an ATT Write Request on L2CAP CID
/// 0x0004, and guest notifications are unwrapped back into characteristic
/// updates.
public enum ATTCodec {
    public enum Opcode: UInt8 {
        case errorResponse = 0x01
        case exchangeMTURequest = 0x02
        case exchangeMTUResponse = 0x03
        case findInformationRequest = 0x04
        case findInformationResponse = 0x05
        case readByTypeRequest = 0x08
        case readByTypeResponse = 0x09
        case readRequest = 0x0A
        case readResponse = 0x0B
        case writeRequest = 0x12
        case writeResponse = 0x13
        case handleValueNotification = 0x1B
        case handleValueIndication = 0x1D
    }

    public static let attCID: UInt16 = 0x0004

    /// Wraps an ATT PDU into an L2CAP basic frame.
    public static func l2cap(_ pdu: Data) -> Data {
        var frame = Data()
        let length = UInt16(pdu.count)
        frame.append(UInt8(length & 0xFF))
        frame.append(UInt8(length >> 8))
        frame.append(UInt8(attCID & 0xFF))
        frame.append(UInt8(attCID >> 8))
        frame.append(pdu)
        return frame
    }

    public static func unwrapL2CAP(_ frame: Data) -> (cid: UInt16, payload: Data)? {
        guard frame.count >= 4 else { return nil }
        let length = Int(frame[frame.startIndex]) | (Int(frame[frame.startIndex + 1]) << 8)
        let cid = UInt16(frame[frame.startIndex + 2]) | (UInt16(frame[frame.startIndex + 3]) << 8)
        let start = frame.startIndex + 4
        let end = min(start + length, frame.endIndex)
        guard end > start else { return nil }
        return (cid, frame[start..<end])
    }

    public static func writeRequest(handle: UInt16, value: Data) -> Data {
        var pdu = Data([Opcode.writeRequest.rawValue])
        pdu.append(UInt8(handle & 0xFF))
        pdu.append(UInt8(handle >> 8))
        pdu.append(value)
        return l2cap(pdu)
    }

    public static func readResponse(handle: UInt16, value: Data) -> Data {
        var pdu = Data([Opcode.readResponse.rawValue])
        pdu.append(UInt8(handle & 0xFF))
        pdu.append(UInt8(handle >> 8))
        pdu.append(value)
        return l2cap(pdu)
    }

    public static func notification(handle: UInt16, value: Data) -> Data {
        var pdu = Data([Opcode.handleValueNotification.rawValue])
        pdu.append(UInt8(handle & 0xFF))
        pdu.append(UInt8(handle >> 8))
        pdu.append(value)
        return l2cap(pdu)
    }

    /// Extracts a characteristic value from a notification/indication PDU.
    public static func parseNotification(_ frame: Data) -> (handle: UInt16, value: Data)? {
        guard let (cid, pdu) = unwrapL2CAP(frame), cid == attCID, pdu.count >= 3 else { return nil }
        let opcode = pdu[pdu.startIndex]
        guard opcode == Opcode.handleValueNotification.rawValue
            || opcode == Opcode.handleValueIndication.rawValue else { return nil }
        let handle = UInt16(pdu[pdu.startIndex + 1]) | (UInt16(pdu[pdu.startIndex + 2]) << 8)
        return (handle, pdu[(pdu.startIndex + 3)...])
    }
}
