#!/usr/bin/env bash
#
# capture-both.sh — record BLE (iPhone HCI) + Wi-Fi (UDP/IP) in ONE run, so the
# two channels share a wall-clock timeline and can be aligned packet-for-packet.
#
# Usage:
#   ./capture-both.sh <label>
#
# Produces two files in captures/ with the SAME timestamp prefix:
#   <ts>_<label>.pklg   — Bluetooth HCI from the iPhone (idevicebtlogger, USB)
#   <ts>_<label>.pcap   — iPhone IP traffic, UNFILTERED (rvictl mirror + tcpdump)
#
# WHY two tools: BLE QuickConnect and the Wi-Fi control link are separate radios.
# We need to see, in time order, which BLE event coincides with the Wi-Fi
# authority verdict (0x51/0x13 -> 04 04 04 granted / 01 01 01 denied).
#
# Two radios with conflicting capture needs:
#  - BLE QuickConnect runs FIRST (it hands the phone the Wi-Fi creds) and is
#    captured over USB by idevicebtlogger — UNAFFECTED by anything Wi-Fi does.
#  - The Wi-Fi mirror (rvictl) snapshots the network at start; if the phone then
#    switches home->drone Wi-Fi the mirror goes stale and captures ~nothing.
# If we pre-join the drone Wi-Fi to keep the mirror stable, DJI Fly sees it's
# already connected and SKIPS BLE QuickConnect — so we lose the BLE side.
# RESOLUTION: don't pre-join, and don't make the human time anything. Capture BLE
# from t=0 (gets the full QuickConnect), and AUTO-HEAL the Wi-Fi mirror: keep
# recycling rvictl every few seconds until a fresh mirror actually sees drone
# UDP, then lock in and record continuously. A mirror started AFTER the phone is
# on the drone Wi-Fi is stable; the loop just keeps trying until it lands one.
# We may miss the first few seconds of Wi-Fi (SYN + first verdict flip — already
# have those in connect-takeoff-land.pcap); BLE QuickConnect is captured in full.
# REQUIRED ORDER (no Enter, no timing):
#   1. Power the drone on. Plug in + unlock the iPhone (Trust this computer).
#      Make sure the phone is NOT already on the drone Wi-Fi (so QuickConnect runs).
#   2. Start THIS script. BLE logging begins immediately; the Wi-Fi auto-heal
#      loop starts spinning.
#   3. Open DJI Fly / tap Register+Connect. The loop locks on within seconds of
#      the phone joining the drone Wi-Fi.
#   4. Wait for LIVE VIDEO (= authorized), do takeoff + land.
#   5. Ctrl-C to stop. Both files are flushed and saved.
#
# Needs: iPhone over USB + Trusted; the Bluetooth logging profile installed on
# the phone (it is, if PacketLogger's "New iOS Trace" has ever been used here);
# sudo for tcpdump.

set -euo pipefail

LABEL="${1:?usage: ./capture-both.sh <label>}"
OUTDIR="$(cd "$(dirname "$0")" && pwd)/captures"
mkdir -p "$OUTDIR"

UDID="$(idevice_id -l 2>/dev/null | head -n1 || true)"
if [[ -z "$UDID" ]]; then
  echo "No iPhone detected over USB. Plug it in, unlock, tap 'Trust', and retry." >&2
  exit 1
fi
echo "iPhone UDID: $UDID"

# Prime sudo up front so tcpdump never stops mid-capture to ask for a password.
echo "Priming sudo (tcpdump needs root)…"
sudo -v

TS="$(date +%Y%m%d-%H%M%S)"
PKLG="$OUTDIR/${TS}_${LABEL}.pklg"
PCAP="$OUTDIR/${TS}_${LABEL}.pcap"
SNAP=2000

BT_PID=""
TD_PID=""
IFACE=""
WATCH_PID=""
cleanup() {
  echo
  [[ -n "${WATCH_PID:-}" ]] && sudo kill "$WATCH_PID" 2>/dev/null || true
  [[ -n "${TD_PID:-}" ]] && sudo kill "$TD_PID" 2>/dev/null || true
  [[ -n "${BT_PID:-}" ]] && kill "$BT_PID" 2>/dev/null || true
  rvictl -x "$UDID" >/dev/null 2>&1 || true
  echo "Saved BLE : $PKLG"
  echo "Saved Wi-Fi: $PCAP"
}
trap cleanup EXIT INT TERM

# --- BLE leg: start immediately, capture the whole QuickConnect timeline ---
echo "Starting BLE HCI capture -> $PKLG"
idevicebtlogger -u "$UDID" "$PKLG" >/dev/null 2>&1 &
BT_PID=$!
sleep 1
if ! kill -0 "$BT_PID" 2>/dev/null; then
  echo "idevicebtlogger exited immediately. Is the Bluetooth logging profile" >&2
  echo "installed on the iPhone? (Use PacketLogger 'New iOS Trace' once to add it.)" >&2
  exit 1
fi
echo "  BLE logging is live (pid $BT_PID)."

# --- Wi-Fi leg: auto-heal loop. Recycle the mirror until a FRESH one actually
# sees the drone, then lock in and record. No human timing needed.
#
# Detection runs OFF tcpdump's live stdout (which decodes PKTAP correctly),
# never off the capture file: writing with a filter is fine, but -U on a PKTAP
# interface produces a raw-DLT file that can't be read back. The real capture
# therefore uses NO -U so it lands as readable pcapng (same recipe that produced
# the good reference captures). We detect the drone by its control port (UDP
# 9003) so a coincidental home device on 192.168.2.x can't fool us.
echo
echo ">>> IMPORTANT: be on the drone Wi-Fi BEFORE this point so nothing switches"
echo ">>> networks mid-capture (a switch is the ONE thing that makes the mirror"
echo ">>> stale). For OUR APP: get it to 'ready' (Register -> Connect) FIRST, then"
echo ">>> run this script. For DJI Fly: open it and let it connect first."

# One fresh mirror, then record IMMEDIATELY. No recycle loop: repeatedly tearing
# the mirror down/up churns, and a just-created mirror often hasn't begun
# delivering packets within a short probe — that's why detection was flaky and
# nondeterministic. The mirror only goes stale on a Wi-Fi SWITCH, so the rule is
# simply: be on the drone Wi-Fi before we start (see message above).
for _ in 1 2 3; do rvictl -x "$UDID" >/dev/null 2>&1 || true; done
START_OUT="$(rvictl -s "$UDID" 2>&1)"
IFACE="$(echo "$START_OUT" | grep -o 'rvi[0-9]*' | head -1)"
if [[ -z "$IFACE" ]] || ! ifconfig "$IFACE" >/dev/null 2>&1; then
  echo "Mirror did not come up. rvictl said:" >&2; echo "$START_OUT" >&2; exit 1
fi
echo "Mirror up on $IFACE — recording -> $PCAP  (Ctrl-C to stop BOTH captures)."

# Record everything from now (NO -U => readable pcapng).
sudo tcpdump -i "$IFACE" -s "$SNAP" -w "$PCAP" >/dev/null 2>&1 &
TD_PID=$!

# Passive notifier — does NOT gate recording. Prints once the first drone UDP-9003
# packet is mirrored, so you KNOW the link is being captured. If you DON'T see
# "drone link detected" within ~15s, the phone wasn't on the drone Wi-Fi when this
# started (or the mirror went stale on a switch): Ctrl-C and rerun with the app
# already connected.
( sudo tcpdump -i "$IFACE" -c 1 'udp port 9003' >/dev/null 2>&1 \
    && echo "✅ drone link detected (UDP 9003) — Wi-Fi capture is LIVE. Fly now." || true ) &
WATCH_PID=$!

wait "$TD_PID"
wait "$TD_PID"
