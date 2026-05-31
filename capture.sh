#!/usr/bin/env bash
#
# capture.sh — record the iPhone's traffic via rvictl into a timestamped pcap.
#
# Usage:
#   ./capture.sh <label>            # capture until you hit Ctrl-C
#   ./capture.sh <label> 200        # capture exactly 200 packets then stop
#
# <label> names the action you're isolating, e.g.:
#   ./capture.sh idle
#   ./capture.sh takeoff
#   ./capture.sh land
#   ./capture.sh yaw-left
#   ./capture.sh full-flight
#
# Capture ONE action per file with a clean before/after — that isolation is
# what makes the packets decodable later (diff "takeoff" against "idle").
#
# Needs: the iPhone plugged in over USB and "Trusted". sudo for tcpdump.

set -euo pipefail

LABEL="${1:?usage: ./capture.sh <label> [packet-count]}"
COUNT="${2:-}"
OUTDIR="$(cd "$(dirname "$0")" && pwd)/captures"
mkdir -p "$OUTDIR"

# Auto-detect the connected iPhone's UDID.
UDID="$(idevice_id -l 2>/dev/null | head -n1 || true)"
if [[ -z "$UDID" ]]; then
  echo "No iPhone detected over USB. Plug it in, unlock, tap 'Trust', and retry." >&2
  exit 1
fi
echo "iPhone UDID: $UDID"

# Fully tear down any stale mirrors first. Repeated rvictl -s calls pile up
# zombie interfaces (rvi0, rvi1, ...) that stay UP but deliver no packets;
# capturing on a stale one silently yields 0 packets. So always recycle, and
# use whatever interface rvictl actually reports this time.
for _ in 1 2 3 4 5; do rvictl -x "$UDID" >/dev/null 2>&1 || true; done

START_OUT="$(rvictl -s "$UDID" 2>&1)"
IFACE="$(echo "$START_OUT" | grep -o 'rvi[0-9]*' | head -1)"
if [[ -z "$IFACE" ]] || ! ifconfig "$IFACE" >/dev/null 2>&1; then
  echo "Mirror did not come up. rvictl said:" >&2
  echo "$START_OUT" >&2
  exit 1
fi
echo "Mirror interface: $IFACE"

# IMPORTANT: connect the iPhone to the drone's Wi-Fi BEFORE running this script.
# rvictl snapshots the device's network state at start; if the phone changes
# networks afterward the mirror goes stale and captures nothing.

TS="$(date +%Y%m%d-%H%M%S)"
OUT="$OUTDIR/${TS}_${LABEL}.pcap"

# We only care about UDP for control (DJI control link is UDP). Drop the noisy
# TCP/push/QUIC background chatter. Remove 'udp' below if you want everything.
# -s 2000 caps snaplen so we skip jumbo video frames; those break pcapng->pcap
# conversion AND aren't the control link. Control packets are well under 2000 B.
FILTER="udp"
SNAP=2000

echo "Recording UDP (snaplen $SNAP) -> $OUT"
echo "  (fly the drone now; Ctrl-C to stop)"
if [[ -n "$COUNT" ]]; then
  sudo tcpdump -i "$IFACE" -s "$SNAP" -w "$OUT" -c "$COUNT" "$FILTER"
else
  sudo tcpdump -i "$IFACE" -s "$SNAP" -w "$OUT" "$FILTER"
fi

echo
echo "Saved: $OUT"
echo "Decode it with:  python3 decode_pcap.py \"$OUT\""
