#!/usr/bin/env bash
# Stage 25 - eject-after-copy (gotcha #11): the install reboots itself after applying install.wim;
# if the virtual CD is still attached + ahead of the disk in UEFI order, the node re-boots the
# installer and stalls on "upgrade or clean install?". FIX: watch each node's ISO read activity in
# <ISO_DIR>/.serve-state.json (written by serve-iso.js); once a node has pulled most of install.wim
# (>= floor) AND reads have been quiet, EJECT its media + clear the one-time VCD boot so the install's
# own reboot lands on the disk. Runs both nodes concurrently; exits when both ejected (or hard timeout).
# Run: source config.env && IDRAC_PASS=... ./stages/25-eject-after-copy.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
source "$HERE/config.env" 2>/dev/null || true
source "$HERE/lib/redfish.sh"
ISO_DIR="${ISO_DIR:-/e/apps/iso}"
STATE="$ISO_DIR/.serve-state.json"
FLOOR_BYTES="${EJECT_FLOOR_BYTES:-5000000000}"
QUIET_SECS="${EJECT_QUIET_SECS:-45}"
LONGQUIET_SECS="${EJECT_LONGQUIET_SECS:-300}"
TIMEOUT_MIN="${EJECT_TIMEOUT_MIN:-45}"

rf_boot_normal() { rf_patch "$1" /redfish/v1/Managers/iDRAC.Embedded.1/Oem/Dell/DellAttributes/iDRAC.Embedded.1 \
  '{"Attributes":{"ServerBoot.1.FirstBootDevice":"Normal","ServerBoot.1.BootOnce":"Disabled"}}'; }

read_state() { # read_state <iso-basename>  -> "bytes lastEpochSecs"
  node -e 'try{const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")||"{}");const r=s[process.argv[2]]||{bytes:0,last:0};console.log((r.bytes||0)+" "+Math.floor((r.last||0)/1000));}catch(e){console.log("0 0");}' "$STATE" "$1"
}

monitor_node() { # monitor_node <idrac> <node-name>
  local ip="$1" name="$2" iso="combined-$2.iso" t0 now bytes last quiet elapsed seen=0
  t0=$(date +%s)
  echo "[$(date +%H:%M:%S)] monitor $name ($iso): floor=$FLOOR_BYTES quiet=${QUIET_SECS}s"
  while :; do
    now=$(date +%s)
    set -- $(read_state "$iso"); bytes="${1:-0}"; last="${2:-0}"
    [ "${bytes:-0}" -gt 0 ] 2>/dev/null && seen=1
    if [ "${last:-0}" -gt 0 ]; then quiet=$(( now - last )); else quiet=0; fi
    elapsed=$(( now - t0 ))
    if [ "$seen" = 1 ]; then
      if { [ "$bytes" -ge "$FLOOR_BYTES" ] && [ "$quiet" -ge "$QUIET_SECS" ]; } \
      || { [ "$bytes" -ge 1000000000 ] && [ "$quiet" -ge "$LONGQUIET_SECS" ]; }; then
        echo "[$(date +%H:%M:%S)] $name: copy done (bytes=$bytes quiet=${quiet}s) -> EJECT + clear VCD + ForceRestart to disk"
        rf_vmedia_eject "$ip" >/dev/null 2>&1 || true
        rf_boot_normal "$ip" >/dev/null 2>&1 || true
        # gotcha #11: the node likely already rebooted into the (now-ejected) installer and is sitting at
        # the "booted from installation media" dialog. ForceRestart so the media-free disk boots and
        # specialize/OOBE run. Harmless if it is still applying (we only get here after >=FLOOR + quiet).
        sleep 3; rf_power "$ip" ForceRestart >/dev/null 2>&1 || true
        return 0
      fi
    fi
    if [ "$elapsed" -ge $(( TIMEOUT_MIN * 60 )) ]; then
      echo "[$(date +%H:%M:%S)] $name: TIMEOUT ${TIMEOUT_MIN}m (bytes=$bytes) -> eject + ForceRestart anyway"
      rf_vmedia_eject "$ip" >/dev/null 2>&1 || true; rf_boot_normal "$ip" >/dev/null 2>&1 || true
      sleep 3; rf_power "$ip" ForceRestart >/dev/null 2>&1 || true
      return 0
    fi
    sleep 15
  done
}
monitor_node "$NODE1_IDRAC" "$NODE1_NAME" &
P1=$!
monitor_node "$NODE2_IDRAC" "$NODE2_NAME" &
P2=$!
wait $P1; wait $P2
echo "[$(date +%H:%M:%S)] both nodes: media ejected, installer reboots to disk -> specialize/OOBE/SetupComplete.cmd"
