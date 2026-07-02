#!/usr/bin/env bash
# Stage 20 - iDRAC bootstrap: serve the PER-NODE combined ISO (OS + that node's autounattend), set a
# one-time boot to the Dell virtual CD (VCD-DVD - the generic Redfish "Cd" target does NOT work on
# Dell, gotcha #2), and power-cycle so each node boots its unattended installer.
# DESTRUCTIVE: the nodes get re-imaged. Requires ACK_WIPE=yes.
# Per-node ISO = $ISO_DIR/combined-<NODE_NAME>.iso (built by build/gen-autounattend.js + build-combined-iso.ps1).
# Run: source config.env && IDRAC_PASS=... ACK_WIPE=yes ./stages/20-idrac-bootstrap.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
source "$HERE/config.env" 2>/dev/null || true
source "$HERE/lib/redfish.sh"
: "${NODE1_IDRAC:?}" "${NODE2_IDRAC:?}" "${NODE1_NAME:?}" "${NODE2_NAME:?}"
ISO_DIR="${ISO_DIR:-/e/apps/iso}"
HTTP_PORT="${HTTP_PORT:-8080}"
DEPLOYER_IP="${DEPLOYER_IP:-203.0.113.201}"
SERVE_LOG="${SERVE_LOG:-/e/tmp/deploy-logs-2xt4fl/http-serve.log}"
[ "${ACK_WIPE:-}" = "yes" ] || { echo "REFUSING: re-images the nodes. Set ACK_WIPE=yes."; exit 3; }
mkdir -p "$(dirname "$SERVE_LOG")"

echo "== (re)start range-capable ISO server on :$HTTP_PORT serving $ISO_DIR =="
PID="$(powershell -NoProfile -Command "(Get-NetTCPConnection -LocalPort $HTTP_PORT -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1).OwningProcess" 2>/dev/null | tr -d '\r')"
if [ -n "$PID" ]; then powershell -NoProfile -Command "Stop-Process -Id $PID -Force -ErrorAction SilentlyContinue" 2>/dev/null; sleep 2; fi
rm -f "$ISO_DIR/.serve-state.json"
( cd "$HERE" && nohup node lib/serve-iso.js "$ISO_DIR" "$HTTP_PORT" >> "$SERVE_LOG" 2>&1 & )
sleep 2
curl -s -o /dev/null -w "  server check: HTTP %{http_code}\n" -r 0-1023 "http://$DEPLOYER_IP:$HTTP_PORT/combined-$NODE1_NAME.iso"

boot_node() { # boot_node <idrac> <node-name>
  local ip="$1" name="$2"
  local url="http://$DEPLOYER_IP:$HTTP_PORT/combined-$name.iso"
  echo "== node $name (iDRAC $ip) -> $url =="
  rf_vmedia_eject "$ip" >/dev/null 2>&1 || true; sleep 1
  rf_vmedia_insert "$ip" "$url" >/dev/null
  echo "  vmedia: $(rf_vmedia_status "$ip")"
  rf_boot_once_vcd "$ip" >/dev/null
  echo "  one-time boot -> VCD-DVD set"
  local pst; pst="$(rf_power_state "$ip")"
  if [ "$pst" = "On" ]; then rf_power "$ip" ForceRestart >/dev/null; else rf_power "$ip" On >/dev/null; fi
  echo "  power: was $pst -> booting installer"
}
boot_node "$NODE1_IDRAC" "$NODE1_NAME"
boot_node "$NODE2_IDRAC" "$NODE2_NAME"
echo "------------------------------------------------------------"
echo "Both nodes booting unattended installers. NEXT: stage 25 (eject-after-copy) then stage 30 (WinRM wait)."
