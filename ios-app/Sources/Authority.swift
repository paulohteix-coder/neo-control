import Foundation

/// Control-authority handshake on 0x51/0x13.
///
/// The drone advertises a state triplet (01 01 01 = control NOT granted). The
/// phone must continuously reply with state 04 04 04 + an incrementing counter
/// and a millisecond timestamp; that drives the drone to "authorized", after
/// which it honors stick input. Replaying a frozen frame does NOT work — it's a
/// live state machine.
///
/// Reply is the inner 0x51/0x13 DUML (sender 0xee → 0xe9, state already 0x040404),
/// wrapped in a 0x51/0x01 tunnel (0x3b → 0xe9 + a fixed trailer). We overwrite
/// the counter (payload+39 = DUML byte 50) and timestamp (payload+43 = bytes
/// 54..57, LE), then recompute the inner CRC-16.
enum Authority {
    // Captured inner 0x51/0x13 reply with state 04 04 04.
    private static let templateHex =
        "5544041aeee9807300511305040200323331323343423634323744344430394146390004040400000000000001000001010104000000404a0400000000fe54020100f826"
    // Outer 0x51/0x01 tunnel trailer used for the 0x51/0x13 wrap.
    private static let trailerHex = "fe9102550201000000ffffffff018200000000000000"

    private static let template = DUML.hexBytes(templateHex)
    private static let trailer = DUML.hexBytes(trailerHex)
    private static let counterOffset = 50          // in the inner DUML
    private static let timestampOffset = 54

    /// Build a 0x51/0x13 "request authority (state 04)" packet, tunneled,
    /// ready to hand to Transport.frame().
    static func packet(counter: UInt8, timestampMs: UInt32, outerSeq: UInt16) -> [UInt8] {
        var inner = template
        inner[counterOffset] = counter
        inner[timestampOffset]     = UInt8(timestampMs & 0xFF)
        inner[timestampOffset + 1] = UInt8((timestampMs >> 8) & 0xFF)
        inner[timestampOffset + 2] = UInt8((timestampMs >> 16) & 0xFF)
        inner[timestampOffset + 3] = UInt8((timestampMs >> 24) & 0xFF)
        // recompute inner CRC-16 (last 2 bytes)
        let c = DUML.crc16(inner[0..<(inner.count - 2)])
        inner[inner.count - 2] = UInt8(c & 0xFF)
        inner[inner.count - 1] = UInt8(c >> 8)
        // wrap in the 0x51/0x01 tunnel
        let outer = DUML.Packet(sender: 0x3b, receiver: 0xe9, seq: outerSeq,
                                cmdType: 0x00, cmdSet: 0x51, cmdId: 0x01,
                                payload: inner + trailer)
        return outer.encode()
    }
}
