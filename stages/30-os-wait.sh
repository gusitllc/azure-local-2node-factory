#!/usr/bin/env bash
# Stage 30 - OS wait: poll ping + WinRM (5985) on each node's host IP until both are up. Success =
# SetupComplete.cmd ran at end of setup (static IP + Enable-PSRemoting -SkipNetworkProfileCheck +
# firewall, no logon needed - gotcha #10). Exits 0 when both reachable, 1 on timeout.
# Run: source config.env && ./stages/30-os-wait.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
: "${NODE1_HOST_IP:?}" "${NODE2_HOST_IP:?}"
TIMEOUT_MIN="${OS_WAIT_TIMEOUT_MIN:-30}"
# EXPECTED_OS_BUILD (e.g. 26100.32230): if set, a node counts as "up" only when its ACTUAL OS build
# matches — not merely WinRM-reachable. HARD-WON (2026-07-01): a re-image can FALSE-PASS here because the
# OLD OS (never wiped) answers WinRM. Gating on the fresh build is the reliable done-signal.
EXPECTED_OS_BUILD="${EXPECTED_OS_BUILD:-}"
t0=$(date +%s)
winrm_up() { powershell -NoProfile -Command "(Test-NetConnection -ComputerName $1 -Port 5985 -WarningAction SilentlyContinue -InformationLevel Quiet)" 2>/dev/null | tr -d '\r' | grep -qi true; }
ping_up()  { ping -n 1 -w 1500 "$1" >/dev/null 2>&1; }
# build_ok <ip>: true if EXPECTED_OS_BUILD unset (or OS_ADMIN_PASS missing), else only if the node's
# CurrentBuild.UBR equals EXPECTED_OS_BUILD (proves a fresh install, not the pre-existing OS).
build_ok() {
  [ -z "$EXPECTED_OS_BUILD" ] && return 0
  [ -z "${OS_ADMIN_PASS:-}" ] && return 0
  local b; b=$(OSPW="$OS_ADMIN_PASS" powershell -NoProfile -Command '
    $p=ConvertTo-SecureString $env:OSPW -AsPlainText -Force
    $c=New-Object System.Management.Automation.PSCredential("Administrator",$p)
    try{ Invoke-Command -ComputerName '"$1"' -Credential $c -Authentication Negotiate -ScriptBlock { $v=Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"; "$($v.CurrentBuildNumber).$($v.UBR)" } -ErrorAction Stop }catch{ "DOWN" }' 2>/dev/null | tr -d '\r' | tail -1)
  [ "$b" = "$EXPECTED_OS_BUILD" ]
}
echo "[$(date +%H:%M:%S)] waiting for $NODE1_NAME=$NODE1_HOST_IP + $NODE2_NAME=$NODE2_HOST_IP (timeout ${TIMEOUT_MIN}m)"
while :; do
  s1p=$(ping_up "$NODE1_HOST_IP" && echo P || echo -); s1w=$(winrm_up "$NODE1_HOST_IP" && echo W || echo -)
  s2p=$(ping_up "$NODE2_HOST_IP" && echo P || echo -); s2w=$(winrm_up "$NODE2_HOST_IP" && echo W || echo -)
  echo "[$(date +%H:%M:%S)] $NODE1_NAME $s1p$s1w  |  $NODE2_NAME $s2p$s2w"
  if [ "$s1w" = W ] && [ "$s2w" = W ] && build_ok "$NODE1_HOST_IP" && build_ok "$NODE2_HOST_IP"; then
    echo "BOTH NODES UP (WinRM)${EXPECTED_OS_BUILD:+ + on build $EXPECTED_OS_BUILD}"; exit 0; fi
  [ $(( $(date +%s) - t0 )) -ge $(( TIMEOUT_MIN*60 )) ] && { echo "TIMEOUT after ${TIMEOUT_MIN}m"; exit 1; }
  sleep 20
done
