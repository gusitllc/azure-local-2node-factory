#!/usr/bin/env bash
# Reusable iDRAC 9 Redfish functions for bare-metal control.
# Proven against Dell PowerEdge R640 + iDRAC 9 (Redfish 1.17).
# Source this file; set IDRAC_USER / IDRAC_PASS (+ optional IDRAC_PASS2) in the env.
#
#   source lib/redfish.sh
#   rf_get 203.0.113.2 /redfish/v1/Systems/System.Embedded.1
#   rf_vmedia_insert 203.0.113.2 "http://host/AzureLocal.iso"
#   rf_boot_once_cd  203.0.113.2
#   rf_power 203.0.113.2 ForceRestart
set -u
: "${IDRAC_USER:=root}"
: "${IDRAC_PASS:?set IDRAC_PASS in env}"
: "${IDRAC_PASS2:=}"

# auth-aware curl: try primary pass, fall back to secondary on auth error
_rf_curl() { # _rf_curl <host> <method> <path> [json-body]
  local host="$1" method="$2" path="$3" body="${4:-}"
  local url="https://${host}${path}" args=(-sk --max-time 30 -X "$method" -H "Content-Type: application/json")
  [ -n "$body" ] && args+=(-d "$body")
  local out; out=$(curl "${args[@]}" -u "${IDRAC_USER}:${IDRAC_PASS}" "$url" 2>/dev/null)
  if echo "$out" | grep -q "Unauthorized\|RedfishError.*Authentication" && [ -n "$IDRAC_PASS2" ]; then
    out=$(curl "${args[@]}" -u "${IDRAC_USER}:${IDRAC_PASS2}" "$url" 2>/dev/null)
  fi
  printf '%s' "$out"
}

rf_get()  { _rf_curl "$1" GET  "$2"; }
rf_post() { _rf_curl "$1" POST "$2" "${3:-{}}"; }
rf_patch(){ _rf_curl "$1" PATCH "$2" "$3"; }

# Power state + control
rf_power_state() { rf_get "$1" /redfish/v1/Systems/System.Embedded.1 | node -pe 'JSON.parse(require("fs").readFileSync(0)).PowerState' 2>/dev/null; }
rf_power() { # rf_power <host> <On|ForceOff|ForceRestart|GracefulShutdown>
  rf_post "$1" "/redfish/v1/Systems/System.Embedded.1/Actions/ComputerSystem.Reset" "{\"ResetType\":\"$2\"}"; }

# Virtual media: mount an ISO over the network as a virtual CD, then boot from it
rf_vmedia_insert() { # rf_vmedia_insert <host> <iso-url>
  rf_post "$1" "/redfish/v1/Managers/iDRAC.Embedded.1/VirtualMedia/CD/Actions/VirtualMedia.InsertMedia" \
    "{\"Image\":\"$2\",\"Inserted\":true,\"WriteProtected\":true}"; }
rf_vmedia_eject() { rf_post "$1" "/redfish/v1/Managers/iDRAC.Embedded.1/VirtualMedia/CD/Actions/VirtualMedia.EjectMedia" "{}"; }
rf_vmedia_status() { rf_get "$1" /redfish/v1/Managers/iDRAC.Embedded.1/VirtualMedia/CD | node -pe 'const o=JSON.parse(require("fs").readFileSync(0));o.Inserted+" "+(o.Image||"")' 2>/dev/null; }

# One-time boot to the VIRTUAL CD. PROVEN on Dell R640/iDRAC9 (2026-06): the generic Redfish
# "Cd" override does NOT select the URI-attached virtual optical device — it falls through to disk.
# The reliable Dell method is the OEM ServerBoot attribute targeting VCD-DVD. Pairs with
# rf_vmedia_insert + rf_power. Use rf_boot_once_vcd; rf_boot_once_cd is kept only as a last resort.
rf_boot_once_vcd() {
  rf_patch "$1" /redfish/v1/Managers/iDRAC.Embedded.1/Oem/Dell/DellAttributes/iDRAC.Embedded.1 \
    '{"Attributes":{"ServerBoot.1.FirstBootDevice":"VCD-DVD","ServerBoot.1.BootOnce":"Enabled"}}'; }
rf_boot_once_cd() {  # generic Redfish (non-Dell, or physical CD) — does NOT work for Dell virtual media
  rf_patch "$1" /redfish/v1/Systems/System.Embedded.1 \
    '{"Boot":{"BootSourceOverrideEnabled":"Once","BootSourceOverrideTarget":"Cd","BootSourceOverrideMode":"UEFI"}}'; }

# Set persistent boot back to Normal (disk) + clear the one-time override. Use AFTER an OS install
# completes so the node boots the freshly-applied disk instead of re-entering the installer media.
rf_boot_normal() {
  rf_patch "$1" /redfish/v1/Managers/iDRAC.Embedded.1/Oem/Dell/DellAttributes/iDRAC.Embedded.1 \
    '{"Attributes":{"ServerBoot.1.FirstBootDevice":"Normal","ServerBoot.1.BootOnce":"Disabled"}}'; }

# Capture the LIVE console screen to a PNG. HARD-WON (2026-07-01): WinPE / Windows Setup has no WinRM,
# so a stalled install is invisible to ping/WinRM polling. This screenshot is what revealed the
# interactive "It looks like you started an upgrade ... clean install?" dialog that silently stalled
# the re-image for hours. Usage: rf_screenshot <host> <out.png>
rf_screenshot() {
  # normalise MSYS /x/... -> x:/... BEFORE handing to node.exe: node treats a leading /e/ as
  # drive-relative (cwd's drive) and silently writes to e.g. E:\e\tmp\ instead of E:\tmp\.
  local _out="${2:-screenshot.png}"
  case "$_out" in /[a-zA-Z]/*) _out="${_out:1:1}:${_out:2}";; esac
  rf_post "$1" "/redfish/v1/Managers/iDRAC.Embedded.1/Oem/Dell/DellLCService/Actions/DellLCService.ExportServerScreenShot" '{"FileType":"ServerScreenShot"}' \
    | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));const b=o.ServerScreenShotFile||o.ScreenShotFile||"";if(b){require("fs").writeFileSync(process.argv[1],Buffer.from(b,"base64"));console.log("saved "+process.argv[1])}else console.log("no-image")}catch(e){console.log("err")}' "$_out"; }

# Erase ALL physical disks via iDRAC SystemErase. WIPES EVERY DRIVE — use with care.
# Needed when re-imaging a node whose Disk 0 already holds an OS: Windows Setup shows an interactive
# "clean install?" dialog (not clickable remotely — iDRAC only offers KVMIP, no Redfish keystroke)
# UNLESS the target disk is empty. Erasing to RAW makes setup run an unattended clean install with no
# prompt. Preserves iDRAC/BIOS/LC config (PDs only). Node reboots to the LC, wipes, powers off.
#
# COMPONENT CHOICE — HARD-WON (2026-07-01, R640 + HBA330 pass-through):
#   OverwritePD          (default) the ONLY erase that actually wiped these disks. PROVEN ~65 min/node
#                        for 8x drives incl. 1.2TB SAS HDDs — fast enough; do not fear it.
#   CryptographicErasePD "completes" instantly but is a NO-OP on non-ISE/SED drives behind an HBA330 —
#                        the job succeeds yet Disk 0 keeps its OS and Setup still shows the dialog.
#                        Only use where you have verified ISE/SED drives.
# Usage: rf_system_erase <host> [component]
rf_system_erase() {
  rf_post "$1" "/redfish/v1/Managers/iDRAC.Embedded.1/Oem/Dell/DellLCService/Actions/DellLCService.SystemErase" "{\"Component\":[\"${2:-OverwritePD}\"]}"; }

# Detect the SystemErase 400 "wipe already running" stale flag (see rf_erase_unstick).
# Echoes: accepted | stale-wipe | error:<msg>
rf_erase_status_of() { # rf_erase_status_of '<response-json>'
  local out="$1"
  if echo "$out" | grep -q '"Base.1.12.Success"\|SYS413'; then echo accepted
  elif echo "$out" | grep -qi 'wipe is already running'; then echo stale-wipe
  else echo "error:$(echo "$out" | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(((o.error||{})["@Message.ExtendedInfo"]||[{}])[0].Message||"unknown")}catch(e){console.log("unparseable")}' 2>/dev/null)"; fi; }

# Clear the LC job queue (JID_CLEARALL_FORCE). Needed to unstick a stale/interrupted SystemErase.
rf_job_queue_clear() {
  rf_post "$1" "/redfish/v1/Managers/iDRAC.Embedded.1/Oem/Dell/DellJobService/Actions/DellJobService.DeleteJobQueue" '{"JobID":"JID_CLEARALL_FORCE"}'; }

# Reboot the iDRAC itself (NOT the host) and wait until Redfish answers again (~2 min).
rf_idrac_reset() { # rf_idrac_reset <host> [timeout_s=600]
  local host="$1" timeout="${2:-600}" t0 code
  rf_post "$host" "/redfish/v1/Managers/iDRAC.Embedded.1/Actions/Manager.Reset" '{"ResetType":"GracefulRestart"}' >/dev/null
  sleep 30; t0=$(date +%s)
  while :; do
    code=$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' -u "${IDRAC_USER}:${IDRAC_PASS}" "https://${host}/redfish/v1/Managers/iDRAC.Embedded.1" 2>/dev/null)
    [ "$code" = "200" ] && { sleep 15; return 0; }
    [ $(( $(date +%s) - t0 )) -ge "$timeout" ] && return 1
    sleep 10
  done; }

# Unstick + (re)run a SystemErase end-to-end. HARD-WON (2026-07-01, app02): an interrupted SystemErase
# leaves a STALE "an instance of Lifecycle Controller system configuration wipe is already running"
# flag that 400-rejects EVERY new erase — while the node happily boots the old disk (no wipe running
# at all). No LC job is visible (job count 0). The fix that worked: clear job queue -> reboot the
# iDRAC (drops the stale flag) -> eject VCD (so the LC boot can't detour into the installer) ->
# re-trigger SystemErase (expect 202) -> ForceRestart into the LC. Returns 0 when the erase was accepted.
rf_erase_unstick() { # rf_erase_unstick <host> [component=OverwritePD]
  local host="$1" comp="${2:-OverwritePD}" out st
  echo "  $host: clearing job queue + rebooting iDRAC to drop the stale wipe flag"
  rf_job_queue_clear "$host" >/dev/null; sleep 5
  rf_idrac_reset "$host" || { echo "  $host: iDRAC did not come back"; return 1; }
  rf_vmedia_eject "$host" >/dev/null 2>&1 || true
  out=$(rf_system_erase "$host" "$comp"); st=$(rf_erase_status_of "$out")
  echo "  $host: re-trigger -> $st"
  [ "$st" = "accepted" ] || return 1
  rf_power "$host" ForceRestart >/dev/null 2>&1 || rf_power "$host" On >/dev/null 2>&1
  return 0; }

# Health + identity helpers (read-only)
rf_health()  { rf_get "$1" /redfish/v1/Systems/System.Embedded.1 | node -pe 'const o=JSON.parse(require("fs").readFileSync(0));(o.Status&&o.Status.HealthRollup)||"?"' 2>/dev/null; }
rf_serial()  { rf_get "$1" /redfish/v1/Systems/System.Embedded.1 | node -pe 'const o=JSON.parse(require("fs").readFileSync(0));o.SKU||o.SerialNumber||"?"' 2>/dev/null; }
rf_hostname(){ rf_get "$1" /redfish/v1/Systems/System.Embedded.1 | node -pe 'const o=JSON.parse(require("fs").readFileSync(0));o.HostName||"(none)"' 2>/dev/null; }

# Read-only detection extractors used by the preflight gates. All Redfish/JSON parsing lives HERE so
# stages/10-preflight.sh and recover/preflight.sh compose these instead of re-implementing the node -e blocks.
rf_reachable()     { rf_get "$1" /redfish/v1/ | grep -q '"RedfishVersion"' && echo yes || echo no; }
rf_bios()          { rf_get "$1" /redfish/v1/Systems/System.Embedded.1/Bios | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8")).Attributes||{};const v=o[process.argv[1]];console.log(v!==undefined&&v!==null?v:"?")}catch(e){console.log("?")}' "$2"; }
rf_sysinfo()       { rf_get "$1" /redfish/v1/Systems/System.Embedded.1 | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log([o.Model,o.MemorySummary.TotalSystemMemoryGiB+"GiB",o.ProcessorSummary.LogicalProcessorCount+"cpu"].join(" | "))}catch(e){console.log("?")}'; }
rf_storage_count() { rf_get "$1" /redfish/v1/Systems/System.Embedded.1/Storage | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log((o.Members||[]).length)}catch(e){console.log("?")}'; }
rf_idrac_time()    { rf_get "$1" /redfish/v1/Managers/iDRAC.Embedded.1 | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(o.DateTime||"?")}catch(e){console.log("?")}'; }
rf_lc_jobs_active(){ rf_get "$1" '/redfish/v1/Managers/iDRAC.Embedded.1/Oem/Dell/Jobs?$top=20' | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log((o.Members||[]).filter(m=>/Running|Scheduled|New|Failed/.test(m.JobState||"")).length)}catch(e){console.log("?")}'; }
