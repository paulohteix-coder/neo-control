import SwiftUI
import UIKit

struct ContentView: View {
    @State private var pad = Gamepad()
    @State private var link = DroneLink()
    @State private var net = NetInfo()
    @State private var ble = BLELink()
    @State private var logs = AppLog.shared
    // Whole-flow connecting intent: true from the Connect tap, through BLE +
    // Wi-Fi + UDP, until the link is ready (or it fails / is cancelled). Covers
    // the gaps where no single sub-state reads "busy".
    @State private var connecting = false

    var body: some View {
        ScrollView {
        VStack(spacing: 14) {
            Text("Neo Control").font(.title.bold())

            // Wi-Fi / network
            HStack {
                Image(systemName: net.onDroneNet ? "wifi" : "wifi.exclamationmark")
                    .foregroundColor(net.onDroneNet ? .green : .orange)
                Text(net.onDroneNet ? "On drone network" : "NOT on drone Wi-Fi")
                    .foregroundColor(net.onDroneNet ? .green : .orange)
                Spacer()
                Text("ip \(net.ip)").font(.caption.monospaced()).foregroundColor(.secondary)
            }

            HStack {
                Image(systemName: pad.connected ? "gamecontroller.fill" : "gamecontroller")
                    .foregroundColor(pad.connected ? .green : .secondary)
                Text(pad.connected ? "DualSense connected" : "No controller")
                    .foregroundColor(pad.connected ? .primary : .secondary)
                Spacer()
            }

            // Bluetooth status (QuickConnect). The single Connect button below runs
            // the whole flow: BLE register → fetch Wi-Fi creds → join Wi-Fi → UDP.
            GroupBox("Bluetooth") {
                HStack {
                    Circle().fill(ble.state == .registered ? .green :
                                  ble.state == .error ? .red : .gray).frame(width: 12, height: 12)
                    Text(ble.state.rawValue.capitalized).font(.caption)
                    Spacer()
                }
                if !ble.ssid.isEmpty {
                    HStack {
                        Image(systemName: ble.wifiJoined ? "wifi" : "wifi.slash")
                            .foregroundColor(ble.wifiJoined ? .green : .secondary)
                        Text("\(ble.ssid)\(ble.wifiJoined ? " (joined)" : "  /  \(ble.password)")")
                            .font(.caption2.monospaced()).foregroundColor(.secondary)
                        Spacer()
                    }
                }
                if !ble.lastError.isEmpty {
                    Text(ble.lastError).font(.caption2).foregroundColor(.red).lineLimit(2)
                }
            }

            GroupBox("Link") {
                HStack {
                    Circle().fill(color(for: link.state)).frame(width: 12, height: 12)
                    Text(link.state.rawValue.capitalized)
                    Spacer()
                    Text("tx \(link.txCount)  rx \(link.rxCount)").font(.caption).monospacedDigit()
                }
                HStack {
                    Image(systemName: link.sessionAck ? "checkmark.seal.fill" : "seal")
                        .foregroundColor(link.sessionAck ? .green : .secondary)
                    Text(link.sessionAck ? "Session" : "No session").font(.caption)
                    Spacer()
                }
                if !link.flightStatus.isEmpty {
                    Text(link.flightStatus).font(.caption).foregroundColor(.blue)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !link.lastError.isEmpty {
                    Text(link.lastError).font(.caption2).foregroundColor(.red).lineLimit(2)
                }
            }

            GroupBox("Sticks") {
                axisRow("Roll", pad.roll); axisRow("Pitch", pad.pitch)
                axisRow("Throttle", pad.throttle); axisRow("Yaw", pad.yaw)
            }

            VStack(spacing: 10) {
                // connect / disconnect — full width. One Connect runs the whole
                // flow: BLE register → Wi-Fi join (OS prompt) → UDP connect.
                if link.state == .ready {
                    Button(role: .destructive) { connecting = false; link.disconnect() } label: {
                        Text("Disconnect").frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered)
                } else if connecting {
                    Button { connecting = false; link.disconnect(); ble.stop() } label: {
                        Text("Connecting…").frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered)
                } else {
                    Button { connectAll() } label: {
                        Text("Connect").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                }

                // take off — full width, primary action
                Button { link.sendTakeoff() } label: {
                    Label("Take off", systemImage: "arrow.up.circle.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(.green)
                .disabled(link.state != .ready || !link.sessionAck)

                // land / force land — side by side
                HStack(spacing: 10) {
                    Button { link.sendLand() } label: {
                        Text("Land").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).tint(.orange)
                    Button { link.sendForceLand() } label: {
                        Text("Force land").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).tint(.red)
                }
               .disabled(link.state != .ready || !link.sessionAck)

                // Debug: enumerate the FC parameter table (see PARAM_PROBE.md).
                Button { link.probeParams() } label: {
                    Text("Probe params").frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).disabled(link.state != .ready || !link.sessionAck)
            }
            .controlSize(.large)

            // Log panel
            GroupBox {
                HStack {
                    Text("Log").font(.caption.bold())
                    Spacer()
                    Button("Clear") { logs.clear() }.font(.caption)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(logs.lines.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 10, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.frame(maxHeight: 220)
            }
        }
        .padding()
        .onChange(of: pad.takeoffPressed) {
    if $0 && link.state == .ready && link.sessionAck {
        link.sendTakeoff()
    }
}
        .onChange(of: pad.landTrigger) { _ in if link.state == .ready { link.sendLand() } }
        .onChange(of: pad.forceLandTrigger) { _ in if link.state == .ready { link.sendForceLand() } }
        // Auto-chain: once BLE has joined the drone Wi-Fi, open the UDP link.
        .onChange(of: ble.wifiJoined) { _ in
    connectIfReady()
}
.onChange(of: net.onDroneNet) { _ in
    connectIfReady()
}
.onChange(of: ble.state) { _ in
    connectIfReady()
}
        // The connect flow is over once the link is ready, idle, or errored…
        .onChange(of: link.state) {
            if $0 == .ready || $0 == .idle || $0 == .error { connecting = false }
            updateIdleTimer()
        }
        // …or if BLE itself failed.
        .onChange(of: ble.state) { if $0 == .error { connecting = false }; updateIdleTimer() }
        // Keep the screen awake while connecting/connected — if the phone sleeps,
        // iOS suspends the app and the link drops mid-flight.
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }

    /// One-tap flow like DJI Fly: mark connecting for the WHOLE flow, then if we
    /// already have Wi-Fi connect; otherwise run BLE (register → creds → join
    /// Wi-Fi), which auto-connects above. `connecting` stays true across BLE +
    /// Wi-Fi + UDP until link.state hits ready/idle/error (or BLE errors).
    private func connectAll() {
    connecting = true
    updateIdleTimer()

    if ble.state == .registered && net.onDroneNet {
        connectIfReady()
    } else {
        ble.start()
    }
}

private func connectIfReady() {
    guard connecting,
          ble.state == .registered,
          net.onDroneNet,
          link.state == .idle else { return }

    link.connect(pad: pad)
}
    }

    /// Disable auto-lock while connecting or while the link is up.
    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = connecting || link.state == .ready
    }

    private func axisRow(_ name: String, _ v: Double) -> some View {
        HStack {
            Text(name).frame(width: 70, alignment: .leading).font(.caption)
            ProgressView(value: (v + 1) / 2).progressViewStyle(.linear)
            Text(String(format: "%+.2f", v)).font(.caption2.monospaced()).frame(width: 46)
        }
    }

    private func color(for s: DroneLink.State) -> Color {
        switch s {
        case .ready: return .green
        case .connecting, .waiting: return .yellow
        case .error: return .red
        case .idle: return .gray
        }
    }
}
