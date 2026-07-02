#!/usr/bin/env bash
# Stage 10 — pre-flight gate. Read-only. Fails closed if the two nodes aren't ready.
# Run: source config.env && ./stages/10-preflight.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/lib/redfish.sh"
: "${NODE1_IDRAC:?}" "${NODE2_IDRAC:?}" "${NODE1_SERIAL:?}" "${NODE2_SERIAL:?}"
fail=0; ok(){ echo "  [ok] $*"; }; bad(){ echo "  [FAIL] $*"; fail=1; }

echo "== Stage 10: pre-flight =="
# 1. distinct nodes (never deploy onto the same host twice)
[ "$NODE1_SERIAL" != "$NODE2_SERIAL" ] && ok "two distinct nodes ($NODE1_SERIAL, $NODE2_SERIAL)" || bad "NODE1_SERIAL == NODE2_SERIAL"

for v in NODE1 NODE2; do
  ip="$(eval echo \$${v}_IDRAC)"; want="$(eval echo \$${v}_SERIAL)"
  [ "$(rf_reachable "$ip")" = yes ] && ok "$v iDRAC $ip reachable" || { bad "$v iDRAC $ip unreachable"; continue; }
  got=$(rf_serial "$ip"); [ "$got" = "$want" ] && ok "$v serial matches ($got)" || bad "$v serial mismatch: iDRAC=$got spec=$want"
  h=$(rf_health "$ip");   [ "$h" = "OK" ] && ok "$v health OK" || bad "$v health=$h (not OK)"
  echo "       $v host=$(rf_hostname "$ip") power=$(rf_power_state "$ip")"
done

# 2. homogeneity (same model/RAM/CPU) — compare the two Systems (| delimiter; model name has spaces)
s1="$(rf_sysinfo "$NODE1_IDRAC")"; s2="$(rf_sysinfo "$NODE2_IDRAC")"
[ "$s1" = "$s2" ] && ok "homogeneous ($s1)" || bad "heterogeneous: [$s1] vs [$s2]"

echo "------------------------------------------------------------"
echo "REMINDERS (owner gates, not auto-checkable): storage NICs cross-cabled + link-up;"
echo "no critical data on either node (deploy WIPES them); witness reachable."
[ "$fail" = 0 ] && echo "PRE-FLIGHT PASSED" || { echo "PRE-FLIGHT FAILED"; exit 1; }
