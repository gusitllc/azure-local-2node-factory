#!/usr/bin/env bash
# Build a new 2-node switchless Azure Local cluster + (optional) AKS-Arc workload cluster.
# Drives the SCRIPTABLE az/stack-hci/aksarc steps. Physical + initial-OS steps are in RUNBOOK.md.
#
# Usage:  SPEC=specs/my-cluster.local.yaml ./build/new-2node-cluster.sh [--dry-run]
#
# Reads the spec (yaml). Requires: az (logged in), and the nodes already imaged with Azure Local OS
# and cross-cabled (see RUNBOOK.md steps 1-4). This script does steps 5+ (form cluster -> AKS-Arc).
set -euo pipefail
SPEC="${SPEC:?set SPEC=path/to/spec.yaml}"
DRY="${1:-}"
AZ="${AZ:-az}"
y() { # tiny yaml getter: y '.cluster.name'  (uses yq if present, else python)
  if command -v yq >/dev/null 2>&1; then yq -r "$1" "$SPEC"
  else python -c "import sys,yaml;d=yaml.safe_load(open('$SPEC'));print(eval('d'+'$1'.replace('.', \"['\").replace('[','').strip() and '$1'))" 2>/dev/null \
       || python - "$SPEC" "$1" <<'PY'
import sys,yaml
d=yaml.safe_load(open(sys.argv[1]))
path=sys.argv[2].strip('.').split('.')
for p in path: d=d[p]
print(d)
PY
  fi
}
NAME=$(y .cluster.name); RG=$(y .cluster.resource_group); LOC=$(y .cluster.location)
SWLESS=$(y .network.switchless); WIT=$(y .witness.type)
echo "== new 2-node switchless cluster =="
echo "   name=$NAME rg=$RG loc=$LOC switchless=$SWLESS witness=$WIT"
run() { echo "+ $*"; [ "$DRY" = "--dry-run" ] || "$@"; }

# Pre-flight gate: refuse if not switchless (this repo is switchless-only) ----
[ "$SWLESS" = "true" ] || { echo "spec.network.switchless must be true for this repo"; exit 2; }

# 5. Register / validate the Azure Local cluster resource (assumes nodes imaged+cabled) ----
#    See RUNBOOK.md for the exact az stack-hci deployment-setting + validate + deploy calls; they are
#    environment-specific (network intents, storage, identity) and are filled from your spec + secrets.
echo "NOTE: cluster formation (az stack-hci) is owner/runbook-driven — see RUNBOOK.md steps 5-7."

# 8. Optional AKS-Arc workload cluster on the new HCI cluster ----
if [ "$(y .aks_arc.enabled)" = "True" ] || [ "$(y .aks_arc.enabled)" = "true" ]; then
  AK=$(y .aks_arc.cluster_name); CP=$(y .aks_arc.control_plane_count)
  echo "== AKS-Arc workload cluster $AK (cp=$CP) =="
  echo "   (reuse the gotcha catalog in RUNBOOK.md: ACR --admin-enabled, numeric runAsUser,"
  echo "    pin image tag, poll .properties.provisioningState, retry on ScalingUp/ResourceNotFound)"
  run "$AZ" aksarc create -n "$AK" -g "$RG" --custom-location "$(y .cluster.custom_location)" \
      --control-plane-count "$CP" --generate-ssh-keys
  run "$AZ" aksarc get-credentials -n "$AK" -g "$RG" --admin
fi
echo "done. Validate: kubectl get nodes ; then deploy your workloads."
