<div align="center">

<img src="ios-app/Sources/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="120" alt="Neo Control icon" />

# Neo Control

**Fly a DJI Neo from a custom iPhone app and a PS5 DualSense — no DJI SDK, no DJI Fly.**

</div>

---

## What it is

The [DJI Neo](https://www.dji.com/neo) has **no public SDK**. **Neo Control** is a
from-scratch iOS app that flies it anyway, by speaking the drone's own wire
protocol — **reverse-engineered entirely from packet captures** of the official
DJI Fly app.

You pair a **PS5 DualSense**, tap **Connect**, and fly:

- **BLE QuickConnect** → the app registers with the drone over Bluetooth, pulls
  the Wi-Fi credentials, and auto-joins the drone's Wi-Fi.
- **UDP control link** → a reliable-transport + DUML stack (all decoded here)
  carries the 20 Hz stick stream and the takeoff/land commands.
- **DualSense** → console-style flight, with a tone + controller rumble on every
  command so you know it registered.

It fully replaces DJI Fly for manual flight — **standalone, with no DJI account
and no authority grant** (see below for why that's surprising).

### What works

| | |
|---|---|
| ✅ Connect | one tap: BLE register → join Wi-Fi → open UDP link |
| ✅ Takeoff | auto-retries until the flight controller acts on it |
| ✅ Full manual control | roll / pitch / throttle / yaw via the DualSense |
| ✅ Land / force-land | manual throttle-down descent |
| ✅ Feedback | distinct phone tone + DualSense haptics per action |
| ✅ Robust link | Wi-Fi-pinned socket, retransmission, liveness watchdog, stay-awake |

### What's *not* possible (and why)

The drone gates its **telemetry/video stream** (`type-0x02`, OSD, battery,
attitude) behind **control authority**, which it decides **internally at Wi-Fi
association** from the drone's account-binding state — its very first status frame
already reads granted/denied. The authorized app proves itself with a per-session
signature backed by an **account-binding key** (set when DJI Fly activated/bound
the drone) that lives in the app's secure storage, not on the wire — so it can't
be reproduced from packet captures. The app therefore flies **open-loop** — no
on-screen video or telemetry. Crucially, that gate does **not** block flight:
takeoff and manual sticks work without it. (Autonomous maneuvers like *auto*-land
are gated, which is why landing is done by manual throttle-down instead.)

---

## How it works (the reverse-engineering)

Four layers, all decoded from packet captures of DJI Fly:

1. **Network** — UDP `192.168.2.1:9003` over the drone's Wi-Fi AP. BLE
   (GATT service `0xFFF0`) for QuickConnect registration + Wi-Fi handoff.
2. **Reliable transport** — a sequence-windowed SYN / STAT / DATA / ACK layer
   with retransmission (the drone won't stream until you ACK its window).
3. **DUML** — DJI's command framing (`0x55` SOF, CRC-8 header, CRC-16 trailer).
   A Swift codec (`DUML.swift`) and a Python one (`duml.py`) are included.
4. **Application** — stick packets (`0x01/0x0a`, 4× 11-bit channels), flight
   commands (`0x03/0x2a`, tunneled in `0x51/0x01`), the registration handshake,
   and the FC parameter interface.

Highlights of what the captures revealed:
- The exact 11-bit channel packing for the sticks (verified against per-axis
  DJI Fly captures).
- That control **authority (`04 04 04`) is not required to fly** — the long-held
  assumption that it was, turned out to be wrong.
- The FC parameter table is queryable only by hash, and the Neo's namespace
  isn't public, so a max-speed/"Sport" parameter can't be identified or set.

---

## How to use it

### Requirements

- A **DJI Neo** (first gen) and a **PS5 DualSense** controller.
- A Mac with **Xcode** + [`xcodegen`](https://github.com/yonaskolb/XcodeGen).
- An iPhone on **iOS 17+**, and a **paid Apple Developer account** (the Wi-Fi
  auto-join uses the Hotspot Configuration entitlement).
- For packet capture / analysis (optional): `libimobiledevice`, `tcpdump`, scapy.

### Build & install

Set `DEVELOPMENT_TEAM` in `ios-app/project.yml` to your Apple Team ID, then:

```sh
cd ios-app
xcodegen generate
xcodebuild -project NeoControl.xcodeproj -scheme NeoControl \
  -destination 'id=<YOUR_DEVICE_UDID>' -allowProvisioningUpdates \
  -derivedDataPath build DEVELOPMENT_TEAM=<YOUR_TEAM_ID> build
xcrun devicectl device install app --device <YOUR_DEVICE_UDID> \
  build/Build/Products/Debug-iphoneos/NeoControl.app
```

### Fly

1. Pair the DualSense in **iOS Settings → Bluetooth**.
2. Power on the drone, open Neo Control, tap **Connect** — it runs BLE register →
   joins the drone Wi-Fi (accept the OS prompt) → opens the link.
3. **Take off**, fly, **Land**.

**Controls (console-style):**

| Input | Action |
|---|---|
| **R2 / L2** | climb / descend (throttle) |
| **Left stick** | pitch (forward/back) + roll (strafe) |
| **Right stick** (X) | yaw (rotate) |
| **R1** | take off |
| **L1** | land — **L1 ×2** force-land |

Every command gives a distinct **tone (phone) + rumble (controller)**.

> ⚠️ Fly responsibly, in a safe open space, within line of sight and local law.

---

## Repo layout

```
ios-app/         the iOS app (SwiftUI · @Observable · GameController · CoreBluetooth · Network)
duml.py          Python DUML codec (capture analysis)
capture.sh       Wi-Fi capture via rvictl + tcpdump
capture-both.sh  simultaneous BLE (idevicebtlogger) + Wi-Fi capture
```

---

## Disclaimer

This is an independent **reverse-engineering / interoperability research**
project. It is **not affiliated with, authorized, or endorsed by DJI**, and is
shared for **educational purposes**. The BLE registration replays an app
identifier captured from DJI Fly (required for QuickConnect); no DJI code is
included. Use at your own risk — there is **no warranty**, and flying a drone
with experimental software can damage property or cause injury. You are
responsible for complying with all applicable drone regulations.

Thanks to [`dji-firmware-tools`](https://github.com/o-gs/dji-firmware-tools) for
DUML / parameter references.
