#!/usr/bin/env bash
# Stage 15 — bring NIC/storage/BIOS/iDRAC firmware to a consistent baseline BEFORE the OS install.
# REQUIRED for Azure Local on Dell PowerEdge: switchless storage NICs need MATCHED firmware for
# RDMA/Storage Spaces Direct, and a too-old NIC firmware can stop Windows from binding the NIC driver
# at all (real incident: Broadcom NDC fw 20.08 vs 22.31 -> the 22.x driver wouldn't bind -> the node's
# OS had no management NIC; see docs hard-won lesson #13).
#
# HARD-WON LESSONS baked in here:
#  * The Dell ONLINE MASTER catalog via iDRAC InstallFromRepository routinely fails with an opaque
#    "internal error" (the master Catalog is too big for the iDRAC to parse). So we DON'T rely on it.
#  * The catalog .gz decompresses to UTF-16 — decode to UTF-8 before parsing.
#  * Flash OUT-OF-BAND via Redfish SimpleUpdate (a Dell DUP .EXE/.BIN served over HTTP) — works with
#    no OS and is what we proved in the field. The deployer downloads each DUP; the iDRAC pulls it.
#  * NIC firmware must MATCH the installed NIC driver family. Do NOT chase the newest NIC firmware on a
#    running cluster without first staging the matching newer driver, or you can lose the NIC OS-side.
#
# Run: source config.env && IDRAC_PASS=... ACK_FIRMWARE=yes ./stages/15-firmware-baseline.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/lib/redfish.sh" 2>/dev/null || true
HEREW=$(echo "$HERE" | sed -E 's#^/([a-zA-Z])/#\1:/#')   # windows path for Windows-exe args (node/powershell)
: "${NODE1_IDRAC:?}" "${NODE2_IDRAC:?}" "${IDRAC_PASS:?set IDRAC_PASS}"
NODE="${NODE:-node}"
ISO_DIR="${ISO_DIR:-/e/apps/iso}"
SYSID="${DELL_SYSTEM_ID:-0716}"   # R640=0716; set per model
CAT="$ISO_DIR/Catalog.xml"
export IDRAC_USER="${IDRAC_USER:-root}" IDRAC_PASS

echo "== Stage 15: firmware baseline (systemID $SYSID) =="

# 1) fetch + decode the Dell catalog (UTF-16 -> UTF-8) once
if [ ! -s "$CAT" ] || [ "${FW_REFRESH_CATALOG:-}" = "yes" ]; then
  echo "-- downloading Dell catalog --"
  curl -sL --max-time 180 -o "$ISO_DIR/Catalog.gz" "https://downloads.dell.com/catalog/Catalog.gz"
  "$NODE" -e 'const z=require("zlib"),fs=require("fs");fs.writeFileSync(process.argv[1],z.gunzipSync(fs.readFileSync(process.argv[2])).toString("utf16le"),"utf8");console.log("decoded "+process.argv[1])' "$CAT" "$ISO_DIR/Catalog.gz"
fi

# 2) DIFF the two nodes' full firmware inventory (catches the NIC-fw gap that breaks driver binding)
echo "-- firmware inventory diff (NODE1 vs NODE2) --"
"$NODE" "$HEREW/lib/fw-compare.js" "$NODE1_IDRAC" "$NODE2_IDRAC" || true

# 3) per-node UPDATE PLAN scoped to devices ACTUALLY PRESENT (not the 571-entry firehose)
for ip in "$NODE1_IDRAC" "$NODE2_IDRAC"; do
  echo "-- update plan for $ip --"
  "$NODE" "$HEREW/lib/fw-plan.js" "$ip" "$CAT" "$SYSID" || true
done

cat <<EOF

== APPLY (manual, deliberate) ==
The plans above list each present device's installed vs catalog version. To flash a specific DUP
out-of-band (proven path), download it on the deployer and push via SimpleUpdate:

  EXE=Network_Firmware_XXXX_WN64_<ver>.EXE
  curl -sL -o "$ISO_DIR/\$EXE" "https://downloads.dell.com/<FOLDER..>/\$EXE"
  # serve $ISO_DIR over HTTP (lib/serve-iso.js) reachable from the iDRAC subnet, then:
  ./recover/recover.sh fw-flash-nic <idrac-ip> "http://<deployer-ip>:8080/\$EXE"
  ./recover/recover.sh fw-job       <idrac-ip> <JID>      # watch staging
  ./recover/recover.sh cold-cycle   <idrac-ip>            # reboot to APPLY (or ForceRestart)

SAFE-SET guidance: update storage-NIC (Mellanox) + iDRAC for consistency; HOLD the primary NIC at a
firmware version known-good with the installed driver unless you are also staging the matching driver.
ACK_FIRMWARE=${ACK_FIRMWARE:-<unset>} (apply steps are intentionally manual — review the plan first).
EOF
