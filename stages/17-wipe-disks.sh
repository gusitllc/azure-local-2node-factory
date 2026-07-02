#!/usr/bin/env bash
# Stage 17 - wipe existing-OS disks BEFORE imaging. REQUIRED when re-imaging nodes whose Disk 0 already
# holds an OS. HARD-WON (2026-07-01): Windows Setup shows an interactive "It looks like you started an
# upgrade ... clean install?" dialog that is UN-CLICKABLE remotely (iDRAC exposes only KVMIP, no Redfish
# keystroke) UNLESS the target disk is empty. Erasing all PDs to RAW via the iDRAC SystemErase makes
# Setup run an unattended clean install with no prompt. FRESH/factory nodes skip this.
#
# DESTRUCTIVE: wipes EVERY drive on every node. Requires ACK_WIPE=yes.
#
# ERASE_COMPONENT (env) — HARD-WON on R640 + HBA330 pass-through (2026-07-01):
#   OverwritePD (default) the ONLY erase that actually wiped these disks, and it is FAST: ~65 min/node
#               for 8x drives incl. 1.2TB SAS HDDs (measured, both nodes). Do not fear "slow overwrite".
#   CryptographicErasePD instant on ISE/SED drives — but a silent NO-OP on the non-ISE drives behind an
#               HBA330: the job "succeeds", Disk 0 keeps its OS, Setup still shows the dialog. Only use
#               where ISE/SED is verified.
#
# STALE-FLAG AUTO-RECOVERY (the app02 lesson, RE-IMAGE-LESSONS.md §7): an interrupted SystemErase leaves
# a stale "LC system configuration wipe is already running" flag that 400-rejects every new erase while
# the node just boots the old disk. This stage VERIFIES each trigger was accepted and, on the stale
# flag, auto-runs rf_erase_unstick (clear job queue -> iDRAC reboot -> re-trigger -> force LC boot).
#
# WIPE_WAIT_ONLY=yes  resume mode: skip triggering entirely, only wait for all nodes to power off.
#               Use when re-attaching to an erase that is already running (e.g. orchestrator restart).
#
# Run:  source config.env && ACK_WIPE=yes ./stages/17-wipe-disks.sh
# Then: ./stages/20-idrac-bootstrap.sh ; EXPECTED_OS_BUILD=<build> ./stages/30-os-wait.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
source "$HERE/lib/redfish.sh"
: "${NODE1_IDRAC:?}" "${NODE2_IDRAC:?}"
[ "${ACK_WIPE:-}" = "yes" ] || { echo "REFUSING: wipes every drive on every node. Set ACK_WIPE=yes."; exit 3; }
COMP="${ERASE_COMPONENT:-OverwritePD}"
TIMEOUT_MIN="${WIPE_TIMEOUT_MIN:-240}"      # measured: OverwritePD ~65 min/node on R640+HBA330
SHOT_DIR="${SHOT_DIR:-/e/tmp}"
NODES=("$NODE1_IDRAC" "$NODE2_IDRAC")

if [ "${WIPE_WAIT_ONLY:-}" != "yes" ]; then
  echo "== Stage 17: SystemErase ($COMP) all PDs on ${#NODES[@]} nodes, verify accepted, wait for finish =="
  for ip in "${NODES[@]}"; do
    # eject VCD first so the forced LC boot can't detour into the installer
    rf_vmedia_eject "$ip" >/dev/null 2>&1 || true
    out=$(rf_system_erase "$ip" "$COMP"); st=$(rf_erase_status_of "$out")
    echo "  $ip: trigger SystemErase $COMP -> $st"
    if [ "$st" = "stale-wipe" ]; then
      # the app02 case: stale flag from an interrupted erase blocks everything — auto-unstick
      rf_erase_unstick "$ip" "$COMP" || { echo "  $ip: UNSTICK FAILED — manual iDRAC attention needed"; exit 2; }
    elif [ "$st" != "accepted" ]; then
      echo "  $ip: SystemErase rejected ($st)"; exit 2
    else
      # the erase is an LC job that runs on the next boot into the Lifecycle Controller — force that
      # boot, or it just sits queued (observed: a node stuck at the Setup dialog never reboots itself).
      if [ "$(rf_power_state "$ip")" = "On" ]; then rf_power "$ip" ForceRestart >/dev/null 2>&1 || true
      else rf_power "$ip" On >/dev/null 2>&1 || true; fi
    fi
  done
  echo "  all nodes: erase accepted + booted into the LC. Waiting for ALL to power OFF (= erase done)."
else
  echo "== Stage 17 (WIPE_WAIT_ONLY): re-attaching — waiting for ALL nodes to power OFF =="
fi
echo "  (observe live:  rf_screenshot <idrac> out.png  — 'Automated Task Application / Physical Disk Erase')"
t0=$(date +%s); nexts=15
while :; do
  el=$(( ($(date +%s) - t0) / 60 ))
  offs=0; for ip in "${NODES[@]}"; do [ "$(rf_power_state "$ip")" = "Off" ] && offs=$((offs+1)); done
  echo "  [$(date +%H:%M:%S)] +${el}m  $offs/${#NODES[@]} powered off"
  if [ "$el" -ge "$nexts" ]; then i=0; for ip in "${NODES[@]}"; do i=$((i+1)); rf_screenshot "$ip" "$SHOT_DIR/wipe-node${i}-${el}m.png" >/dev/null 2>&1 || true; done; nexts=$((nexts+15)); fi
  [ "$offs" -eq "${#NODES[@]}" ] && [ "$el" -ge 5 ] && { echo "ALL OFF — erase complete. Disks are RAW; proceed to stage 20 (boot) then stage 30 (EXPECTED_OS_BUILD gate)."; exit 0; }
  [ "$el" -ge "$TIMEOUT_MIN" ] && { echo "TIMEOUT after ${TIMEOUT_MIN}m — erase may still be running; check rf_screenshot."; exit 1; }
  sleep 120
done