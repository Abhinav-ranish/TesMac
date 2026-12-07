import Foundation
import CryptoKit

/// Minimal RFC 6455 helpers: handshake key, frame encoding, incremental frame parsing.
enum WebSocket {
    static let magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    static func acceptKey(for clientKey: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((clientKey + magic).utf8))
        return Data(digest).base64EncodedString()
    }

    enum Opcode: UInt8 {
        case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA
    }

    /// Server-to-client frames are never masked.
    static func frame(_ opcode: Opcode, _ payload: Data) -> Data {
        var out = Data()
        out.reserveCapacity(payload.count + 10)
        out.append(0x80 | opcode.rawValue)
        let n = payload.count
        if n < 126 {
            out.append(UInt8(n))
        } else if n <= 0xFFFF {
            out.append(126)
            out.append(UInt8((n >> 8) & 0xFF))
            out.append(UInt8(n & 0xFF))
        } else {
            out.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((UInt64(n) >> UInt64(shift)) & 0xFF))
            }
        }
        out.append(payload)
        return out
    }

    struct Message {
        let opcode: Opcode
        let payload: Data
    }

    /// Accumulates bytes from the socket and yields complete (defragmented) messages.
    struct Parser {
        private var buffer = Data()
        private var fragments = Data()
        private var fragmentOpcode: Opcode?
        static let maxMessage = 1 << 20  // clients only send small control/input messages

        enum ParseError: Error { case protocolError, tooLarge }

        mutating func feed(_ data: Data) throws -> [Message] {
            buffer.append(data)
            var messages: [Message] = []
            while let frame = try nextFrame() {
                let (fin, opcode, payload) = frame
                switch opcode {
                case .ping, .pong, .close:
                    messages.append(Message(opcode: opcode, payload: payload))
                case .text, .binary:
                    if fin {
                        messages.append(Message(opcode: opcode, payload: payload))
                    } else {
                        fragmentOpcode = opcode
                        fragments = payload
                    }
                case .continuation:
                    guard let op = fragmentOpcode else { throw ParseError.protocolError }
                    fragments.append(payload)
                    if fragments.count > Parser.maxMessage { throw ParseError.tooLarge }
                    if fin {
                        messages.append(Message(opcode: op, payload: fragments))
                        fragments = Data()
                        fragmentOpcode = nil
                    }
                }
            }
            return messages
        }

        private mutating func nextFrame() throws -> (Bool, Opcode, Data)? {
            let bytes = [UInt8](buffer.prefix(14))
            guard bytes.count >= 2 else { return nil }
            let fin = bytes[0] & 0x80 != 0
            guard let opcode = Opcode(rawValue: bytes[0] & 0x0F) else { throw ParseError.protocolError }
            let masked = bytes[1] & 0x80 != 0
            guard masked else { throw ParseError.protocolError }  // clients must mask
            var length = UInt64(bytes[1] & 0x7F)
            var offset = 2
            if length == 126 {
                guard bytes.count >= 4 else { return nil }
                length = UInt64(bytes[2]) << 8 | UInt64(bytes[3])
                offset = 4
            } else if length == 127 {
                guard bytes.count >= 10 else { return nil }
                length = 0
                for i in 2..<10 { length = length << 8 | UInt64(bytes[i]) }
                offset = 10
            }
            guard length <= UInt64(Parser.maxMessage) else { throw ParseError.tooLarge }
            guard bytes.count >= offset + 4 else { return nil }
            let mask = Array(bytes[offset..<offset + 4])
            offset += 4
            let total = offset + Int(length)
            guard buffer.count >= total else { return nil }
            let start = buffer.startIndex
            var payload = [UInt8](buffer[(start + offset)..<(start + total)])
            for i in 0..<payload.count { payload[i] ^= mask[i & 3] }
            buffer = Data(buffer[(start + total)...])
            return (fin, opcode, Data(payload))
        }
    }
}
