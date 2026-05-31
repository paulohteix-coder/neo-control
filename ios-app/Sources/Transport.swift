import Foundation

/// DJI reliable-transport layer (between UDP and DUML) — FULLY DECODED and
/// verified byte-for-byte against captures. See FINDINGS.md.
///
/// Header (little-endian):
///   [0:2] length(10-bit) | flags(0x80)
///   [2:4] session id (phone chooses it)
///   [4:6] send seq      (starts base+8, +8 per data frame)
///   [6]   type          (0x00 SYN, 0x05 uplink data)
///   [7]   checksum       = XOR of bytes[0..6]
///   [8:10] ack pointer   (= previous send seq)
///   [10:12] send seq (repeat)
///   [12:16] 0x00000000
///   [16]  message counter (per DUML message, +1)
///   [17:20] 01 00 00
///   [20:]  DUML packet
///
/// The phone picks the session id and proposes window/MTU params in the SYN;
/// the drone replies with a 9-byte ack. The drone's downlink seq is always 0
/// (fire-and-forget telemetry), so we don't need to ack it.
final class Transport {
    let session: UInt16
    let baseSeq: UInt16
    private var seq: UInt16
    private var prevSeq: UInt16
    private var msgCounter: UInt8 = 1
    // Reliable retransmission: data frames the drone hasn't cumulatively acked.
    // The drone's downlink is in-order; one lost uplink frame wedges everything
    // after it until we resend, so we keep sent frames here and replay the
    // backlog when the drone's ack stalls.
    private var unacked: [(seq: UInt16, bytes: [UInt8])] = []
    private let maxUnacked = 1024

    /// SYN tail (bytes 8+) captured from DJI Fly: base seq (overwritten per
    /// session below) + window/MTU params (0x6400=100, 0x05c0=1472 MTU,
    /// 0x0014=20). Replayed verbatim apart from the base seq.
    static let synTail: [UInt8] = [
        0xc0,0xaf, 0x64,0x00, 0x64,0x00, 0xc0,0x05, 0x14,0x00, 0x00,0x64,
        0x00,0x00, 0x01,0x90, 0x01, 0xc0,0x05, 0x14,0x00, 0x00,0x64,0x00,
        0x14,0x00, 0x64,0x00, 0xc0,0x05, 0x14,0x00, 0x00,0x64,0x00, 0x01,
        0x01,0x04,0x01,0x02,
    ]

    /// DJI Fly picks a fresh random session id AND base seq each connect; reusing
    /// a fixed base across attempts can wedge the drone's session state.
    init(session: UInt16 = 0xd5f8, baseSeq: UInt16 = 0xafc0) {
        self.session = session
        self.baseSeq = baseSeq
        self.seq = baseSeq &+ 8
        self.prevSeq = baseSeq
    }


    private static func xorck(_ b: [UInt8]) -> UInt8 {
        b[0] ^ b[1] ^ b[2] ^ b[3] ^ b[4] ^ b[5] ^ b[6]
    }

    /// Session-open datagram (send once on connect; expect a 9-byte ack back).
    func openSession() -> [UInt8] {
        let total = 8 + Transport.synTail.count   // = 48
        var h: [UInt8] = [
            UInt8(total & 0xFF), 0x80 | UInt8((total >> 8) & 0x03),
            UInt8(session & 0xFF), UInt8(session >> 8),
            0x00, 0x00, 0x00, 0x00,
        ]
        h[7] = Transport.xorck(h)
        var tail = Transport.synTail
        tail[0] = UInt8(baseSeq & 0xFF)   // overwrite the captured base seq
        tail[1] = UInt8(baseSeq >> 8)
        return h + tail
    }

    /// Build a type=0x04 ACK frame acknowledging the drone's reliable downlink
    /// window up to `cursor`. The drone will not stream telemetry / run the
    /// file transfer / grant authority until we keep acking this window.
    ///   [0:2] len|flags  [2:4] session  [4:6] 0  [6] 0x04  [7] XOR(0:7)
    ///   [8:12] cursor (twice)  [12:16] 0  [16:20] base 0xafc0 (twice)
    ///   [20:24] 0  [24:28] our send-seq (twice)  [28:34] 0
    func ackFrame(cursor: UInt16) -> [UInt8] {
        let mine = seq
        var h: [UInt8] = [0x22, 0x80, UInt8(session & 0xFF), UInt8(session >> 8),
                          0x00, 0x00, 0x04, 0x00]
        h[7] = Transport.xorck(h)
        let cl = UInt8(cursor & 0xFF), ch = UInt8(cursor >> 8)
        let ml = UInt8(mine & 0xFF), mh = UInt8(mine >> 8)
        let bl = UInt8(baseSeq & 0xFF), bh = UInt8(baseSeq >> 8)
        h += [cl, ch, cl, ch, 0, 0, 0, 0,
              bl, bh, bl, bh, 0, 0, 0, 0,
              ml, mh, ml, mh, 0, 0, 0, 0, 0, 0]
        return h
    }

    /// Wrap DUML bytes in a transport data frame (advances seq + counter).
    func frame(_ duml: [UInt8]) -> [UInt8] {
        let total = 20 + duml.count
        var h: [UInt8] = [
            UInt8(total & 0xFF), 0x80 | UInt8((total >> 8) & 0x03),
            UInt8(session & 0xFF), UInt8(session >> 8),
            UInt8(seq & 0xFF), UInt8(seq >> 8),
            0x05, 0x00,
        ]
        h[7] = Transport.xorck(h)
        h.append(contentsOf: [
            UInt8(prevSeq & 0xFF), UInt8(prevSeq >> 8),  // ack pointer
            UInt8(seq & 0xFF), UInt8(seq >> 8),          // seq repeat
            0, 0, 0, 0,
            msgCounter,
            0x01, 0x00, 0x00,
        ])
        let f = h + duml
        unacked.append((seq, f))                       // keep for retransmission
        if unacked.count > maxUnacked { unacked.removeFirst(unacked.count - maxUnacked) }
        prevSeq = seq
        seq = seq &+ 8
        msgCounter = msgCounter &+ 1
        return f
    }

    /// The drone reports the highest of our send-seq it has accepted in the
    /// `[24:26]` field of its 34-byte type-0x01 STAT frames. Drop everything it
    /// has cumulatively acked from the retransmit buffer.
    func ack(upTo droneAck: UInt16) {
        while let first = unacked.first, Transport.reached(droneAck, first.seq) {
            unacked.removeFirst()
        }
    }

    /// True if cumulative ack `ack` has reached/passed seq `s` (mod 2^16).
    private static func reached(_ ack: UInt16, _ s: UInt16) -> Bool {
        (ack &- s) & 0xFFFF < 0x8000
    }

    var hasUnacked: Bool { !unacked.isEmpty }

    /// Oldest unacked frames (in send order) to retransmit when the ack stalls.
    func retransmitBatch(max: Int) -> [[UInt8]] {
        unacked.prefix(max).map { $0.bytes }
    }
}
