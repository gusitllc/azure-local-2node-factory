#!/usr/bin/env bash
# ============================================================================
# recover.sh - Azure Local deployer RECOVERY TOOLKIT
# One invokable subcommand per failure scenario encountered + resolved during
# real bare-metal deploys. Run a script easy, OR an agent invokes the matching
# subcommand when it detects the symptom (see docs/END-TO-END.md scenario table).
#
#   source config.env && IDRAC_PASS=... OS_ADMIN_PASS=... ./recover/recover.sh <cmd> [args]
#
# Requires per command: IDRAC_PASS(+IDRAC_PASS2) for iDRAC/Redfish; OS_ADMIN_PASS for WinRM;
# `az login` for arc-clean / kv-grant. MSYS_NO_PATHCONV=1 is set for az scope paths.
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
HEREW=$(echo "$HERE" | sed -E 's#^/([a-zA-Z])/#\1:/#')   # windows path for Windows-exe args (node/powershell)
source "$HERE/config.env" 2>/dev/null || true
source "$HERE/lib/redfish.sh" 2>/dev/null || true
AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"
export MSYS_NO_PATHCONV=1
OSP="${OS_ADMIN_PASS:-}"   # WinRM subcommands require it; supply via env, never hardcode
TMP="${TMP:-/e/tmp}"

winrm_test(){ powershell -NoProfile -Command "(Test-NetConnection -ComputerName $1 -Port 5985 -WarningAction SilentlyContinue -InformationLevel Quiet)" 2>/dev/null | tr -d '\r'; }
ping1(){ ping -n 1 -w 1200 "$1" >/dev/null 2>&1 && echo UP || echo down; }

cmd="${1:-help}"; shift 2>/dev/null || true
case "$cmd" in

  diagnose)  # <idrac-ip>  -- WHY is a node unreachable? power + boot log + NIC link + console screenshot
    ip="${1:?usage: diagnose <idrac-ip>}"
    echo "== diagnose $ip =="
    echo "power=$(rf_power_state "$ip")"
    echo "-- NIC link (physical) --"
    for nic in NIC.Integrated.1-1-1 NIC.Integrated.1-2-1 NIC.Slot.1-1-1 NIC.Slot.1-2-1; do
      rf_get "$ip" "/redfish/v1/Systems/System.Embedded.1/EthernetInterfaces/$nic" | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(process.argv[1].padEnd(22),(o.MACAddress||"?"),"link="+(o.LinkStatus||"?"));}catch(e){}' "$nic"
    done
    echo "-- recent Lifecycle Controller events (did the OS boot? loop?) --"
    rf_get "$ip" "/redfish/v1/Managers/iDRAC.Embedded.1/LogServices/Lclog/Entries?\$top=8" | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));(o.Members||[]).slice(-6).forEach(m=>console.log((m.Created||"")+" "+(m.Message||"").slice(0,64)));}catch(e){}'
    out=$(rf_post "$ip" "/redfish/v1/Dell/Managers/iDRAC.Embedded.1/DellLCService/Actions/DellLCService.ExportServerScreenShot" '{"FileType":"ServerScreenShot"}')
    echo "$out" | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));require("fs").writeFileSync(process.argv[1],Buffer.from(o.ServerScreenShotFile||"","base64"));console.log("-- screenshot: "+process.argv[1]+" ("+(o.ServerScreenShotFile||"").length+" b64; ~8.6k=black/idle, ~25-40k=a dialog/login) --");}catch(e){console.log("screenshot fail")}' "$TMP/diag-${ip##*.}.png"
    ;;

  unstick)   # <idrac-ip>  -- GOTCHA #11: node re-booted the installer + sits at "upgrade or clean install?"
    ip="${1:?usage: unstick <idrac-ip>}"
    echo "== unstick $ip: eject media + clear VCD one-time boot + force-restart to disk =="
    rf_vmedia_eject "$ip" >/dev/null 2>&1
    rf_patch "$ip" /redfish/v1/Managers/iDRAC.Embedded.1/Oem/Dell/DellAttributes/iDRAC.Embedded.1 '{"Attributes":{"ServerBoot.1.FirstBootDevice":"Normal","ServerBoot.1.BootOnce":"Disabled"}}' >/dev/null 2>&1
    sleep 3; rf_power "$ip" ForceRestart >/dev/null 2>&1
    echo "done -> boots installed disk; specialize/SetupComplete run."
    ;;

  cold-cycle) # <idrac-ip>  -- full hardware/NIC re-init (warm ForceRestart does NOT reinit NIC firmware state)
    ip="${1:?usage: cold-cycle <idrac-ip>}"
    echo "== cold-cycle $ip (ForceOff -> 20s -> On) =="
    rf_power "$ip" ForceOff >/dev/null 2>&1; sleep 20; rf_power "$ip" On >/dev/null 2>&1
    echo "done."
    ;;

  find-mac)  # <mac-substring>  -- node came up on DHCP at an unknown IP: locate it (ping-sweep + ARP match)
    mac="${1:?usage: find-mac <mac-substr, e.g. 00-0a-f7-d1-8d-b0>}"
    echo "== ping-sweep 198.51.100.0/24 + ARP match for $mac =="
    for h in $(seq 1 254); do ping -n 1 -w 120 198.51.100.$h >/dev/null 2>&1 & done; wait
    arp -a 2>/dev/null | tr 'A-F' 'a-f' | grep -i "$(echo "$mac"|tr 'A-F' 'a-f')" || echo "  not found (node on APIPA / NIC down in OS / no DHCP)"
    ;;

  set-static) # <current-ip> <static-ip> [nic-match]  -- set static mgmt IP on the LAN NIC over WinRM
    cur="${1:?usage: set-static <current-ip> <static-ip> [nic-desc-match]}"; new="${2:?need static-ip}"; nic="${3:-Broadcom}"
    echo "== set static $new on $cur's '$nic' LAN NIC (via WinRM) =="
    cat > "$TMP/_setstatic.ps1" <<PS
\$c=New-Object System.Management.Automation.PSCredential('Administrator',(ConvertTo-SecureString '$OSP' -AsPlainText -Force))
Invoke-Command -ComputerName $cur -Credential \$c -Authentication Negotiate -ScriptBlock {
  \$a=Get-NetIPAddress -AddressFamily IPv4 | ? {\$_.IPAddress -eq '$cur'}; \$ix=\$a.InterfaceIndex
  if(-not \$ix){ \$n=Get-NetAdapter -Physical | ? {\$_.Status -eq 'Up' -and \$_.InterfaceDescription -match '$nic'} | sort ifIndex | select -First 1; \$ix=\$n.ifIndex }
  Set-NetIPInterface -InterfaceIndex \$ix -Dhcp Disabled -EA SilentlyContinue
  Get-NetIPAddress -InterfaceIndex \$ix -AddressFamily IPv4 -EA SilentlyContinue | Remove-NetIPAddress -Confirm:\$false -EA SilentlyContinue
  Get-NetRoute -InterfaceIndex \$ix -DestinationPrefix '0.0.0.0/0' -EA SilentlyContinue | Remove-NetRoute -Confirm:\$false -EA SilentlyContinue
  New-NetIPAddress -InterfaceIndex \$ix -IPAddress '$new' -PrefixLength 24 -DefaultGateway ${GATEWAY:-198.51.100.99} -EA SilentlyContinue | Out-Null
  Set-DnsClientServerAddress -InterfaceIndex \$ix -ServerAddresses ${DNS:-198.51.100.253,198.51.100.254}
  'set '+'$new'+' on ifIndex '+\$ix
}
PS
    powershell -NoProfile -ExecutionPolicy Bypass -File "$TMP/_setstatic.ps1" 2>&1 | tr -d '\r'
    sleep 6; echo "verify $new: ping=$(ping1 $new) winrm=$(winrm_test $new)"
    ;;

  iso-server) # [iso-dir] [port]  -- restart range server with FRESH byte counters (stale state -> premature eject)
    dir="${1:-/e/apps/iso}"; port="${2:-8080}"
    echo "== restart serve-iso on :$port (fresh .serve-state.json) =="
    PID=$(powershell -NoProfile -Command "(Get-NetTCPConnection -LocalPort $port -State Listen -EA SilentlyContinue|Select -First 1).OwningProcess" 2>/dev/null|tr -d '\r')
    [ -n "$PID" ] && powershell -NoProfile -Command "Stop-Process -Id $PID -Force -EA SilentlyContinue" 2>/dev/null
    sleep 2; rm -f "$dir/.serve-state.json"
    ( cd "$HERE" && nohup node lib/serve-iso.js "$dir" "$port" >> "$TMP/deploy-logs-2xt4fl/http-serve.log" 2>&1 & ); sleep 2
    curl -s -o /dev/null -w "  server check HTTP %{http_code}\n" -r 0-1023 "http://${DEPLOYER_IP:-203.0.113.201}:$port/$(ls "$dir"/combined-*.iso 2>/dev/null | head -1 | xargs -n1 basename)"
    ;;

  arc-clean) # <node-name> <rg>  -- delete STALE Arc machine resource so a re-imaged node re-onboards cleanly
    n="${1:?usage: arc-clean <node-name> <rg>}"; rg="${2:?need rg}"
    echo "== delete stale Arc resource $n in $rg (re-imaged node has a new identity) =="
    "$AZ" connectedmachine delete --name "$n" -g "$rg" --yes 2>&1 | tail -2
    ;;

  kv-grant)  # <kv> <rg>  -- KV created in RBAC mode -> secret set 'Forbidden'. Switch to access-policy + grant.
    kv="${1:?usage: kv-grant <keyvault> <rg>}"; rg="${2:?need rg}"
    oid=$("$AZ" ad signed-in-user show --query id -o tsv 2>/dev/null)
    echo "== $kv -> access-policy mode + grant secret get/list/set to $oid =="
    "$AZ" keyvault update --name "$kv" -g "$rg" --enable-rbac-authorization false -o none 2>&1 | tail -1
    "$AZ" keyvault set-policy --name "$kv" --object-id "$oid" --secret-permissions get list set delete -o none 2>&1 | tail -1
    echo "done."
    ;;

  drivers)   # <ref-arc-machine> <ref-rg> <target-ip,...>  -- vendor NIC+chipset drivers via Arc Run Command
    echo "Vendor driver inject (Net+System) is implemented in stages/35-drivers.sh + lib/install-vendor-drivers.ps1."
    echo "KEY: inject via Azure Arc Run Command (SYSTEM) on a SAME-HARDWARE reference node, NOT WinRM --"
    echo "the NIC driver reload drops WinRM mid-install and BRICKS the node. See docs/END-TO-END.md (gotcha #14)."
    ;;

  fw-compare) # <idracA> <idracB>  -- diff FULL firmware inventory of two nodes (finds NIC-fw gaps that block driver binding)
    a="${1:?usage: fw-compare <idracA-ip> <idracB-ip>}"; b="${2:?need idracB-ip}"
    echo "== firmware inventory diff $a vs $b =="
    IDRAC_USER="${IDRAC_USER:-root}" IDRAC_PASS="${IDRAC_PASS:?set IDRAC_PASS}" node "$HEREW/lib/fw-compare.js" "$a" "$b"
    ;;

  fw-flash-nic) # <idrac-ip> <dup-url>  -- flash a single Dell firmware DUP out-of-band via Redfish SimpleUpdate (no OS).
    ip="${1:?usage: fw-flash-nic <idrac-ip> <http-url-to-Dell-DUP.EXE>}"; url="${2:?need DUP url served over HTTP reachable from the iDRAC}"
    echo "== SimpleUpdate $ip <- $url (LC stages; applies on next reboot) =="
    loc=$(curl -sk -u "root:${IDRAC_PASS:?set IDRAC_PASS}" -X POST -H "Content-Type: application/json" \
      -d "{\"ImageURI\":\"$url\",\"TransferProtocol\":\"HTTP\"}" \
      "https://$ip/redfish/v1/UpdateService/Actions/UpdateService.SimpleUpdate" -D - -o /dev/null 2>&1 | grep -i location: | grep -oiE 'JID_[0-9]+')
    echo "  job=$loc  -> watch: recover.sh fw-job $ip $loc ; then reboot to apply (recover.sh cold-cycle $ip or ForceRestart)"
    ;;

  fw-update-all) # <idrac-ip> [apply]  -- update ALL device firmware from the Dell online catalog (InstallFromRepository).
    ip="${1:?usage: fw-update-all <idrac-ip> [apply]}"; apply="${2:-False}"   # 'apply' or 'True' = ApplyUpdate+reboot; default = list only
    av="False"; rb="false"; [ "$apply" = "apply" -o "$apply" = "True" ] && { av="True"; rb="true"; }
    echo "== InstallFromRepository $ip from downloads.dell.com (ApplyUpdate=$av RebootNeeded=$rb) =="
    loc=$(curl -sk -u "root:${IDRAC_PASS:?set IDRAC_PASS}" -X POST -H "Content-Type: application/json" \
      -d "{\"ShareType\":\"HTTPS\",\"IPAddress\":\"downloads.dell.com\",\"ShareName\":\"catalog\",\"CatalogFile\":\"Catalog.gz\",\"ApplyUpdate\":\"$av\",\"RebootNeeded\":$rb}" \
      "https://$ip/redfish/v1/Dell/Systems/System.Embedded.1/DellSoftwareInstallationService/Actions/DellSoftwareInstallationService.InstallFromRepository" \
      -D - -o /dev/null 2>&1 | grep -i location: | grep -oiE 'JID_[0-9]+')
    echo "  job=$loc  -> watch: recover.sh fw-job $ip $loc"
    [ "$av" = "False" ] && echo "  (list-only; re-run with 'apply' to install + reboot)"
    ;;

  fw-job) # <idrac-ip> <JID>  -- poll a firmware/LC job to terminal state
    ip="${1:?usage: fw-job <idrac-ip> <JID>}"; jid="${2:?need JID}"
    for i in $(seq 1 80); do
      s=$(curl -sk -u "root:${IDRAC_PASS:?set IDRAC_PASS}" "https://$ip/redfish/v1/Managers/iDRAC.Embedded.1/Jobs/$jid" | node -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log((o.JobState||"?")+"|"+(o.PercentComplete!=null?o.PercentComplete:"?")+"|"+((o.Message)||(o.Messages&&o.Messages.slice(-1)[0]&&o.Messages.slice(-1)[0].Message)||""));}catch(e){console.log("err")}')
      echo "  [$i] $s"
      echo "$s" | grep -qiE "Completed|Failed|RebootFailed" && break
      sleep 20
    done
    ;;

  net-enforce) # <node-ip> <mgmt-ip> [nic]  -- one mgmt IP, DHCP+IPv6 OFF on all adapters, single default route (WinRM)
    ni="${1:?usage: net-enforce <node-ip> <mgmt-ip> [nic-match]}"; mi="${2:?need mgmt-ip}"; nm="${3:-${MGMT_NIC_MATCH:-Broadcom}}"
    echo "== enforce single mgmt IP $mi on $ni (DHCP/IPv6 off all) =="
    powershell -NoProfile -ExecutionPolicy Bypass -File "$HEREW/build/enforce-onenic.ps1" -Target "$ni" -MgmtIp "$mi" -Pass "${OSP:?set OS_ADMIN_PASS}" -Gw "${GATEWAY:-198.51.100.99}" -Dns "${DNS:-198.51.100.253,198.51.100.254}" -NicMatch "$nm" 2>&1 | tr -d '\r' | grep -viE '^\s*$'
    ;;

  arc-onboard) # <node-ip>  -- clean Arc onboarding via Az.StackHCI (mints SP ARM token from config). FRESH node only.
    ni="${1:?usage: arc-onboard <node-ip>}"
    : "${ARC_SP_APPID:?}" "${ARC_SP_SECRET:?}" "${ARC_TENANT:?}" "${AZ_SUBSCRIPTION:?}" "${RESOURCE_GROUP:?}"
    echo "== mint SP ARM token + Invoke-AzStackHciArcInitialization on $ni =="
    curl -s -X POST "https://login.microsoftonline.com/$ARC_TENANT/oauth2/token" -d "grant_type=client_credentials&client_id=$ARC_SP_APPID&client_secret=$ARC_SP_SECRET&resource=https://management.azure.com/" \
      | node -e 'const o=JSON.parse(require("fs").readFileSync(0,"utf8"));require("fs").writeFileSync(process.argv[1],o.access_token||"")' "$TMP/_arm.tok"
    powershell -NoProfile -ExecutionPolicy Bypass -File "$HEREW/build/onboard-node.ps1" -Target "$ni" -Pass "${OSP:?set OS_ADMIN_PASS}" -TokenFile "$TMP/_arm.tok" -Sub "$AZ_SUBSCRIPTION" -RG "$RESOURCE_GROUP" -Tenant "$ARC_TENANT" -Region "${LOCATION:-eastus}" -AppId "$ARC_SP_APPID" 2>&1 | tr -d '\r' | grep -iE "ArcConfiguration|ArcRegistration|ArcExtensionInstall|Succeeded|Failed|Agent Status|NotStarted|error|exception|not .*(loaded|found)|denied|unauthorized" | tail -14
    echo "NOTE: if ArcConfiguration stays NotStarted (corrupt bootstrap), this node needs a RE-IMAGE, not a re-run (lesson #17)."
    ;;

  ref-drivers) # <ref-node-ip>  -- export vendor drivers from a working same-hw reference node -> build drivers.iso
    rn="${1:?usage: ref-drivers <reference-node-ip>}"; dir="${ISO_DIR:-/e/apps/iso}"
    echo "== export drivers from $rn + build $dir/drivers.iso =="
    powershell -NoProfile -ExecutionPolicy Bypass -File "$HEREW/build/export-ref-drivers.ps1" -RefNode "$rn" -Pass "${OSP:?set OS_ADMIN_PASS}" -LocalOut "$WIN_ISO_DIR/refdrv" 2>&1 | tr -d '\r' | tail -2
    powershell -NoProfile -ExecutionPolicy Bypass -File "$HEREW/build/make-data-iso.ps1" -Src "$WIN_ISO_DIR/refdrv" -Out "$WIN_ISO_DIR/drivers.iso" -Label DRIVERS 2>&1 | tr -d '\r' | tail -1
    ;;

  stage-drivers) # <idrac-ip> [iso-url]  -- mount drivers.iso to a node via iDRAC vmedia (then pnputil at console / Arc Run Command)
    ip="${1:?usage: stage-drivers <idrac-ip> [iso-url]}"; url="${2:-http://${DEPLOYER_IP:-203.0.113.201}:${HTTP_SERVE_PORT:-8080}/drivers.iso}"
    echo "== mount $url to $ip CD =="
    curl -sk -u "root:${IDRAC_PASS:?set IDRAC_PASS}" -X POST -H "Content-Type: application/json" -d '{}' "https://$ip/redfish/v1/Managers/iDRAC.Embedded.1/VirtualMedia/CD/Actions/VirtualMedia.EjectMedia" >/dev/null 2>&1; sleep 3
    curl -sk -u "root:$IDRAC_PASS" -X POST -H "Content-Type: application/json" -d "{\"Image\":\"$url\",\"Inserted\":true,\"WriteProtected\":true}" "https://$ip/redfish/v1/Managers/iDRAC.Embedded.1/VirtualMedia/CD/Actions/VirtualMedia.InsertMedia" -o /dev/null -w "  insert HTTP %{http_code}\n"
    echo "  at the node console (or via Arc Run Command): pnputil /add-driver D:\\*.inf /subdirs /install"
    ;;

  build-payload) # [Validate|Deploy]  -- render deploymentSettings from config + SIBLING_TEMPLATE -> deploy/<cluster>.json
    mode="${1:-Validate}"
    : "${SIBLING_TEMPLATE:?set SIBLING_TEMPLATE=path to a known-good cluster deploymentSettings json}" "${CLUSTER_NAME:?}"
    out="$HERE/deploy/${CLUSTER_NAME}-deployment-settings.json"; mkdir -p "$HERE/deploy"
    node "$HEREW/lib/build-deployment-settings.js" --template "$SIBLING_TEMPLATE" --mode "$mode" > "$out" && echo "  wrote $out (mode=$mode)"
    ;;

  cluster-validate|cluster-deploy) # -- PUT deploymentSettings (Validate/Deploy) via raw ARM + poll
    mode=$([ "$cmd" = cluster-deploy ] && echo Deploy || echo Validate)
    : "${AZ_SUBSCRIPTION:?}" "${RESOURCE_GROUP:?}" "${CLUSTER_NAME:?}"
    body="$HERE/deploy/${CLUSTER_NAME}-deployment-settings.json"; [ -f "$body" ] || { echo "no payload ($body) - run: recover.sh build-payload $mode"; exit 1; }
    url="https://management.azure.com/subscriptions/$AZ_SUBSCRIPTION/resourceGroups/$RESOURCE_GROUP/providers/Microsoft.AzureStackHCI/clusters/$CLUSTER_NAME/deploymentSettings/default?api-version=${ARM_API_VERSION:-2026-04-30}"
    echo "== $mode $CLUSTER_NAME (delete stale + PUT) =="
    "$AZ" rest --method delete --url "$url" --output none 2>/dev/null; sleep 12
    "$AZ" rest --method put --url "$url" --body "@$body" --headers "Content-Type=application/json" 2>&1 | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const o=JSON.parse(s);console.log("  provisioningState="+((o.properties||{}).provisioningState||"?"))}catch(e){console.log("  "+s.slice(0,200))}})'
    echo "  poll: watch the deploymentSettings provisioningState; Validate ~10min, Deploy ~2.5-3h. On 'extensions []' WAIT 20-30min (lesson #15) before concluding."
    ;;

  ext-sync) # -- DISCOVER the deployment's currently-required Arc extension versions (a moving target) from a
            #    Validate + pin exactly those on every node, loop until they match. Source of truth = the validator.
    bash "$HERE/lib/ext-version-sync.sh"
    ;;

  deploy-perms) # -- assign the Azure RBAC + Key Vault permissions the deployment requires (MS doc) to the
                #    Arc SP + node managed identities + deploying user. Fixes "failed to download deployment
                #    settings file using edge Arm client" + KV secret-read failures during Validate/Deploy.
    bash "$HERE/lib/assign-deploy-permissions.sh"
    ;;

  track) # [intervalSec]  -- LIVE progress of the running Validate/Deploy (done/total steps + current step)
    bash "$HERE/lib/track-deployment.sh" "${1:-30}"
    ;;

  scan) # [--publish]  -- Stage-0 environment discovery: probe Azure/Entra + AD + iDRAC, recommend
        #               greenfield/brownfield/redeploy, publish a REDACTED scan.json to the console.
    bash "$HERE/lib/scan-environment.sh" "${1:-}"
    ;;

  hw-validate|hwvalidate) # [--publish]  -- HARDWARE gate (run BEFORE firmware): per-node disk inventory via
        #   Redfish + S2D symmetry check (same SSD/HDD count+size on every node) + failed-drive flag.
        #   Catches the disk-asymmetry failure that Azure Validate only surfaces ~15 min in. Exit 2 on mismatch.
    bash "$HERE/lib/hw-validate.sh" "${1:-}"
    ;;

  disk-inventory|disk-inv) # [outfile]  -- per-server physical disk inventory (SSD/HDD size + qty) via iDRAC Redfish
    bash "$HERE/lib/disk-inventory.sh" "${1:-}"
    ;;

  preflight|builder-check) # [--publish]  -- "General Builder" END-TO-END deep check of every detail
        #   (iDRAC/fw/drivers/net/time/AD/DNS/KV/witness/RPs/Arc-ext-exact-versions/RBAC/validate/deploy/day-2);
        #   pass/warn/fail per item; publishes a REDACTED builder.json to the console's General Builder tab.
    bash "$HERE/lib/builder-check.sh" "${1:-}"
    ;;

  datacenter|dc-inventory) # [--publish] [--redfish]  -- ONE-STOP data center inventory: all clusters +
        #   servers + hypervisors + iDRAC IPs + cores/RAM -> datacenter.json (Data Center tab). DC_IDRAC_MAP enriches.
    bash "$HERE/lib/datacenter-inventory.sh" "$@"
    ;;

  services|services-inventory) # [--publish]  -- infra SERVICES health: Azure Local + AD DS + DHCP + Hyper-V
        #   (WinRM via OS_ADMIN_PASS; targets via SVC_ADDS/SVC_DHCP/SVC_HYPERV) -> services.json.
    bash "$HERE/lib/services-inventory.sh" "${1:-}"
    ;;

  ip-inventory|ipam) # [--publish]  -- /24 IP map: purpose + live heartbeat + recycle candidates -> ipmap.json
    bash "$HERE/lib/ip-inventory.sh" "${1:-}"
    ;;

  lifecycle) # [--publish]  -- VM/host RECYCLE candidates (Arc expired/disconnected/unused) -> lifecycle.json
    bash "$HERE/lib/lifecycle.sh" "${1:-}"
    ;;

  recycle-arc) # <name> <rg> --confirm  -- DESTRUCTIVE: deregister a STALE Arc machine. Lists first; needs --confirm.
    n="${1:?usage: recycle-arc <name> <rg> --confirm}"; rg="${2:?need rg}"
    if [ "${3:-}" = "--confirm" ]; then
      echo "== deregistering stale Arc machine $n in $rg =="
      "$AZ" connectedmachine delete --name "$n" -g "$rg" --yes 2>&1 | tail -2
    else
      echo "DRY-RUN: would deregister Arc machine '$n' in '$rg'. Re-run with --confirm to proceed."
      "$AZ" connectedmachine show --name "$n" -g "$rg" --query "{name:name,status:properties.status,lastSeen:properties.lastStatusChange}" -o json 2>/dev/null | tr -d '\r'
    fi
    ;;

  help|*)
    cat <<EOF
recover.sh - Azure Local deployer recovery toolkit. Subcommands (symptom -> fix):
  diagnose <idrac>                  node unreachable: power + boot log + NIC link + console screenshot
  unstick <idrac>                   stuck at "booted from installation media" dialog (gotcha #11)
  cold-cycle <idrac>                node booted but NIC dead: full ForceOff/On hardware re-init
  find-mac <mac-substr>             node came up on an unexpected (DHCP) IP: locate by MAC
  set-static <cur-ip> <new-ip> [nic] set static mgmt IP on the LAN NIC over WinRM (default NIC match: Broadcom)
  iso-server [dir] [port]           premature eject / stale reads: restart range server with fresh counters
  arc-clean <node> <rg>             stale Arc resource blocks re-onboard of a re-imaged node
  kv-grant <kv> <rg>                Key Vault secret-set 'Forbidden': switch to access-policy + grant
  drivers ...                       vendor NIC+chipset drivers (see stages/35-drivers.sh; via Arc Run Command)
  fw-compare <idracA> <idracB>      diff FULL firmware inventory of two nodes (finds NIC-fw gap that blocks driver binding)
  fw-flash-nic <idrac> <dup-url>    flash one Dell firmware DUP out-of-band via Redfish SimpleUpdate (no OS needed)
  fw-update-all <idrac> [apply]     update ALL device firmware from Dell online catalog (InstallFromRepository)
  fw-job <idrac> <JID>              poll a firmware/LC job to terminal state
  net-enforce <ip> <mgmt-ip> [nic]  one mgmt IP, DHCP+IPv6 off all adapters, single default route (WinRM)
  arc-onboard <ip>                  clean Arc onboard via Az.StackHCI (FRESH node; corrupt bootstrap -> re-image)
  ref-drivers <ref-node-ip>         export vendor drivers from a working same-hw node -> build drivers.iso
  stage-drivers <idrac> [iso-url]   mount drivers.iso to a node via iDRAC vmedia (fresh node mgmt-NIC driver)
  build-payload [Validate|Deploy]   render deploymentSettings from config + SIBLING_TEMPLATE
  cluster-validate | cluster-deploy PUT deploymentSettings via raw ARM (Validate / Deploy)
  ext-sync                          discover the deployment's REQUIRED Arc extension versions (moving target) + pin them on all nodes
  deploy-perms                      assign the deployment's required RBAC + Key Vault permissions (SP + node MIs + user)
  track [intervalSec]               LIVE progress of the running Validate/Deploy (done/total steps + current step)
EOF
    ;;
esac