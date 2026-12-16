import Foundation

/// The private framing used for UDP between the PC bridge and the app (see
/// docs/plans/UDP-SUPPORT.md). After a SOCKS5 request with command 0x83 the
/// stream carries frames, in both directions:
///
///     u16 length (big-endian) | atyp | address | u16 port | payload
///
/// atyp 1 = IPv4 (4 bytes), 4 = IPv6 (16 bytes), 3 = name (u8 length + bytes).
/// PC to phone: the destination. Phone to PC: the same destination, as the
/// reply's source, exactly as the PC sent it.
///
/// Pure Swift with no Network or UIKit dependency, so it is unit-tested in CI.
enum UdpFrame {
    enum Address: Hashable {
        case ipv4([UInt8])
        case ipv6([UInt8])
        case name(String)
    }

    struct Destination: Hashable {
        var address: Address
        var port: UInt16
    }

    struct Datagram: Equatable {
        var destination: Destination
        var payload: [UInt8]
    }

    static let maxBodyLength = 65535

    /// Bytes of atyp + address + port at the start of `body`, or nil if malformed.
    static func headerLength(_ body: ArraySlice<UInt8>) -> Int? {
        guard let atyp = body.first else { return nil }
        let start = body.startIndex
        let n: Int
        switch atyp {
        case 1: n = 1 + 4 + 2
        case 4: n = 1 + 16 + 2
        case 3:
            guard body.count >= 2 else { return nil }
            let nameLength = Int(body[start + 1])
            guard nameLength > 0 else { return nil }
            n = 1 + 1 + nameLength + 2
        default: return nil
        }
        return body.count >= n ? n : nil
    }

    /// Parses one frame body (everything after the length field).
    static func decodeBody(_ body: ArraySlice<UInt8>) -> Datagram? {
        guard let h = headerLength(body) else { return nil }
        let s = body.startIndex
        let address: Address
        switch body[s] {
        case 1: address = .ipv4(Array(body[(s + 1)..<(s + 5)]))
        case 4: address = .ipv6(Array(body[(s + 1)..<(s + 17)]))
        default:
            let length = Int(body[s + 1])
            guard let text = String(bytes: body[(s + 2)..<(s + 2 + length)], encoding: .utf8) else { return nil }
            address = .name(text)
        }
        let port = UInt16(body[s + h - 2]) << 8 | UInt16(body[s + h - 1])
        return Datagram(destination: Destination(address: address, port: port), payload: Array(body[(s + h)...]))
    }

    static func encodeHeader(_ destination: Destination) -> [UInt8] {
        var out: [UInt8]
        switch destination.address {
        case .ipv4(let bytes): out = [1] + bytes
        case .ipv6(let bytes): out = [4] + bytes
        case .name(let text):
            let bytes = Array(text.utf8.prefix(255))
            out = [3, UInt8(bytes.count)] + bytes
        }
        out.append(UInt8(destination.port >> 8))
        out.append(UInt8(destination.port & 0xFF))
        return out
    }

    /// A complete frame including the length field, or nil if it would be too long.
    static func encode(_ datagram: Datagram) -> [UInt8]? {
        let body = encodeHeader(datagram.destination) + datagram.payload
        guard body.count <= maxBodyLength else { return nil }
        return [UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body
    }

    /// Takes every complete frame off the front of `buffer`. `malformed` is true if
    /// the stream is corrupt and must be closed.
    static func extract(from buffer: inout [UInt8]) -> (frames: [Datagram], malformed: Bool) {
        var frames: [Datagram] = []
        var offset = 0
        while buffer.count - offset >= 2 {
            let length = Int(buffer[offset]) << 8 | Int(buffer[offset + 1])
            guard length > 0 else { return (frames, true) }
            guard buffer.count - offset - 2 >= length else { break }
            let body = buffer[(offset + 2)..<(offset + 2 + length)]
            guard let datagram = decodeBody(body) else { return (frames, true) }
            frames.append(datagram)
            offset += 2 + length
        }
        if offset > 0 { buffer.removeFirst(offset) }
        return (frames, false)
    }
}
