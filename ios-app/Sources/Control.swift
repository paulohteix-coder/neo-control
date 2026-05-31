import Foundation

/// Builds DJI Neo control packets — Swift port of control.py.
/// Stick packet: 0x01/0x0a, 4x 11-bit channels packed LE at bit 24 (byte 3),
/// order roll/pitch/throttle/yaw, range 364..1024..1684.
enum Control {
    static let APP: UInt8 = 0x02
    static let FC: UInt8 = 0x03
    static let RC_RECV: UInt8 = 0xa9

    static let CH_MIN = 364, CH_CENTER = 1024, CH_MAX = 1684
    static let chStartBit = 24, chWidth = 11

    /// Real resting (all-centered) 0x01/0x0a payload template; bytes 20-22 = counter.
    static let neutralStick: [UInt8] = [
        0x01,0x0d,0x00,0x00,0x04,0x20,0x00,0x01,0x08,0x40,0x00,0x02,0x00,0x00,
        0x06,0x55,0x01,0x04,0x56,0x08,0x46,0xf8,0x12,0x00,0x00,0x00,0x00,0x00,
    ]

    static func clamp(_ v: Int) -> Int { max(CH_MIN, min(CH_MAX, v)) }

    /// Map a joystick axis in [-1, +1] to a channel value 364..1684.
    static func axis(_ x: Double) -> Int {
        Int((Double(CH_CENTER) + max(-1, min(1, x)) * Double(CH_MAX - CH_CENTER)).rounded())
    }

    // set/get an n-bit little-endian field inside a byte buffer
    private static func setBits(_ buf: inout [UInt8], start: Int, width: Int, value: Int) {
        for i in 0..<width {
            let bit = (value >> i) & 1
            let pos = start + i
            let byte = pos / 8, off = pos % 8
            if bit == 1 { buf[byte] |= (1 << off) } else { buf[byte] &= ~(1 << off) }
        }
    }

    /// 28-byte 0x01/0x0a payload for the given channel values + running counter.
    static func stickPayload(roll: Int = CH_CENTER, pitch: Int = CH_CENTER,
                             throttle: Int = CH_CENTER, yaw: Int = CH_CENTER,
                             counter: Int = 0) -> [UInt8] {
        var buf = neutralStick
        let chans = [clamp(roll), clamp(pitch), clamp(throttle), clamp(yaw)]
        for (k, c) in chans.enumerated() {
            setBits(&buf, start: chStartBit + k * chWidth, width: chWidth, value: c)
        }
        buf[20] = UInt8(counter & 0xFF)
        buf[21] = UInt8((counter >> 8) & 0xFF)
        buf[22] = UInt8((counter >> 16) & 0xFF)
        return buf
    }

    /// Full DUML stick packet (roll/pitch/throttle/yaw as -1..1 joystick axes).
    static func stickPacket(roll: Double, pitch: Double, throttle: Double, yaw: Double,
                            seq: UInt16, counter: Int) -> DUML.Packet {
        DUML.Packet(sender: APP, receiver: RC_RECV, seq: seq,
                    cmdType: 0x00, cmdSet: 0x01, cmdId: 0x0a,
                    payload: stickPayload(roll: axis(roll), pitch: axis(pitch),
                                          throttle: axis(throttle), yaw: axis(yaw),
                                          counter: counter))
    }

    // Discrete flight command (inner DUML; tunnel via 0x51/0x01 to send).
    // param: 0x01 = takeoff, 0x02 = land, 0x1e = force-land.
    static func flightCommand(_ param: UInt8, seq: UInt16) -> DUML.Packet {
        DUML.Packet(sender: APP, receiver: FC, seq: seq,
                    cmdType: 0x40, cmdSet: 0x03, cmdId: 0x2a, payload: [param])
    }

    // Param probe. The Neo does NOT answer by-index (0x03/0xf0 → 0 params), so we
    // query INFO by HASH (0x03/0xf7) for the hashes DJI Fly actually uses (read
    // 0xf8 + write 0xf9), extracted from captures/20260531-075217_dji-A. Reply
    // (tunneled) = status:u8,type_id:u16,size:u16,attr:u16,min:4,max:4,def:4,name.
    static let probeHashes: [UInt32] = [
        0x01826b23, 0x03279346, 0x136cd9f3, 0x1b0eca70, 0x2cd3042c, 0x2d37ab17,
        0x382b72dd, 0x38b630d9, 0x402964f2, 0x407ac3bc, 0x67040b59, 0x7a173d91,
        0x8ab4801e, 0x8ae67387, 0x9443c803, 0x995d69a0, 0xa17362ed, 0xa3678887,
        0xaffe7780, 0xc96b252b, 0xde3b160b, 0xfbbd483c, 0xfbef4ad0,
    ]

    static func paramInfoByHash(_ hash: UInt32, seq: UInt16) -> DUML.Packet {
        DUML.Packet(sender: APP, receiver: FC, seq: seq,
                    cmdType: 0x40, cmdSet: 0x03, cmdId: 0xf7,
                    payload: [UInt8(hash & 0xFF), UInt8((hash >> 8) & 0xFF),
                              UInt8((hash >> 16) & 0xFF), UInt8((hash >> 24) & 0xFF)])
    }

    /// Wrap an inner DUML command in the 0x51/0x01 transparent-transmission
    /// tunnel. Verified byte-for-byte against DJI Fly's takeoff/land packets:
    /// outer sender 0x3b → recv 0xe9, payload = inner + a 22-byte routing
    /// trailer whose bytes [5:6] echo the outer seq.
    static func tunnel(_ inner: DUML.Packet, seq: UInt16) -> DUML.Packet {
        let trailer: [UInt8] = [
            0xfe, 0x91, 0x02, 0x55, 0x02,
            UInt8(seq & 0xFF), UInt8(seq >> 8), 0x00, 0x00,
            0xff, 0xff, 0xff, 0xff, 0x01, 0x82,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ]
        return DUML.Packet(sender: 0x3b, receiver: 0xe9, seq: seq,
                           cmdType: 0x00, cmdSet: 0x51, cmdId: 0x01,
                           payload: inner.encode() + trailer)
    }
}
