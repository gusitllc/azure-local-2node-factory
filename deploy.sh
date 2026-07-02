#!/usr/bin/env bash
# Official Luca Express end-to-end deployer: bare metal (iDRAC) -> Azure Local -> AKS.
# Staged + resumable. Each stage is independently runnable under stages/.
#
#   cp config.example.env config.env && $EDITOR config.env   # fill in, set secrets in your shell
#   source config.env
#   ./deploy.sh                 # run all stages from the last incomplete one
#   ./deploy.sh --from 50       # resume from a specific stage
#   ./deploy.sh --only 10       # run a single stage
#   DRY_RUN=1 ./deploy.sh       # print actions without executing
#
# Destructive stages (20+) require ACK_WIPE=yes — they re-image the nodes.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
STAGES=(05-download-images 10-preflight 15-firmware-baseline 20-idrac-bootstrap 25-eject-after-copy 30-os-wait 35-drivers 40-arc-register 50-cluster-deploy 60-aks)
FROM="${FROM:-05}"; ONLY=""
while [ $# -gt 0 ]; do case "$1" in
  --from) FROM="$2"; shift 2;; --only) ONLY="$2"; shift 2;; *) shift;; esac; done

echo "==================================================================="
echo " Luca Express Azure Local -> AKS deployer"
echo " cluster=${CLUSTER_NAME:-<unset>}  nodes=${NODE1_SERIAL:-?}+${NODE2_SERIAL:-?}"
echo "==================================================================="
[ -n "${CLUSTER_NAME:-}" ] || { echo "Run 'source config.env' first."; exit 1; }

for s in "${STAGES[@]}"; do
  num="${s%%-*}"
  [ -n "$ONLY" ] && [ "$ONLY" != "$num" ] && continue
  [ -z "$ONLY" ] && [ "$num" -lt "$FROM" ] && continue
  echo; echo ">>> STAGE $s"
  bash "$HERE/stages/$s.sh" || { echo "STAGE $s FAILED — fix and re-run with --from $num"; exit 1; }
done
echo; echo "DONE. kubectl get nodes should show your AKS-Arc cluster."
