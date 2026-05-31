import Foundation

/// DJI DUML packet codec — Swift port of duml.py (verified against captures).
/// Framing: 0x55 SOF, 10-bit length, CRC-8 header, CRC-16 trailer.
enum DUML {
    static let SOF: UInt8 = 0x55

    /// reflected CRC-8, poly 0x8C (Dallas/Maxim), init 0x77
    static func crc8(_ data: ArraySlice<UInt8>, init initVal: UInt8 = 0x77) -> UInt8 {
        var crc = initVal
        for b in data {
            crc ^= b
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x8C : crc >> 1 }
        }
        return crc
    }

    /// reflected CRC-16, poly 0x8408 (CCITT), init 0x3692
    static func crc16(_ data: ArraySlice<UInt8>, init initVal: UInt16 = 0x3692) -> UInt16 {
        var crc = initVal
        for b in data {
            crc ^= UInt16(b)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x8408 : crc >> 1 }
        }
        return crc
    }

    /// Decode a hex string to bytes (for the captured init/keepalive/authority
    /// templates embedded in the app). Ignores malformed trailing nibbles.
    static func hexBytes(_ s: String) -> [UInt8] {
        let chars = Array(s)
        var out = [UInt8](); out.reserveCapacity(chars.count / 2)
        var i = 0
        while i + 1 < chars.count {
            if let b = UInt8(String(chars[i...i+1]), radix: 16) { out.append(b) }
            i += 2
        }
        return out
    }

    /// Scan a buffer and fully decode every valid DUML frame (CRC-checked).
    /// Used to react to what the drone sends (e.g. the 0x03/0xd7 file transfer).
    static func parseAll(_ data: [UInt8]) -> [Packet] {
        var out: [Packet] = []
        var i = 0
        let n = data.count
        while i < n {
            if data[i] != SOF { i += 1; continue }
            if i + 4 > n || crc8(data[i..<(i+3)]) != data[i+3] { i += 1; continue }
            let verLen = Int(data[i+1]) | (Int(data[i+2]) << 8)
            let length = verLen & 0x3FF
            if length < 13 || i + length > n { i += 1; continue }
            let want = crc16(data[i..<(i+length-2)])
            let got = UInt16(data[i+length-2]) | (UInt16(data[i+length-1]) << 8)
            if want != got { i += 1; continue }
            out.append(Packet(
                sender: data[i+4], receiver: data[i+5],
                seq: UInt16(data[i+6]) | (UInt16(data[i+7]) << 8),
                cmdType: data[i+8], cmdSet: data[i+9], cmdId: data[i+10],
                payload: Array(data[(i+11)..<(i+length-2)])))
            i += length
        }
        return out
    }

    struct Packet {
        var sender: UInt8
        var receiver: UInt8
        var seq: UInt16
        var cmdType: UInt8
        var cmdSet: UInt8
        var cmdId: UInt8
        var payload: [UInt8]
        var version: UInt8 = 1

        func encode() -> [UInt8] {
            let length = 11 + payload.count + 2
            precondition(length <= 0x3FF, "DUML packet too long")
            let verLen = (UInt16(version) << 10) | UInt16(length)
            var buf: [UInt8] = [DUML.SOF, UInt8(verLen & 0xFF), UInt8(verLen >> 8)]
            buf.append(DUML.crc8(buf[0..<3]))
            buf.append(contentsOf: [
                sender, receiver,
                UInt8(seq & 0xFF), UInt8(seq >> 8),
                cmdType, cmdSet, cmdId,
            ])
            buf.append(contentsOf: payload)
            let c = DUML.crc16(buf[0..<buf.count])
            buf.append(UInt8(c & 0xFF)); buf.append(UInt8(c >> 8))
            return buf
        }
    }
}
