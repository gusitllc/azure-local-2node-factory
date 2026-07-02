#!/usr/bin/env bash
# Stage 60 — create + configure the AKS-Arc workload cluster on the new Azure Local cluster.
# Run: source config.env && ./stages/60-aks.sh
set -euo pipefail
: "${AKS_ENABLED:=true}"
[ "$AKS_ENABLED" = "true" ] || { echo "AKS_ENABLED!=true — skipping."; exit 0; }
: "${AKS_NAME:?}" "${RESOURCE_GROUP:?}" "${CUSTOM_LOCATION:?}" "${AKS_CP_COUNT:=1}"
: "${AKS_POOL_NAME:=nodepool1}" "${AKS_POOL_COUNT:=1}" "${AKS_VM_SIZE:=Standard_A4_v2}"
DRY="${DRY_RUN:-}"; run(){ echo "+ $*"; [ "$DRY" ] || "$@"; }

echo "== Stage 60: AKS-Arc cluster $AKS_NAME =="
# Gotchas baked in: pin a real k8s version (no 'latest'); ACR must be --admin-enabled for image pulls;
# workloads that runAsNonRoot need a numeric runAsUser; poll provisioningState; retry ScalingUp/ResourceNotFound.
CL_ID=$(az customlocation show -n "$CUSTOM_LOCATION" -g "$RESOURCE_GROUP" --query id -o tsv)

run az aksarc create -n "$AKS_NAME" -g "$RESOURCE_GROUP" \
  --custom-location "$CL_ID" \
  --control-plane-count "$AKS_CP_COUNT" \
  --node-count "$AKS_POOL_COUNT" \
  --generate-ssh-keys

echo "+ wait for AKS provisioningState=Succeeded"
[ "$DRY" ] || until [ "$(az aksarc show -n "$AKS_NAME" -g "$RESOURCE_GROUP" --query 'provisioningState' -o tsv 2>/dev/null)" = "Succeeded" ]; do
  echo "  ...provisioning"; sleep 45; done

run az aksarc get-credentials -n "$AKS_NAME" -g "$RESOURCE_GROUP" --admin --overwrite-existing
echo "+ verify nodes Ready"
[ "$DRY" ] || kubectl get nodes -o wide
echo "AKS-Arc $AKS_NAME ready. Deploy your workloads (e.g. aks-aidirector-prod apps)."
