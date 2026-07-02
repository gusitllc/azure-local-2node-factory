#!/usr/bin/env bash
# ============================================================================
# disk-inventory.sh — per-server physical disk inventory via iDRAC Redfish (no OS needed).
# Enumerates every Storage controller's drives -> MediaType (SSD/HDD), capacity, model, bus.
# Emits JSON to <out> (default .inv_data.json, gitignored):
#   { nodes:[ {label, host, idrac, drives:[{media,capGB,model,proto}] } ] }
#
#   source config.env && ./lib/disk-inventory.sh [outfile]
# Reads NODE1_IDRAC/NODE2_IDRAC + IDRAC_USER/IDRAC_PASS (+ optional IDRAC_PASS_FALLBACK) from env/config.env.
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
OUT="${1:-$HERE/.inv_data.json}"
IU="${IDRAC_USER:-root}"
CANDS=("${IDRAC_PASS:-}" "${IDRAC_PASS_FALLBACK:-}")   # creds from env/config.env only — never hardcode secrets
jget(){ node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{process.stdout.write(eval(process.argv[1]))}catch(e){}})' "$1"; }
authpass(){ local ip="$1" p; for p in "${CANDS[@]}"; do [ -z "$p" ] && continue
  curl -sk --max-time 12 -u "$IU:$p" "https://$ip/redfish/v1/Systems/System.Embedded.1" 2>/dev/null | grep -q PowerState && { echo "$p"; return 0; }; done; return 1; }

echo '{"nodes":[' > "$OUT"; first=1
for spec in "node1:${NODE1_NAME:-node1}:${NODE1_IDRAC:-}" "node2:${NODE2_NAME:-node2}:${NODE2_IDRAC:-}"; do
  label="${spec%%:*}"; r="${spec#*:}"; host="${r%%:*}"; ip="${r##*:}"
  [ -z "$ip" ] && continue
  IPASS="$(authpass "$ip")" || { echo "[disk-inv] $label ($ip): auth failed" >&2; continue; }
  echo "[disk-inv] $label ($ip) enumerating drives..." >&2
  ST=$(curl -sk --max-time 20 -u "$IU:$IPASS" "https://$ip/redfish/v1/Systems/System.Embedded.1/Storage")
  CTRLS=$(echo "$ST" | jget '(JSON.parse(d).Members||[]).map(m=>m["@odata.id"]).join("\n")')
  declare -a DLINES=()
  while IFS= read -r c; do
    [ -z "$c" ] && continue
    DRV=$(curl -sk --max-time 20 -u "$IU:$IPASS" "https://$ip$c" | jget '(JSON.parse(d).Drives||[]).map(x=>x["@odata.id"]).join("\n")')
    while IFS= read -r durl; do
      [ -z "$durl" ] && continue
      line=$(curl -sk --max-time 20 -u "$IU:$IPASS" "https://$ip$durl" | jget 'const o=JSON.parse(d);JSON.stringify({media:o.MediaType||"?",capGB:Math.round((o.CapacityBytes||0)/1e9),model:(o.Model||o.Name||"").trim(),proto:o.Protocol||""})')
      [ -n "$line" ] && DLINES+=("$line")
    done <<< "$DRV"
  done <<< "$CTRLS"
  arr=$(printf '%s\n' "${DLINES[@]:-}" | grep -v '^$' | paste -sd, -)
  [ $first -eq 0 ] && echo "," >> "$OUT"; first=0
  printf '{"label":"%s","host":"%s","idrac":"%s","drives":[%s]}' "$label" "$host" "$ip" "$arr" >> "$OUT"
  unset DLINES
done
echo ']}' >> "$OUT"
node -e 'const o=require(process.argv[1]);o.nodes.forEach(n=>console.log("[disk-inv] "+n.label+"/"+n.host+": "+n.drives.length+" drives (SSD "+n.drives.filter(d=>d.media==="SSD").length+" / HDD "+n.drives.filter(d=>d.media==="HDD").length+")"));' "$OUT"
