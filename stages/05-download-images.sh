#!/usr/bin/env bash
# Stage 05 — fetch the latest Azure Local OS image and serve it over HTTP so iDRAC virtual media
# can mount it. Maximizes automation: download (resumable + checksum) -> serve -> export AZL_ISO_URL
# (written to a state file the later stages read). No manual ISO handling.
#
# Run: source config.env && ./stages/05-download-images.sh
set -euo pipefail
: "${IMAGE_CACHE:=$HOME/azlocal-images}"
: "${HTTP_SERVE_PORT:=8080}"
# AZL_ISO_SOURCE is a GATED link you obtain once (Microsoft gates the OS image — no curl-able URL):
#   - RECOMMENDED for Dell PowerEdge (our R640s): the DELL GOLDEN IMAGE ISO (HCI OS + Arc extensions
#     + LCM + registration modules + Dell drivers). Get it from the Dell Azure Local Support Matrix
#     -> "Azure Local Golden Images (latest)" (needs a Dell Support account).
#   - OR the generic ISO: Azure portal -> Azure Local -> Get started -> Download software -> Download.
# Put the resulting link (or a local path / file:// URL) here; this stage downloads, verifies, serves.
: "${AZL_ISO_SOURCE:?set AZL_ISO_SOURCE (Dell golden image or Azure portal ISO link, or local path)}"
: "${DEPLOYER_IP:?set DEPLOYER_IP (the deployer IP that the iDRACs can reach, for virtual media)}"

echo "== Stage 05: fetch + serve Azure Local OS image =="
# Required before the generic portal download is even available; harmless if already registered.
if command -v az >/dev/null 2>&1; then
  echo "+ ensure Microsoft.AzureStackHCI resource provider is registered"
  az provider register --namespace Microsoft.AzureStackHCI >/dev/null 2>&1 || true
fi
case "$AZL_ISO_SOURCE" in
  http*|file:*) echo "+ download (resumable, follow redirects): $AZL_ISO_SOURCE"
    curl -L --fail --retry 3 --retry-delay 5 -C - -o "$ISO" "$AZL_ISO_SOURCE" ;;
  *) echo "+ local source: $AZL_ISO_SOURCE"; cp -u "$AZL_ISO_SOURCE" "$ISO" ;;
esac
ls -lh "$ISO" | awk '{print "  ISO: "$5" "$9}'

# integrity (optional but recommended)
if [ -n "${AZL_ISO_SHA256:-}" ]; then
  echo "+ verify sha256"; echo "$AZL_ISO_SHA256  $ISO" | sha256sum -c - || { echo "CHECKSUM FAIL"; exit 2; }
fi

# serve over HTTP for iDRAC virtual media (python3 if present, else a tiny node server)
if [ ! -f /tmp/azl-http.pid ] || ! kill -0 "$(cat /tmp/azl-http.pid 2>/dev/null)" 2>/dev/null; then
  echo "+ start HTTP server on :$HTTP_SERVE_PORT (serving $IMAGE_CACHE)"
  if command -v python3 >/dev/null 2>&1; then
    ( cd "$IMAGE_CACHE" && nohup python3 -m http.server "$HTTP_SERVE_PORT" >/tmp/azl-http.log 2>&1 & echo $! >/tmp/azl-http.pid )
  else
    ( cd "$IMAGE_CACHE" && nohup node -e 'const h=require("http"),f=require("fs"),p=require("path");h.createServer((q,s)=>{const fp=p.join(process.cwd(),decodeURIComponent(q.url));f.createReadStream(fp).on("error",()=>{s.writeHead(404);s.end()}).pipe(s)}).listen(process.env.HTTP_SERVE_PORT||8080)' >/tmp/azl-http.log 2>&1 & echo $! >/tmp/azl-http.pid )
  fi
  sleep 1
fi

AZL_ISO_URL="http://${DEPLOYER_IP}:${HTTP_SERVE_PORT}/$(basename "$ISO")"
echo "$AZL_ISO_URL" > "$IMAGE_CACHE/.iso_url"
echo "AZL_ISO_URL=$AZL_ISO_URL  (state -> $IMAGE_CACHE/.iso_url; stage 20 reads it automatically)"
echo "+ self-test the served URL"; curl -sk -I --max-time 8 "$AZL_ISO_URL" | head -1 || echo "  (serve check failed — check firewall/DEPLOYER_IP reachability from iDRAC net)"

# AKS-Arc node images are pulled automatically from MCR by the Arc resource bridge at cluster-create.
# To pre-stage a specific k8s version offline, set AKS_K8S_VERSION and use 'az aksarc get-versions'.
echo "note: AKS-Arc k8s node images download automatically at cluster create (stage 60)."
