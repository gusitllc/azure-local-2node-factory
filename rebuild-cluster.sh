#!/usr/bin/env bash
# rebuild-cluster.sh — ONE-COMMAND full clean rebuild: bare/dirty nodes -> cloud-deployed cluster.
#
# Chains the whole factory using config.env as the single source of truth:
#   RG + witness -> ISO source tree -> stage18 self-wiping ISOs -> stage20 boot -> stage30 build-gate
#   -> stage32 NIC names -> Arc onboard (x3 retry) -> extensions gate -> KV + 3 secrets -> permissions
#   -> render deploymentSettings + ARM parameters -> ARM template Validate -> (auto) Deploy
#
# Required env beyond config.env:
#   OS_SRC_DIR   extracted ISO tree (sources/install.wim present) — extract with pycdlib if the ISO
#                can't be mounted (headless sessions lack the Mount-DiskImage privilege):
#                python -c "import pycdlib,..."  (see README / E:/tmp/_extract_iso.py pattern)
#   LA_B64       base64("Administrator:<OS_ADMIN_PASS>")     — LocalAdminCredential value
#   LCM_B64      base64("<lcmuser>:<password>")              — AzureStackLCMUserCredential value
#   HCI_RP_OBJECT_ID  objectId of the "Microsoft.AzureStackHCI Resource Provider" SP in your tenant:
#                az ad sp list --filter "appId eq '1412d89f-b8a8-4111-b4fd-e82905cbd85d'" --query "[0].id" -o tsv
#   ARM_TEMPLATE path to the create-cluster quickstart azuredeploy.json (download from
#                github.com/Azure/azure-quickstart-templates/quickstarts/microsoft.azurestackhci/create-cluster)
#   AUTO_DEPLOY  yes (default) = run Deploy automatically after Validate passes; no = stop after Validate
#
# IMPORTANT: only image with OS builds on the release-table allow-list for NEW deployments —
# verify with: wimlib-imagex info "$OS_SRC_DIR/sources/install.wim" 1   (never trust the ISO filename)
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE"; source config.env 2>/dev/null || true
export MSYS_NO_PATHCONV=1
AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"
WIMLIB="${WIMLIB:-wimlib-imagex}"
: "${OS_SRC_DIR:?set OS_SRC_DIR (extracted ISO tree)}" "${LA_B64:?}" "${LCM_B64:?}" "${HCI_RP_OBJECT_ID:?}" "${ARM_TEMPLATE:?}"
: "${RESOURCE_GROUP:?}" "${CLUSTER_NAME:?}" "${KEYVAULT_NAME:?}" "${WITNESS_STORAGE_ACCOUNT:?}" "${AZ_SUBSCRIPTION:?}"
LOG="${REBUILD_LOG:-/tmp/rebuild-${CLUSTER_NAME}.log}"
L(){ echo "[$(date +'%m-%d %H:%M:%S')] $*" | tee -a "$LOG"; }
"$AZ" account set --subscription "$AZ_SUBSCRIPTION"
LOCATION="${LOCATION:-eastus}"

L "B. ensure $RESOURCE_GROUP + witness $WITNESS_STORAGE_ACCOUNT (idempotent)"
"$AZ" group create -n "$RESOURCE_GROUP" -l "$LOCATION" -o none
"$AZ" storage account create -n "$WITNESS_STORAGE_ACCOUNT" -g "$RESOURCE_GROUP" -l "$LOCATION" --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 -o none

L "C. verify OS source tree wim build"
[ -f "$OS_SRC_DIR/sources/install.wim" ] || { L "FATAL: $OS_SRC_DIR has no sources/install.wim"; exit 1; }
NEWBUILD=$("$WIMLIB" info "$OS_SRC_DIR/sources/install.wim" 1 2>/dev/null | awk '/^Build:/{b=$2} /^Service Pack Build:/{u=$4} END{print b"."u}')
L "  wim build: $NEWBUILD — CONFIRM this is on the release-table new-deployment allow-list"

L "D. stage18: per-node self-wiping combined ISOs"
OS_ISO_MOUNT="$OS_SRC_DIR" WIPE_DISK0_IN_PE=yes WIMLIB="$WIMLIB" bash stages/18-build-isos.sh >> "$LOG" 2>&1 || { L "FATAL stage18"; exit 1; }

L "E. stage20: boot installers via iDRAC"
ACK_WIPE=yes bash stages/20-idrac-bootstrap.sh >> "$LOG" 2>&1 || { L "FATAL stage20"; exit 1; }

L "F. stage30: build-gated OS wait ($NEWBUILD)"
EXPECTED_OS_BUILD="$NEWBUILD" OS_WAIT_TIMEOUT_MIN="${OS_WAIT_TIMEOUT_MIN:-90}" bash stages/30-os-wait.sh >> "$LOG" 2>&1 || { L "FATAL stage30 (check rf_screenshot)"; exit 1; }

L "G. stage32: NIC names Port1..Port4"
bash stages/32-nic-names.sh >> "$LOG" 2>&1

L "H. Arc onboard both nodes (x3 retry each)"
curl -s -X POST "https://login.microsoftonline.com/$ARC_TENANT/oauth2/token" -d "grant_type=client_credentials&client_id=$ARC_SP_APPID&client_secret=$ARC_SP_SECRET&resource=https://management.azure.com/" \
  | node -e 'const o=JSON.parse(require("fs").readFileSync(0,"utf8"));require("fs").writeFileSync(process.argv[1],o.access_token||"")' "${TMP:-/tmp}/_arm.tok"
HEREW=$(echo "$HERE" | sed -E 's#^/([a-zA-Z])/#\1:/#')
TOKW=$(echo "${TMP:-/tmp}/_arm.tok" | sed -E 's#^/([a-zA-Z])/#\1:/#')
for ip in "$NODE1_HOST_IP" "$NODE2_HOST_IP"; do
  nm=$NODE2_NAME; [ "$ip" = "$NODE1_HOST_IP" ] && nm=$NODE1_NAME
  for try in 1 2 3; do
    L "  onboard $nm attempt $try"
    powershell -NoProfile -ExecutionPolicy Bypass -File "$HEREW/build/onboard-node.ps1" -Target "$ip" -Pass "$OS_ADMIN_PASS" -TokenFile "$TOKW" -Sub "$AZ_SUBSCRIPTION" -RG "$RESOURCE_GROUP" -Tenant "$ARC_TENANT" -Region "$LOCATION" -AppId "$ARC_SP_APPID" 2>&1 | tr -d '\r' | tail -4 >> "$LOG"
    st=$("$AZ" connectedmachine show -n "$nm" -g "$RESOURCE_GROUP" --query status -o tsv 2>/dev/null)
    L "  $nm status=${st:-absent}"
    [ "${st:-}" = "Connected" ] && break
    sleep 90
  done
done
N=$("$AZ" connectedmachine list -g "$RESOURCE_GROUP" --query "length([?(name=='$NODE1_NAME'||name=='$NODE2_NAME')&&status=='Connected'])" -o tsv 2>/dev/null)
[ "$N" = "2" ] || { L "FATAL: $N/2 Connected"; exit 1; }
L "  BOTH Arc-Connected"

L "I. extensions gate (>=4 Succeeded/node, cap 45m)"
t0=$(date +%s)
while :; do
  ok=0
  for m in "$NODE1_NAME" "$NODE2_NAME"; do
    s=$("$AZ" connectedmachine extension list --machine-name "$m" -g "$RESOURCE_GROUP" --query "length([?properties.provisioningState=='Succeeded'])" -o tsv 2>/dev/null)
    [ "${s:-0}" -ge 4 ] 2>/dev/null && ok=$((ok+1))
  done
  L "  ext-ready: $ok/2"
  [ "$ok" = "2" ] && break
  [ $(( ($(date +%s)-t0)/60 )) -ge 45 ] && { L "  ext gate timeout — proceeding (validate will surface)"; break; }
  sleep 180
done

L "J. Key Vault $KEYVAULT_NAME + the 3 deployment secrets"
"$AZ" keyvault create -n "$KEYVAULT_NAME" -g "$RESOURCE_GROUP" -l "$LOCATION" --enable-rbac-authorization false --enabled-for-deployment true --enabled-for-template-deployment true --retention-days 30 -o none 2>>"$LOG" || true
UPN=$("$AZ" ad signed-in-user show --query userPrincipalName -o tsv 2>/dev/null)
"$AZ" keyvault set-policy -n "$KEYVAULT_NAME" --upn "$UPN" --secret-permissions get list set delete -o none 2>>"$LOG" || true
[ -n "${ARC_SP_APPID:-}" ] && "$AZ" keyvault set-policy -n "$KEYVAULT_NAME" --spn "$ARC_SP_APPID" --secret-permissions get list -o none 2>>"$LOG" || true
"$AZ" keyvault secret set --vault-name "$KEYVAULT_NAME" -n LocalAdminCredential --value "$LA_B64" --content-type Secret -o none
"$AZ" keyvault secret set --vault-name "$KEYVAULT_NAME" -n AzureStackLCMUserCredential --value "$LCM_B64" --content-type Secret -o none
WKEY=$("$AZ" storage account keys list -n "$WITNESS_STORAGE_ACCOUNT" -g "$RESOURCE_GROUP" --query "[0].value" -o tsv)
"$AZ" keyvault secret set --vault-name "$KEYVAULT_NAME" -n WitnessStorageKey --value "$(printf '%s' "$WKEY" | base64 -w0)" --content-type Secret -o none
L "  3 secrets set"

L "K. deploy permissions (post-onboard: node MIs exist now) + 5m RBAC propagation"
bash lib/assign-deploy-permissions.sh >> "$LOG" 2>&1
sleep 300

L "L. render deploymentSettings + ARM parameters"
node lib/build-deployment-settings.js --template "${SETTINGS_TEMPLATE:-deploy/2x-t4-fl-deployment-settings.json}" --mode Validate > "deploy/${CLUSTER_NAME}-deployment-settings.json"
PARAMS="${TMP:-/tmp}/${CLUSTER_NAME}.parameters.json"
python build/gen-arm-parameters.py "$PARAMS" || { L "FATAL params gen"; exit 1; }

L "M. ARM template VALIDATE"
"$AZ" deployment group create -g "$RESOURCE_GROUP" --name "${CLUSTER_NAME}-arm-validate" \
  --template-file "$ARM_TEMPLATE" --parameters "@$PARAMS" -o json >> "$LOG" 2>&1 \
  || { L "VALIDATE FAILED — see $LOG"; exit 1; }
L "  VALIDATION PASSED"

if [ "${AUTO_DEPLOY:-yes}" != "yes" ]; then L "AUTO_DEPLOY=no — stopping after Validate."; exit 0; fi
L "N. ARM template DEPLOY (~2.5-3h; track with lib/track-deployment.sh 60)"
python -c "import json,sys; p=json.load(open('$PARAMS')); p['parameters']['deploymentMode']={'value':'Deploy'}; json.dump(p,open('$PARAMS','w'),indent=1)"
"$AZ" deployment group create -g "$RESOURCE_GROUP" --name "${CLUSTER_NAME}-arm-deploy" \
  --template-file "$ARM_TEMPLATE" --parameters "@$PARAMS" -o json >> "$LOG" 2>&1 \
  && L "=== CLUSTER $CLUSTER_NAME DELIVERED ===" \
  || { L "DEPLOY FAILED — see $LOG + track-deployment"; exit 1; }