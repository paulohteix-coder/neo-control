import Foundation
import Network
import Observation

/// UDP link to the Neo (192.168.2.1:9003): opens the connection, runs the
/// ~40 Hz control loop, sends discrete commands. Pulls stick values from the
/// Gamepad and frames everything through Transport + DUML/Control.
@Observable final class DroneLink {
    enum State: String { case idle, connecting, waiting, ready, error }
    var state: State = .idle
    var lastError = ""
    var txCount = 0
    var rxCount = 0          // datagrams received from the drone
    var sessionAck = false   // saw the drone's 9-byte session ack
    var authorized = false   // drone advertised control state 04 (granted)
    var flightStatus = ""    // takeoff/land feedback for the UI

    static let host = NWEndpoint.Host("192.168.2.1")
    static let port = NWEndpoint.Port(9003)
    static let rateHz = 40.0

    @ObservationIgnored private var conn: NWConnection?
    // fresh random session per connect (DJI Fly does this; reusing a fixed id
    // across many attempts can wedge the drone's session state).
    @ObservationIgnored private var transport = Transport()
    @ObservationIgnored private var seq: UInt16 = 0
    @ObservationIgnored private var counter = 0
    @ObservationIgnored private var timer: DispatchSourceTimer?
    @ObservationIgnored private var ackTimer: DispatchSourceTimer?
    @ObservationIgnored private var watchdog: DispatchSourceTimer?           // liveness watchdog
    @ObservationIgnored private var lastRxUptime: TimeInterval = 0           // last datagram from drone (any)
    static let rxTimeout = 2.0                           // declare link lost after this much silence in .ready
    @ObservationIgnored private var droneCursor: UInt16 = 0  // reliable downlink position to ack (set from transport.baseSeq on connect)
    @ObservationIgnored private var droneAckOfUs: UInt16 = 0  // highest of our send-seq the drone has accepted
    @ObservationIgnored private var lastAckAdvance: TimeInterval = 0  // when droneAckOfUs last moved (stall detector)
    @ObservationIgnored private var lastRetransmit: TimeInterval = 0
    @ObservationIgnored private weak var pad: Gamepad?
    private let log = AppLog.shared
    // transport.frame() and seq are touched from both the control-loop timer
    // and the receive callback (file-transfer acks), so guard them.
    private let txLock = NSLock()

    private func nextSeq() -> UInt16 { txLock.lock(); seq &+= 1; let s = seq; txLock.unlock(); return s }
    /// Frame a DUML through the transport (thread-safe) and send it.
    private func framedSend(_ duml: [UInt8]) {
        txLock.lock(); let frame = transport.frame(duml); txLock.unlock()
        send(frame)
    }

    func connect(pad: Gamepad) {
        self.pad = pad
        // always start clean — a backgrounded app leaves a dead socket behind
        stopTimers()
        conn?.cancel()
        txCount = 0; rxCount = 0; sessionAck = false; authorized = false; lastError = ""; flightStatus = ""
        tickCount = 0; authCounter = 0; kaIndex = 0
        lastRxUptime = ProcessInfo.processInfo.systemUptime
        state = .connecting
        // fresh random session id AND base seq each connect, like DJI Fly
        let sid = UInt16.random(in: 0x1000...0xFFFE)
        let base = UInt16.random(in: 0x1000...0xF000) & 0xFFF8  // multiple of 8
        transport = Transport(session: sid, baseSeq: base)
        droneCursor = base
        droneAckOfUs = base
        lastAckAdvance = ProcessInfo.processInfo.systemUptime
        lastRetransmit = 0
        seenFromDrone.removeAll()
        log.log(String(format: "connecting to %@:%@ … (session 0x%04x base 0x%04x)", "\(Self.host)", "\(Self.port)", sid, base))
        // Pin the socket to Wi-Fi: the drone is reachable ONLY over its (no-internet)
        // Wi-Fi, so don't let iOS try cellular for it (that caused the spurious
        // "Network is down"/ENETDOWN waiting state when 5G is also up).
        let params = NWParameters.udp
        params.requiredInterfaceType = .wifi
        let c = NWConnection(host: Self.host, port: Self.port, using: params)
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            DispatchQueue.main.async {
                switch st {
                case .ready:
                    self.state = .ready
                    self.lastError = ""   // clear any transient pre-ready waiting error
                    self.log.log("socket ready → SYN + ACK loop + init burst")
                    self.lastRxUptime = ProcessInfo.processInfo.systemUptime
                    self.receiveLoop()
                    self.send(self.transport.openSession())  // session SYN
                    self.startAckLoop()                       // ack drone's reliable window
                    self.startWatchdog()                      // liveness watchdog
                    self.sendInitSequence()
                case .waiting(let e):
                    // .waiting after having been ready means the link dropped
                    // (route/socket lost) — tear down so stale UI can't linger.
                    if self.state == .ready {
                        self.log.log("⚠️ waiting after ready → link down: \(e)")
                        self.resetState(.error, error: "waiting: \(e)")
                    } else {
                        self.state = .waiting; self.lastError = "waiting: \(e)"
                        self.log.log("⚠️ waiting: \(e) (check Local Network permission)")
                    }
                case .failed(let e):
                    self.log.log("❌ failed: \(e)")
                    self.resetState(.error, error: "failed: \(e)")
                case .cancelled:
                    self.resetState(.idle, error: nil)
                default: break
                }
            }
        }
        c.start(queue: .global(qos: .userInteractive))
    }

    func disconnect() {
        conn?.cancel(); conn = nil
        resetState(.idle, error: nil)
    }

    /// Cancel every loop/timer this link owns. Safe to call repeatedly.
    private func stopTimers() {
        stopFlightRetry(nil)
        stopParamProbe(nil)
        timer?.cancel(); timer = nil
        ackTimer?.cancel(); ackTimer = nil
        watchdog?.cancel(); watchdog = nil
    }

    /// Single teardown/reset path for every disconnect source. Stops all loops
    /// and clears stale @Published state so the UI never lies after a drop.
    /// Runs on the main thread (mutates @Published vars).
    private func resetState(_ newState: State, error: String?) {
        let apply = {
            self.stopTimers()
            self.landingUntil = 0
            self.sessionAck = false
            self.authorized = false
            self.flightStatus = ""
            if let error { self.lastError = error }
            self.state = newState
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    /// Liveness watchdog: the drone streams 34-byte STAT frames ~40/s. If we go
    /// silent for `rxTimeout` while .ready, declare the link lost. Does not touch
    /// the send path. Updated lastRxUptime is set in receiveLoop on every datagram.
    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + Self.rxTimeout, repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async {
                guard self.state == .ready else { return }
                if now - self.lastRxUptime > Self.rxTimeout {
                    self.log.log(String(format: "❌ link lost — no drone data for %.1fs", now - self.lastRxUptime))
                    self.conn?.cancel(); self.conn = nil
                    self.resetState(.error, error: "link lost (drone silent)")
                }
            }
        }
        t.resume()
        watchdog = t
    }

    /// Replay DJI Fly's init/registration burst after the SYN (each packet
    /// wrapped in a fresh transport frame), then start the stick control loop.
    private func sendInitSequence() {
        let q = DispatchQueue.global(qos: .userInteractive)
        let packets = InitSequence.packets
        q.async {
            for (i, duml) in packets.enumerated() {
                self.framedSend(duml)
                usleep(9_000)  // ~9 ms/cmd → full 287-cmd init in ~2.6 s, matching DJI Fly
                if i == packets.count - 1 {
                    DispatchQueue.main.async { self.log.log("init burst sent (\(packets.count) cmds)") }
                }
            }
            self.startControlLoop()
            DispatchQueue.main.async { self.log.log("control loop started (40 Hz sticks)") }
        }
    }

    private func startControlLoop() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        t.schedule(deadline: .now(), repeating: 1.0 / Self.rateHz)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    /// Acknowledge the drone's reliable downlink window at ~40 Hz, starting
    /// immediately after the SYN (the drone needs these to open up). This is
    /// the piece that was missing — without it the drone never streams.
    private func startAckLoop() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        t.schedule(deadline: .now(), repeating: 1.0 / Self.rateHz)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.txLock.lock()
            let ackFrame = self.transport.ackFrame(cursor: self.droneCursor)
            // If the drone's ack of our uplink has stalled (lost frame), resend
            // the oldest unacked frames so it can advance past the gap.
            var resend: [[UInt8]] = []
            if self.transport.hasUnacked,
               now - self.lastAckAdvance > 0.12, now - self.lastRetransmit > 0.08 {
                resend = self.transport.retransmitBatch(max: 8)
                self.lastRetransmit = now
            }
            self.txLock.unlock()
            self.send(ackFrame)
            for f in resend { self.send(f) }
        }
        t.resume()
        ackTimer = t
    }

    // generic keepalive cycle, but DROP any frame that carries 0x51/0x13 — we
    // captured registration/subscription stream, replayed alongside the sticks.
    // (0x51/0x13 — the authority channel — is driven separately by Authority.)
    private let keepAlive = KeepAlive.packets
    @ObservationIgnored private var kaIndex = 0
    @ObservationIgnored private var tickCount = 0
    @ObservationIgnored private var authCounter: UInt8 = 0
    private let connectUptime = ProcessInfo.processInfo.systemUptime

    private func tick() {
        guard let pad else { return }
        tickCount += 1
        // live stick packet at ~20 Hz (every 2nd tick) — matches DJI Fly's rate
        // and halves uplink load so the reliable stream doesn't get overrun.
        if tickCount % 2 == 0 {
            counter += 1
            var throttle = pad.throttle
            // Manual-descent landing: the drone refuses autonomous land standalone
            // but obeys manual sticks, so "Land" just holds throttle at minimum to
            // bring it down. Pushing throttle up aborts (pilot regains control);
            // the window elapsing also ends it (then it hovers, doesn't drop).
            let now = ProcessInfo.processInfo.systemUptime
            if now < landingUntil {
                if pad.throttle > 0.25 { cancelLanding() }   // pilot override → abort
                else { throttle = -1.0 }                     // full down = descend
            } else if landingUntil != 0 {
                cancelLanding()
            }
            let pkt = Control.stickPacket(roll: pad.roll, pitch: pad.pitch,
                                          throttle: throttle, yaw: pad.yaw,
                                          seq: nextSeq(), counter: counter)
            framedSend(pkt.encode())
        }
        // assert control authority (state 04) at ~5 Hz — ALWAYS, not only once
        // granted. This actively REQUESTS authority (DJI Fly streams these too);
        // gating it on `authorized` meant we never asked for the grant we lack.
        if tickCount % 8 == 0 {
            authCounter &+= 1
            let ms = UInt32((ProcessInfo.processInfo.systemUptime - connectUptime) * 1000) & 0xFFFFFFFF
            framedSend(Authority.packet(counter: authCounter, timestampMs: ms, outerSeq: nextSeq()))
        }
        // NOTE: 0x03/0xd7 is "Flight Record Get" (per dji-firmware-tools), NOT a
        // take-control command — sending it just made the drone offer flight-log
        // files. Removed; it never granted control authority.
        // trickle the keepalive/subscription stream at ~1 Hz (post-handoff the
        // drone already streams; this just keeps the registration warm).
        if tickCount % 40 == 0 && !keepAlive.isEmpty {
            framedSend(keepAlive[kaIndex])
            kaIndex = (kaIndex + 1) % keepAlive.count
        }
    }

    /// Build the ack for a drone 0x03/0xd7 file-transfer request (announce or
    /// data chunk). The ack just echoes the chunk index — no crypto.
    private func dataTransferAck(_ req: DUML.Packet, seq: UInt16) -> DUML.Packet? {
        let p = req.payload
        guard p.count >= 3 else { return nil }
        let ackPayload: [UInt8]
        if p[1] == 0x01 {                       // file announce: 01 01 01 <name>…
            ackPayload = [0x01, 0x01, 0x00, 0x00]
        } else if p[1] == 0x04, p.count >= 7 {  // data chunk: 01 04 01 19 00 <idx16>…
            ackPayload = [0x01, 0x04, 0x00, 0x00, p[5], p[6], 0x00, 0x00]
        } else { return nil }
        return DUML.Packet(sender: 0x02, receiver: 0x03, seq: seq,
                           cmdType: 0x80, cmdSet: 0x03, cmdId: 0xd7, payload: ackPayload)
    }

    /// Reactively answer the drone's live requests (cmd_type 0x40 = needs a
    /// response). This is the half a blind replay can't do: the drone won't
    /// finish its handshake — and won't open its downlink stream or grant
    /// authority — unless the phone responds to what IT is asking, as it asks.
    private func respond(to frames: [DUML.Packet]) {
        for pkt in frames where pkt.cmdType & 0x80 == 0 {   // requests only
            // Only ack the file/param download. Acking the high-rate telemetry
            // pushes (0x00/0x99 etc.) floods the uplink — once we outrun the
            // drone's reliable window, a lost frame wedges all later commands.
            if pkt.cmdSet == 0x03 && pkt.cmdId == 0xd7,
               let ack = dataTransferAck(pkt, seq: nextSeq()) {
                framedSend(ack.encode())
            }
        }
    }

    // Flight commands (takeoff/land/force-land). The command BYTES are correct
    // (byte-identical to DJI Fly's accepted takeoff). The drone simply IGNORES a
    // flight command until it's ready to act: DJI Fly waits ~17s (gating on OSD
    // readiness it reads from the authorized type-0x02 stream), sends takeoff
    // ONCE, accepted instantly. Standalone we get NO type-0x02 stream, NO OSD
    // flyc_state, and (per flight test) NO 0x00 accept reply — we are open-loop.
    // So we RESEND the command at ~3 Hz for a bounded window; the drone acts as
    // soon as it's ready (this is why mashing takeoff eventually worked). Land /
    // force-land MUST retry the same way — two sends weren't enough to land.
    // Only one retry runs at a time; a new command (Land) cancels the previous
    // (Takeoff). If a 0x00 FC accept ever does arrive (e.g. handoff authority)
    // we stop early and report it.
    @ObservationIgnored private var flightTimer: DispatchSourceTimer?
    @ObservationIgnored private var flightDeadline: TimeInterval = 0
    @ObservationIgnored private var flightLabel = ""
    @ObservationIgnored private var landingUntil: TimeInterval = 0   // >now while manual-descent landing is active

    func sendTakeoff()   { pad?.feedback(.takeoff);  cancelLanding(); startFlightRetry(0x01, label: "TAKEOFF", window: 15, status: "Taking off… (commanding)") }
    func sendLand()      { pad?.feedback(.land);      startManualDescent("LAND", autoParam: 0x02, window: 12) }
    func sendForceLand() { pad?.feedback(.forceLand); startManualDescent("FORCE-LAND", autoParam: 0x1e, window: 15) }

    /// Land by holding the throttle stick at minimum (the drone obeys manual
    /// sticks even unauthorized; it refuses autonomous land standalone). Also
    /// fires the autonomous-land command ONCE so it still works via handoff
    /// authority. tick() does the actual throttle override; this just arms it.
    private func startManualDescent(_ label: String, autoParam: UInt8, window: TimeInterval) {
        stopFlightRetry(nil)                 // cancel any takeoff retry
        sendFlight(autoParam)                // works if authorized (handoff); ignored otherwise
        landingUntil = ProcessInfo.processInfo.systemUptime + window
        log.log("➤ \(label) — manual descent (throttle→min) up to \(Int(window))s; push throttle up to abort")
        DispatchQueue.main.async { self.flightStatus = "\(label): descending…" }
    }

    /// End the manual descent (pilot override, window elapsed, takeoff, disconnect).
    private func cancelLanding() {
        guard landingUntil != 0 else { return }
        landingUntil = 0
        DispatchQueue.main.async { self.flightStatus = "" }
    }

    /// Resend a tunneled flight command at ~3 Hz for `window` seconds (open-loop),
    /// replacing any in-flight retry. The drone executes it once it's ready.
    private func startFlightRetry(_ param: UInt8, label: String, window: TimeInterval, status: String) {
        stopFlightRetry(nil)
        flightLabel = label
        log.log("➤ \(label) — resending for \(Int(window))s (drone ignores premature commands)")
        DispatchQueue.main.async { self.flightStatus = status }
        flightDeadline = ProcessInfo.processInfo.systemUptime + window
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        t.schedule(deadline: .now(), repeating: 0.3)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if ProcessInfo.processInfo.systemUptime > self.flightDeadline {
                let done = self.flightLabel
                self.stopFlightRetry(nil)
                DispatchQueue.main.async { self.flightStatus = "\(done) commanded" }
                return
            }
            self.sendFlight(param)
        }
        t.resume()
        flightTimer = t
    }

    /// Stop the active flight-command retry (new command / accept / disconnect).
    private func stopFlightRetry(_ reason: String?) {
        guard flightTimer != nil else { return }
        flightTimer?.cancel(); flightTimer = nil
        if let reason { log.log("flight retry stopped (\(reason))") }
    }

    /// Tunnel a discrete flight command and send it once.
    private func sendFlight(_ param: UInt8) {
        let inner = Control.flightCommand(param, seq: nextSeq())
        framedSend(Control.tunnel(inner, seq: nextSeq()).encode())
    }

    // MARK: - FC parameter probe (enumerate the table live; see PARAM_PROBE.md)
    @ObservationIgnored private var probeTimer: DispatchSourceTimer?
    @ObservationIgnored private var probeIndex: UInt16 = 0
    @ObservationIgnored private var probeEOL = 0      // consecutive end-of-table replies
    @ObservationIgnored private var probeFound = 0
    private static let probeMaxIndex: UInt16 = 1500

    /// Query INFO (0x03/0xf7) for the hashes DJI Fly uses (by-index 0xf0 returned
    /// nothing on the Neo). Replies decoded in handleParamReply → names + limits.
    func probeParams() {
        stopParamProbe(nil)
        probeIndex = 0; probeEOL = 0; probeFound = 0
        log.log("➤ Param probe: info-by-hash for \(Control.probeHashes.count) known params (0x03/0xf7)…")
        DispatchQueue.main.async { self.flightStatus = "Param probe running…" }
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 0.2, repeating: 0.15)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let i = Int(self.probeIndex)
            if i >= Control.probeHashes.count {
                if i >= Control.probeHashes.count + 6 { self.stopParamProbe("done") }   // grace for late replies
                self.probeIndex &+= 1
                return
            }
            let inner = Control.paramInfoByHash(Control.probeHashes[i], seq: self.nextSeq())
            self.framedSend(Control.tunnel(inner, seq: self.nextSeq()).encode())
            self.probeIndex &+= 1
        }
        t.resume()
        probeTimer = t
    }

    private func stopParamProbe(_ reason: String?) {
        guard probeTimer != nil else { return }
        probeTimer?.cancel(); probeTimer = nil
        log.log("Param probe done — \(probeFound) params\(reason.map { " (\($0))" } ?? "")")
        DispatchQueue.main.async { if self.flightStatus.hasPrefix("Param probe") { self.flightStatus = "" } }
    }

    /// Decode a tunneled 0x03/0xf7 (or 0xf0) reply: status,type_id,size,attr,min,max,def,name.
    private func handleParamReply(_ pk: DUML.Packet) {
        guard probeIndex > 0, pk.cmdSet == 0x03, (pk.cmdId == 0xf7 || pk.cmdId == 0xf0),
              (pk.cmdType & 0x80) != 0 else { return }
        let p = pk.payload
        guard p.count >= 19, p[0] == 0 else {           // status != 0 = unknown/unsupported
            return
        }
        probeFound += 1
        let typeId = Int(p[1]) | (Int(p[2]) << 8)
        func u32(_ o: Int) -> UInt32 { UInt32(p[o]) | UInt32(p[o+1]) << 8 | UInt32(p[o+2]) << 16 | UInt32(p[o+3]) << 24 }
        func fmt(_ v: UInt32) -> String {
            if typeId == 8 { return String(format: "%g", Double(Float(bitPattern: v))) }      // float
            if (4...7).contains(typeId) { return "\(Int32(bitPattern: v))" }                   // signed
            return "\(v)"                                                                       // unsigned/bool
        }
        let name = String(decoding: Array(p[19...].prefix { $0 != 0 }), as: UTF8.self)
        log.log("param: \(name)  t\(typeId) min=\(fmt(u32(7))) max=\(fmt(u32(11))) def=\(fmt(u32(15)))")
    }

    private func send(_ bytes: [UInt8]) {
        conn?.send(content: Data(bytes), completion: .contentProcessed { [weak self] err in
            if let err { DispatchQueue.main.async { self?.lastError = "send: \(err)" } }
        })
        DispatchQueue.main.async { self.txCount += 1 }
    }

    @ObservationIgnored private var seenFromDrone = Set<UInt16>()

    private func receiveLoop() {
        conn?.receiveMessage { [weak self] data, _, _, _ in
            guard let self else { return }
            if let data {
                let bytes = [UInt8](data)
                // Track the drone's reliable downlink cursor from its 34-byte
                // type=0x01 status frames (bytes 10:12) so the ACK loop echoes it.
                if bytes.count == 34 && bytes[6] == 0x01 {
                    let cur = UInt16(bytes[10]) | (UInt16(bytes[11]) << 8)
                    let ackUs = UInt16(bytes[24]) | (UInt16(bytes[25]) << 8)  // drone's ack of our uplink
                    self.txLock.lock()
                    self.droneCursor = cur
                    if ackUs != self.droneAckOfUs {
                        self.droneAckOfUs = ackUs
                        self.lastAckAdvance = ProcessInfo.processInfo.systemUptime
                        self.transport.ack(upTo: ackUs)   // free the retransmit backlog
                    }
                    self.txLock.unlock()
                }
                // decode the datagram's DUML frames once; reused below for the
                // file-transfer ack and for logging.
                let frames = DUML.parseAll(bytes)
                // Param-probe replies (and other control DUML) ride INSIDE
                // 0x51/0x01 tunnels — recurse one level to decode them.
                if self.probeIndex > 0 {
                    for f in frames where f.cmdSet == 0x51 && f.cmdId == 0x01 {
                        for inner in DUML.parseAll(f.payload) { self.handleParamReply(inner) }
                    }
                }
                // Reactively answer whatever the drone is asking (file transfer,
                // subscription pushes, version queries) so its handshake can
                // complete — the half a fixed replay can't do.
                self.respond(to: frames)
                // detect the drone's advertised control state: 55 30 52 04 04 04
                // = authorized; 55 30 52 01 01 01 = not granted. Only change the
                // flag when we actually SEE one of these markers — most frames
                // contain neither and must NOT flip it (that caused flicker).
                var sawGranted = false, sawDenied = false
                if bytes.count > 5 {
                    for i in 0..<(bytes.count - 5) where bytes[i] == 0x55 && bytes[i+1] == 0x30 && bytes[i+2] == 0x52 {
                        if bytes[i+3] == 0x04 && bytes[i+4] == 0x04 && bytes[i+5] == 0x04 { sawGranted = true }
                        else if bytes[i+3] == 0x01 && bytes[i+4] == 0x01 && bytes[i+5] == 0x01 { sawDenied = true }
                    }
                }
                // FC reply to our flight command (0x03/0x2a, cmd_type 0x80).
                // payload[0] == 0x00 means ACCEPTED — stop hammering takeoff.
                // This frame rides in the post-STAT channel we receive even when
                // the drone never grants 04 04 04 authority.
                for f in frames where f.cmdSet == 0x03 && f.cmdId == 0x2a && (f.cmdType & 0x80) != 0 {
                    let code = f.payload.first ?? 0xFF
                    if code == 0x00 {
                        self.stopFlightRetry(nil)
                        DispatchQueue.main.async {
                            self.flightStatus = "✈️ FC accepted command"
                            self.log.log("✅ FC ACCEPTED flight command (0x03/0x2a → 00)")
                        }
                    } else {
                        DispatchQueue.main.async {
                            self.log.log(String(format: "FC replied 0x03/0x2a code=0x%02x (not ready yet, retrying)", code))
                        }
                    }
                }
                DispatchQueue.main.async {
                    self.rxCount += 1
                    self.lastRxUptime = ProcessInfo.processInfo.systemUptime  // watchdog liveness
                    if sawGranted && !self.authorized {
                        self.authorized = true
                        self.log.log("✅ CONTROL AUTHORIZED (drone state → 04)")
                    } else if sawDenied && self.authorized {
                        self.authorized = false
                        self.log.log("⚠️ authorization lost (drone state → 01)")
                    }
                    if bytes.count == 9 && !self.sessionAck {
                        self.sessionAck = true
                        self.log.log("✓ drone session ACK (\(bytes.count)B)")
                    }
                    // log each NEW (cmd_set,cmd_id) the drone sends, once
                    for f in frames {
                        let key = UInt16(f.cmdSet) << 8 | UInt16(f.cmdId)
                        if self.seenFromDrone.insert(key).inserted {
                            self.log.log(String(format: "drone→ set=0x%02x id=0x%02x (%dB)",
                                                 f.cmdSet, f.cmdId, f.payload.count))
                        }
                    }
                }
            }
            self.receiveLoop()
        }
    }
}
