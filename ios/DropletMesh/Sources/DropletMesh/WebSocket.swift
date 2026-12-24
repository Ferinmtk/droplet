import Foundation
import CryptoKit

/// RFC 6455 framing for the mesh link (docs/mesh.md §9.4): text frames of one JSON object each,
/// at most 1 MiB, no extensions, pings and close. A client masks what it sends; a server doesn't.
public enum WebSocket {
    public static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    public enum Opcode: UInt8 {
        case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA
    }

    public struct Frame: Equatable {
        public var fin: Bool
        public var opcode: UInt8
        public var payload: Data

        public init(fin: Bool = true, opcode: Opcode, payload: Data) {
            self.fin = fin
            self.opcode = opcode.rawValue
            self.payload = payload
        }

        init(fin: Bool, rawOpcode: UInt8, payload: Data) {
            self.fin = fin
            self.opcode = rawOpcode
            self.payload = payload
        }
    }

    public struct ProtocolError: Error, LocalizedError {
        public let message: String
        public let code: UInt16
        public var errorDescription: String? { message }
    }

    /// Sec-WebSocket-Accept for a Sec-WebSocket-Key.
    public static func acceptKey(_ key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + guid).utf8))).base64EncodedString()
    }

    public static func newKey() -> String { MeshCrypto.randomBytes(16).base64EncodedString() }

    /// One frame on the wire.
    public static func encode(_ frame: Frame, mask: Bool) -> Data {
        var out = Data()
        out.append((frame.fin ? 0x80 : 0) | (frame.opcode & 0x0F))
        let n = frame.payload.count
        let maskBit: UInt8 = mask ? 0x80 : 0
        if n < 126 {
            out.append(maskBit | UInt8(n))
        } else if n <= 0xFFFF {
            out.append(maskBit | 126)
            out.append(UInt8(n >> 8 & 0xFF))
            out.append(UInt8(n & 0xFF))
        } else {
            out.append(maskBit | 127)
            for i in (0..<8).reversed() { out.append(UInt8(UInt64(n) >> (UInt64(i) * 8) & 0xFF)) }
        }
        if mask {
            let key = [UInt8](MeshCrypto.randomBytes(4))
            out.append(contentsOf: key)
            var p = [UInt8](frame.payload)
            for i in 0..<p.count { p[i] ^= key[i & 3] }
            out.append(contentsOf: p)
        } else {
            out.append(frame.payload)
        }
        return out
    }

    public static func text(_ s: String, mask: Bool) -> Data { encode(Frame(opcode: .text, payload: Data(s.utf8)), mask: mask) }

    public static func close(code: UInt16, reason: String, mask: Bool) -> Data {
        var p = Data([UInt8(code >> 8), UInt8(code & 0xFF)])
        p.append(Data(reason.utf8.prefix(120)))
        return encode(Frame(opcode: .close, payload: p), mask: mask)
    }

    /// Takes bytes as they arrive and gives back whole frames.
    public struct Parser {
        public let maxPayload: Int
        /// A server requires masked frames; a client requires unmasked ones.
        public let expectMasked: Bool
        private var buf: [UInt8] = []

        public init(expectMasked: Bool, maxPayload: Int = Mesh.maxFrame) {
            self.expectMasked = expectMasked
            self.maxPayload = maxPayload
        }

        public mutating func append(_ data: Data) { buf.append(contentsOf: data) }

        public var buffered: Int { buf.count }

        /// The next whole frame, nil if more bytes are needed. Throws on a protocol error.
        public mutating func next() throws -> Frame? {
            guard buf.count >= 2 else { return nil }
            let b0 = buf[0], b1 = buf[1]
            if b0 & 0x70 != 0 { throw ProtocolError(message: "reserved bits set (no extensions here)", code: 1002) }
            let masked = b1 & 0x80 != 0
            if masked != expectMasked {
                throw ProtocolError(message: expectMasked ? "a client frame must be masked" : "a server frame must not be masked",
                                    code: 1002)
            }
            var len = UInt64(b1 & 0x7F)
            var i = 2
            if len == 126 {
                guard buf.count >= 4 else { return nil }
                len = UInt64(buf[2]) << 8 | UInt64(buf[3])
                i = 4
            } else if len == 127 {
                guard buf.count >= 10 else { return nil }
                len = 0
                for k in 2..<10 { len = len << 8 | UInt64(buf[k]) }
                i = 10
            }
            if len > UInt64(maxPayload) { throw ProtocolError(message: "frame too large", code: 1009) }
            let opcode = b0 & 0x0F
            let fin = b0 & 0x80 != 0
            if opcode >= 0x8 && (!fin || len > 125) {
                throw ProtocolError(message: "bad control frame", code: 1002)
            }
            var key: [UInt8] = []
            if masked {
                guard buf.count >= i + 4 else { return nil }
                key = Array(buf[i..<(i + 4)])
                i += 4
            }
            let n = Int(len)
            guard buf.count >= i + n else { return nil }
            var payload = Array(buf[i..<(i + n)])
            if masked { for k in 0..<n { payload[k] ^= key[k & 3] } }
            buf.removeFirst(i + n)
            return Frame(fin: fin, rawOpcode: opcode, payload: Data(payload))
        }
    }

    /// Joins fragments into messages, and keeps their total under the limit.
    public struct Assembler {
        public let maxMessage: Int
        private var parts = Data()
        private var opcode: UInt8? = nil

        public init(maxMessage: Int = Mesh.maxFrame) { self.maxMessage = maxMessage }

        public enum Event: Equatable {
            case text(String)
            case binary(Data)
            case ping(Data)
            case pong(Data)
            case close(UInt16?, String)
        }

        public mutating func take(_ f: Frame) throws -> Event? {
            switch f.opcode {
            case Opcode.ping.rawValue: return .ping(f.payload)
            case Opcode.pong.rawValue: return .pong(f.payload)
            case Opcode.close.rawValue:
                let p = [UInt8](f.payload)
                if p.count >= 2 {
                    return .close(UInt16(p[0]) << 8 | UInt16(p[1]), String(decoding: p[2...], as: UTF8.self))
                }
                return .close(nil, "")
            case Opcode.text.rawValue, Opcode.binary.rawValue:
                guard opcode == nil else { throw ProtocolError(message: "a new message inside a fragmented one", code: 1002) }
                if f.fin { return try finish(f.opcode, f.payload) }
                opcode = f.opcode
                parts = f.payload
                return nil
            case Opcode.continuation.rawValue:
                guard let op = opcode else { throw ProtocolError(message: "a continuation with nothing to continue", code: 1002) }
                parts.append(f.payload)
                if parts.count > maxMessage { throw ProtocolError(message: "message too large", code: 1009) }
                guard f.fin else { return nil }
                let data = parts
                parts = Data()
                opcode = nil
                return try finish(op, data)
            default:
                throw ProtocolError(message: "unknown opcode \(f.opcode)", code: 1002)
            }
        }

        private func finish(_ op: UInt8, _ data: Data) throws -> Event {
            if op == Opcode.binary.rawValue { return .binary(data) }
            guard let s = String(data: data, encoding: .utf8) else {
                throw ProtocolError(message: "text that isn't UTF-8", code: 1007)
            }
            return .text(s)
        }
    }
}
