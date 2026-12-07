import Foundation
import CoreBluetooth
import NetworkExtension
import Observation

/// Bluetooth (QuickConnect) link to the Neo — the piece that unlocks control.
///
/// Decoded from a DJI Fly BLE capture: before Wi-Fi, DJI Fly connects over BLE
/// and writes a `0x07/0x45` "register identity" DUML to the drone (app id token +
/// device name). The drone accepts (`00 01`), returns the Wi-Fi SSID/password,
/// and — crucially — only AFTER this registration does it grant control
/// authority over Wi-Fi. We previously joined Wi-Fi by hand and skipped this, so
/// the drone withheld/flaked on authority. This class replays the registration.
///
/// GATT layout (service 0xFFF0):
///   0xFFF5  write   (app → drone)  — raw DUML, no reliable-transport wrapper
///   0xFFF4  notify  (drone → app)
/// The drone has no internet on its own AP, so the registration is validated
/// locally — replaying DJI Fly's captured app-id token is accepted.
@Observable final class BLELink: NSObject {
    enum State: String { case off, scanning, connecting, discovering, registering, registered, disconnected, error }
    var state: State = .off
    var ssid = ""
    var password = ""
    var wifiJoined = false
    var lastError = ""

    static let svc = CBUUID(string: "FFF0")
    static let notifyCh = CBUUID(string: "FFF4")
    static let writeCh = CBUUID(string: "FFF5")

    // App identity captured from DJI Fly (accepted locally by the drone).
    static let appId = "23123CB6427D4D09AF91E69901D2A8B2"
    static let shortId = "23123CB6427D4D09AF9"
    static let deviceName = "iPhone"

    @ObservationIgnored private var central: CBCentralManager!
    @ObservationIgnored private var drone: CBPeripheral?
    @ObservationIgnored private var writeChar: CBCharacteristic?
    @ObservationIgnored private var seq: UInt16 = 0xc000
    @ObservationIgnored private var rxBuf: [UInt8] = []
    private let log = AppLog.shared
    @ObservationIgnored private var bleTimer: DispatchSourceTimer?
    @ObservationIgnored private var koIdx = 0
    // Ongoing command flow DJI Fly streams over BLE *during* the session
    // (receiver, cmdSet, cmdId, payload). We replay it to stay "present" on BLE.
    private let ongoing: [(UInt8, UInt8, UInt8, [UInt8])] = [
        (0x03, 0x03, 0x20, DUML.hexBytes("03805d67fe30e419fd8aa31b6a")),
        (0x03, 0x11, 0x4a, DUML.hexBytes("c029532cd6a89b24400000000000a5953f8aa31b6a")),
        (0x28, 0x00, 0x51, [0x06]),
        (0x28, 0x00, 0xb7, DUML.hexBytes("0101000c00")),
        (0xa2, 0x00, 0x01, []),
    ]

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func start() {
        lastError = ""
        guard central.state == .poweredOn else {
            log.log("BLE not ready (state \(central.state.rawValue)) — turn Bluetooth on")
            return
        }
        rxBuf.removeAll(); ssid = ""; password = ""
        state = .scanning
        log.log("BLE: scanning for the Neo…")
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    func stop() {
        bleTimer?.cancel(); bleTimer = nil
        central.stopScan()
        if let d = drone { central.cancelPeripheralConnection(d) }
        drone = nil; writeChar = nil; state = .off
    }

    /// Keep the controller "present" on BLE by streaming DJI Fly's ongoing
    /// command flow (~5 Hz, cycling the captured commands).
    private func startBleKeepAlive() {
        bleTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.3, repeating: 0.2)
        t.setEventHandler { [weak self] in
            guard let self, !self.ongoing.isEmpty, self.writeChar != nil else { return }
            let (recv, set, id, pl) = self.ongoing[self.koIdx]
            self.koIdx = (self.koIdx + 1) % self.ongoing.count
            let pkt = DUML.Packet(sender: 0x02, receiver: recv, seq: self.nextSeq(),
                                  cmdType: 0x40, cmdSet: set, cmdId: id, payload: pl)
            self.write(pkt.encode())
        }
        t.resume()
        bleTimer = t
    }

    private func nextSeq() -> UInt16 { seq &+= 1; return seq }

    private func duml(_ set: UInt8, _ id: UInt8, _ payload: [UInt8]) -> [UInt8] {
        DUML.Packet(sender: 0x02, receiver: 0x07, seq: nextSeq(),
                    cmdType: 0x40, cmdSet: set, cmdId: id, payload: payload).encode()
    }

    private func write(_ bytes: [UInt8]) {
        guard let d = drone, let c = writeChar else { return }
        d.writeValue(Data(bytes), for: c, type: .withoutResponse)
    }

    /// The registration handshake — run once notifications are enabled.
    private func register() {
        state = .registering
        log.log("BLE: registering controller identity (0x07/0x45)…")
        var p93: [UInt8] = [0x01, 0x2b, 0x23, 0x00] + Array(Self.shortId.utf8) + [0x00]
        write(duml(0x07, 0x93, p93)); p93.removeAll()
        var p45: [UInt8] = [UInt8(Self.appId.count)] + Array(Self.appId.utf8)
        p45 += [UInt8(Self.deviceName.count)] + Array(Self.deviceName.utf8)
        write(duml(0x07, 0x45, p45))
        write(duml(0x07, 0x07, []))   // ask for Wi-Fi SSID
        write(duml(0x07, 0x0e, []))   // ask for Wi-Fi password
    }

    private func handle(_ pkt: DUML.Packet) {
                log.log("BLE RX: set=\(pkt.cmdSet) id=\(pkt.cmdId) len=\(pkt.payload.count)")
               if pkt.cmdSet == 0x07 && (pkt.cmdId == 0x45 || pkt.cmdId == 0x46) {
            let hex = pkt.payload.map { String(format: "%02X", $0) }.joined(separator: " ")
            log.log("BLE registration response: \(hex)")
        }
        guard pkt.cmdSet == 0x07 else { return }
        let p = pkt.payload
        switch pkt.cmdId {
        case 0x45 where p.count >= 2 && p[1] == 0x01:
            state = .registered
            log.log("✅ BLE: registration accepted — holding BLE active + streaming")
            startBleKeepAlive()
        case 0x07 where p.count > 2:
            if let s = String(bytes: p[2...], encoding: .utf8) { ssid = s; log.log("BLE: SSID = \(s)"); joinWifiIfReady() }
        case 0x0e where p.count > 2:
            if let s = String(bytes: p[2...], encoding: .utf8) { password = s; log.log("BLE: password = \(s)"); joinWifiIfReady() }
        case 0x45:
    state = .error
    lastError = "Registration not confirmed"
    log.log("BLE: registration not confirmed")

default: break
        }
    }

    /// Once we have SSID + password from the drone, join its Wi-Fi automatically
    /// (NEHotspotConfiguration). Needs the Hotspot Configuration entitlement.
    private func joinWifiIfReady() {
        guard !ssid.isEmpty, !password.isEmpty, !wifiJoined else { return }
        let cfg = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        cfg.joinOnce = false
        NEHotspotConfigurationManager.shared.apply(cfg) { [weak self] err in
            DispatchQueue.main.async {
                guard let self else { return }
                let code = (err as NSError?)?.code
                if err == nil || code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                    self.wifiJoined = true
                    self.log.log("✅ joined drone Wi-Fi (\(self.ssid))")
                } else {
                    self.log.log("⚠️ auto-join failed: \(err!.localizedDescription) — join \(self.ssid) manually")
                }
            }
        }
    }
}

extension BLELink: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        log.log("BLE manager state: \(c.state.rawValue) (5 = on)")
        // Bluetooth turned off / radio reset — the registration is gone; stop the
        // keepalive and clear state so the UI's "Registered" dot stops lying.
        if c.state == .poweredOff || c.state == .resetting || c.state == .unauthorized {
            bleTimer?.cancel(); bleTimer = nil
            drone = nil; writeChar = nil; wifiJoined = false
            if state == .registered || state == .scanning || state == .connecting
                || state == .discovering || state == .registering {
                state = .off
                log.log("BLE: radio unavailable → state reset")
            }
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advSvcs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let name = p.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "?"
        let isNeo = advSvcs.contains(Self.svc)
            || name.uppercased().contains("NEO") || name.uppercased().contains("DJI")
        log.log("BLE saw: \(name) svcs=[\(advSvcs.map { $0.uuidString }.joined(separator: ","))] \(RSSI)dBm")
        guard isNeo, drone == nil else { return }
        central.stopScan()
        drone = p; p.delegate = self
        state = .connecting
        log.log("BLE: connecting to \(name)…")
        central.connect(p, options: nil)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        state = .discovering
        log.log("BLE: connected — discovering service FFF0…")
        p.discoverServices([Self.svc])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        state = .error; lastError = "connect failed: \(error?.localizedDescription ?? "?")"
        log.log("❌ BLE \(lastError)")
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        log.log("BLE: disconnected\(error.map { " (\($0.localizedDescription))" } ?? "")")
        // A real disconnect drops the registration — stop the keepalive and reset
        // to a clear non-registered state so the UI dot doesn't stay green.
        bleTimer?.cancel(); bleTimer = nil
        drone = nil; writeChar = nil; wifiJoined = false
        state = .disconnected   // keep ssid/password for convenience
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == Self.svc }) else {
            log.log("BLE: FFF0 service not found"); return
        }
        p.discoverCharacteristics([Self.notifyCh, Self.writeCh], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] {
            if ch.uuid == Self.writeCh { writeChar = ch }
            if ch.uuid == Self.notifyCh { p.setNotifyValue(true, for: ch) }
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        if ch.uuid == Self.notifyCh, writeChar != nil { register() }
    }

        func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        if let error = error {
            log.log("BLE RX error: \(error.localizedDescription)")
            return
        }

        guard ch.uuid == Self.notifyCh, let d = ch.value else { return }

        log.log("BLE RX: \(d.count) bytes received")

        rxBuf += [UInt8](d)
        let pkts = DUML.parseAll(rxBuf)

        log.log("BLE RX: \(pkts.count) valid packets")

        for pk in pkts {
            handle(pk)
        }

        if !pkts.isEmpty {
            rxBuf.removeAll()
        }
    }
}
