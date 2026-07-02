#!/usr/bin/env bash
# Stage 18 - build the per-node COMBINED bootable ISOs (OS contents + that node's autounattend.xml at root
# + the OS UEFI no-prompt boot image). Produces $WIN_ISO_DIR/combined-<NODE_NAME>.iso for each node.
#
# DESIGN: one combined ISO per node sidesteps the iDRAC single-URI-virtual-media limit (cannot attach the
# OS ISO + a separate answer-file image at once). UDF is required (install.wim ~5.7 GB > ISO9660 4 GB limit).
# Built with native Windows IMAPI2 (no ADK/oscdimg). The autounattend (build/gen-autounattend.js) selects the
# management NIC BY VENDOR DESCRIPTION (MGMT_NIC_MATCH, default "Broadcom", first/no-# port) and sets the static
# mgmt IP deterministically on that LAN NIC -- NOT by "highest LinkSpeed" (picks a same-speed storage NIC) and
# NOT via DHCP (fails per-node). SetupComplete drops node-prep.ps1 + a boot scheduled task that re-runs it every
# boot until the node is reachable (installs drivers, sets the one mgmt IP, time, WinRM) -- self-healing, no console.
#
# PREREQ: the Azure Local OS ISO is mounted (default F:\). Override via OS_ISO_MOUNT / WIN_ISO_DIR.
# Run: source config.env && ./stages/18-build-isos.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
# Windows-style repo path for node.exe/powershell.exe args. HARD-WON x2 (2026-07-01): (a) the back-ref
# in this sed was a literal 0x01 control byte, yielding ':/apps/...' (drive letter lost) so
# gen-autounattend NEVER ran via this var; (b) passing MSYS $HERE to powershell -File relies on MSYS
# auto-conversion, which breaks when a caller exports MSYS_NO_PATHCONV=1 — ALWAYS pass HEREW to Windows exes.
HEREW=$(echo "$HERE" | sed -E 's#^/([a-zA-Z])/#\1:/#')
: "${NODE1_NAME:?}" "${NODE2_NAME:?}"
SRC_MOUNT="${OS_ISO_MOUNT:-F:}"            # drive holding the mounted Azure Local OS ISO
WIN_ISO_DIR="${WIN_ISO_DIR:-E:/apps/iso}"  # Windows-style path to the ISO build/output dir
export GATEWAY DNS OS_ADMIN_PASS TIME_SERVER
export MGMT_NIC_MATCH="${MGMT_NIC_MATCH:-Broadcom}"
# Optional: bake vendor drivers into every combined ISO so a fresh node installs its mgmt-NIC driver
# offline at first boot (in-box driver may not bind to current NIC firmware). DRIVERS_DIR = a folder of
# exported vendor drivers (build/export-ref-drivers.ps1 from a working same-hw node). Empty = skip.
DRIVERS_DIR="${DRIVERS_DIR:-}"
DRVARG=(); [ -n "$DRIVERS_DIR" ] && DRVARG=(-DriversDir "$DRIVERS_DIR") && echo "  (baking drivers from $DRIVERS_DIR)"

# WIPE_DISK0_IN_PE=yes — bake a self-wiping WinPE into the ISOs: winpeshl.ini runs `diskpart clean` on
# Disk 0 BEFORE setup.exe starts. HARD-WON (2026-07-01): when Disk 0 carries an old OS / $Windows.~BT,
# setup shows an un-clickable "upgrade or clean install?" dialog that stalls a hands-off re-image; and
# iDRAC SystemErase is NOT the answer (CryptographicErasePD = silent no-op on non-ISE HBA330 drives;
# OverwritePD erases ALL drives at ~20h/HDD = days). A partition-table clean of ONLY Disk 0 is instant,
# state-agnostic, and leaves the data disks untouched (owner: "only drive C needs wiping").
# Requires wimlib-imagex (user-mode WIM edit, NO admin/DISM mount): https://wimlib.net (set WIMLIB=path).
WIPE_DISK0_IN_PE="${WIPE_DISK0_IN_PE:-}"
WIMLIB="${WIMLIB:-wimlib-imagex}"
BOOTWIMARG=()
if [ "$WIPE_DISK0_IN_PE" = "yes" ]; then
  BW="$WIN_ISO_DIR/boot-wipe0.wim"
  echo "== build self-wiping boot.wim -> $BW (diskpart clean disk 0 before setup) =="
  command -v "$WIMLIB" >/dev/null 2>&1 || { echo "wimlib-imagex not found (set WIMLIB=/path/to/wimlib-imagex.exe)"; exit 2; }
  cp "${SRC_MOUNT}/sources/boot.wim" "$BW" && chmod +w "$BW"
  # temp files MUST live on a Windows-visible path — wimlib is a Windows exe and cannot see
  # MSYS /tmp (the mktemp -d default). Reuse WIN_ISO_DIR, which is already Windows-style.
  TMPD="$WIN_ISO_DIR/_pe-wipe0"; mkdir -p "$TMPD"
  # NOTE the never-exit tail: X:\setup.exe is a STUB that spawns the real setup and returns EARLY.
  # If this script exits, winpeshl reboots WinPE MID-APPLY -> half-applied OS -> "The computer
  # restarted unexpectedly" on the next boot (hit 2026-07-01, both nodes). Setup reboots the box
  # itself when phase 1 completes, so parking forever is correct. ping, not timeout (absent in PE).
  printf '@echo off\r\nrem clean Disk 0 BEFORE setup so the un-clickable upgrade/clean-install dialog\r\nrem (old OS / $Windows.~BT on Disk 0) can never appear. Data disks untouched.\r\nwpeinit\r\necho select disk 0 > %%TEMP%%\\w0.txt\r\necho clean >> %%TEMP%%\\w0.txt\r\necho exit >> %%TEMP%%\\w0.txt\r\ndiskpart /s %%TEMP%%\\w0.txt\r\n%%SYSTEMDRIVE%%\\setup.exe\r\nrem park forever: setup owns the reboot; exiting here would reboot mid-apply\r\n:wait\r\nping -n 60 127.0.0.1 >nul\r\ngoto wait\r\n' > "$TMPD/wipe0.cmd"
  printf '[LaunchApps]\r\n%%SYSTEMDRIVE%%\\Windows\\System32\\wipe0.cmd\r\n' > "$TMPD/winpeshl.ini"
  "$WIMLIB" update "$BW" 2 >/dev/null <<EOF
add $TMPD/wipe0.cmd /Windows/System32/wipe0.cmd
add $TMPD/winpeshl.ini /Windows/System32/winpeshl.ini
EOF
  "$WIMLIB" extract "$BW" 2 /Windows/System32/winpeshl.ini --to-stdout 2>/dev/null | grep -q wipe0 \
    || { echo "boot.wim patch FAILED (winpeshl.ini not injected)"; exit 2; }
  rm -rf "$TMPD"
  echo "  boot-wipe0.wim ready (verified winpeshl.ini -> wipe0.cmd)"
  BOOTWIMARG=(-BootWim "$BW")
fi

# Derive NODES_JSON from config.env when not explicitly set — gen-autounattend's built-in default is
# doc-space (node1/node2 @198.51.100.x); without this, a fresh-shell rebuild bakes WRONG answer files.
if [ -z "${NODES_JSON:-}" ]; then
  export NODES_JSON="[{\"name\":\"$NODE1_NAME\",\"ip\":\"$NODE1_HOST_IP\"},{\"name\":\"$NODE2_NAME\",\"ip\":\"$NODE2_HOST_IP\"}]"
  echo "  (NODES_JSON derived from config.env: $NODE1_NAME=$NODE1_HOST_IP $NODE2_NAME=$NODE2_HOST_IP)"
fi
echo "== gen per-node autounattend (mgmt NIC match='$MGMT_NIC_MATCH') -> $WIN_ISO_DIR =="
node "$HEREW/build/gen-autounattend.js" "$WIN_ISO_DIR" \
  || { echo "FATAL: gen-autounattend failed — refusing to build ISOs from stale answer files"; exit 2; }

for N in "$NODE1_NAME" "$NODE2_NAME"; do
  VOL="AZL_$(printf '%s' "$N" | tr '[:lower:]' '[:upper:]')"
  OUT="$WIN_ISO_DIR/combined-$N.iso"
  echo "== build combined-$N.iso (vol $VOL) =="
  # HEREW (never $HERE): powershell.exe needs a real Windows path; MSYS auto-conversion is NOT
  # guaranteed (any caller exporting MSYS_NO_PATHCONV=1 silently kills it -> instant no-op "success").
  # -Boot from the SOURCE tree (not the F: default): SRC_MOUNT may be an extracted-ISO folder
  # (mounting ISOs needs a privilege headless sessions lack — pycdlib extraction sidesteps it).
  build_out=$(powershell -NoProfile -ExecutionPolicy Bypass -File "$HEREW/build/build-combined-iso.ps1" \
    -Src "${SRC_MOUNT}\\" \
    -Boot "${SRC_MOUNT}\\efi\\microsoft\\boot\\efisys_noprompt.bin" \
    -Unattend "$WIN_ISO_DIR/unattend-$N/autounattend.xml" \
    -OemScriptsDir "$WIN_ISO_DIR/unattend-$N/OEM" \
    -Out "$OUT" \
    -Vol "$VOL" "${DRVARG[@]}" "${BOOTWIMARG[@]}" 2>&1)
  echo "$build_out" | tail -2
  # fail-closed: the builder's last line must confirm the write, and the file must be fresh (<10 min)
  echo "$build_out" | grep -q "DONE: " || { echo "FATAL: combined-$N.iso build did not complete:"; echo "$build_out" | tail -12; exit 2; }
  age=$(( $(date +%s) - $(stat -c %Y "$OUT" 2>/dev/null || echo 0) ))
  [ "$age" -lt 600 ] || { echo "FATAL: $OUT is stale (${age}s old) — build wrote nothing"; exit 2; }
done
echo "Combined ISOs ready. NEXT: stage 20 (serve over range-capable HTTP + attach + VCD-DVD boot)."