#!/usr/bin/env bash
# ============================================================================
# intake.sh - produce a cluster config 3 ways (the deployer's front door):
#
#   ./intake.sh scan-existing <cluster> <rg>   discover settings from a RUNNING Azure Local cluster
#                                               -> deploy/<cluster>-deployment-settings.json + config.<cluster>.env
#   ./intake.sh scan-rebuild  <cluster> <rg>   scan an existing cluster, then REBUILD it from the discovered
#                                               settings (re-image nodes via the pipeline using the scanned config)
#   ./intake.sh new <name>                     greenfield: copy config.example.env -> config.<name>.env to fill in
#
# scan-* reads the cluster's Microsoft.AzureStackHCI deploymentSettings via RAW ARM (works on any az version).
# iDRAC IPs + secrets are not in deploymentSettings - scan emits TODO markers for those (operator/inventory fills).
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"
export MSYS_NO_PATHCONV=1
API="${ARM_API_VERSION:-2026-04-30}"
mode="${1:-help}"

scan() {  # scan <cluster> <rg> -> writes deploy/<cluster>-deployment-settings.json + config.<cluster>.env
  local C="${1:?cluster}" RG="${2:?rg}"
  local SUB; SUB="$("$AZ" account show --query id -o tsv 2>/dev/null)"
  local DS="$HERE/deploy/${C}-deployment-settings.json"; mkdir -p "$HERE/deploy"
  echo "== scan: GET deploymentSettings of $C ($RG) via raw ARM =="
  "$AZ" rest --method get --url "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.AzureStackHCI/clusters/$C/deploymentSettings/default?api-version=$API" > "$DS" 2>/dev/null
  [ -s "$DS" ] || { echo "FAILED to read deploymentSettings (cluster/rg/api-version?)"; return 2; }
  echo "  saved $DS ($(wc -c < "$DS") bytes)"
  local CFG="$HERE/config.${C}.env"
  node -e '
    const fs=require("fs"); const d=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));
    const p=d.properties||{}; const dd=(((p.deploymentConfiguration||{}).scaleUnits||[])[0]||{}).deploymentData||{};
    const hn=dd.hostNetwork||{}; const inf=(dd.infrastructureNetwork||[])[0]||{};
    const nodes=dd.physicalNodes||[]; const cl=dd.cluster||{};
    const stor=(hn.storageNetworks||[]).map(s=>s.networkAdapterName).join(",");
    const vlans=(hn.storageNetworks||[]).map(s=>s.vlanId).join(",");
    const mgmt=(hn.intents||[]).find(i=>(i.trafficType||[]).includes("Management"));
    const L=[];
    L.push("# scanned from existing cluster "+process.argv[2]+" -- iDRAC IPs + secrets are TODO");
    L.push("export CLUSTER_NAME="+(cl.name||process.argv[2]));
    L.push("export RESOURCE_GROUP="+process.argv[3]);
    L.push("export AD_OU=\""+(dd.adouPath||"")+"\"");
    L.push("export AD_DOMAIN="+(dd.domainFqdn||""));
    L.push("export NAMING_PREFIX="+(dd.namingPrefix||""));
    L.push("export GATEWAY="+(inf.gateway||""));
    L.push("export DNS="+((inf.dnsServers||[]).join(",")));
    L.push("export SUBNET_MASK="+(inf.subnetMask||"255.255.255.0"));
    const pool=(inf.ipPools||[])[0]||{}; L.push("export INFRA_IP_POOL_START="+(pool.startingAddress||"")); L.push("export INFRA_IP_POOL_END="+(pool.endingAddress||""));
    L.push("export WITNESS_TYPE="+((cl.witnessType||"cloud").toLowerCase()));
    L.push("export WITNESS_STORAGE_ACCOUNT="+(cl.cloudAccountName||""));
    L.push("export KEYVAULT_NAME="+((dd.secretsLocation||"").replace("https://","").split(".")[0]));
    L.push("export STORAGE_NICS=\""+stor+"\"");
    L.push("export STORAGE_VLANS=\""+vlans+"\"");
    L.push("export MGMT_NIC_MATCH=Broadcom  # verify against this hardware (intent adapters: "+((mgmt&&mgmt.adapter||[]).join(","))+")");
    nodes.forEach((n,i)=>{ L.push("export NODE"+(i+1)+"_NAME="+n.name); L.push("export NODE"+(i+1)+"_HOST_IP="+n.ipv4Address); L.push("export NODE"+(i+1)+"_IDRAC=TODO  # not in deploymentSettings"); });
    L.push("export CUSTOM_LOCATION="+(((dd.optionalServices||{}).customLocation)||(cl.name+"-cl")));
    L.push("# TODO: AZ_SUBSCRIPTION, LOCATION, DEPLOYER_IP, OS_ISO_MOUNT, AKS_*, OS_ADMIN_PASS(env), IDRAC_PASS(env)");
    fs.writeFileSync(process.argv[4], L.join("\n")+"\n");
    console.log("  wrote "+process.argv[4]+" ("+nodes.length+" nodes, storage="+stor+")");
  ' "$DS" "$C" "$RG" "$CFG"
  echo "Review $CFG, fill the TODO markers (iDRAC IPs, subscription, AKS), then: source config.${C}.env"
}

case "$mode" in
  scan-existing) scan "${2:-}" "${3:-}" ;;
  scan-rebuild)
    scan "${2:-}" "${3:-}" || exit $?
    echo "== scan-rebuild: config + deployment-settings ready. To REBUILD (re-image + redeploy):"
    echo "   1) fill iDRAC IPs/subscription in config.${2}.env  2) source it  3) ACK_WIPE=yes ./deploy.sh --from 18"
    echo "   (re-image is DESTRUCTIVE; the scanned deployment-settings drive the cluster redeploy at stage 50)"
    ;;
  new)
    name="${2:?usage: new <name>}"; cp "$HERE/config.example.env" "$HERE/config.${name}.env"
    echo "wrote config.${name}.env from template. Fill it in, then: source config.${name}.env && ./deploy.sh"
    ;;
  help|*)
    cat <<EOF
intake.sh - cluster config intake (3 modes):
  scan-existing <cluster> <rg>   discover config from a running Azure Local cluster (clone its settings)
  scan-rebuild  <cluster> <rg>   scan, then rebuild that cluster from the discovered settings
  new <name>                     greenfield: copy config.example.env -> config.<name>.env to fill in
EOF
    ;;
esac