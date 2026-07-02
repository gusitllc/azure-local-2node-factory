#!/usr/bin/env node
// fw-compare.js <idracA> <idracB>  — diff the FULL firmware inventory of two iDRACs via Redfish.
// Surfaces every component-version DIFFERENCE (this is what found the Broadcom NIC fw gap that
// stopped a node's OS from binding the 22.x NIC driver). Creds: IDRAC_USER/IDRAC_PASS env.
const https = require('https');
const USER = process.env.IDRAC_USER || 'root';
const PASS = process.env.IDRAC_PASS || '';
const A = process.argv[2], B = process.argv[3];
if (!A || !B) { console.error('usage: IDRAC_PASS=... node lib/fw-compare.js <idracA-ip> <idracB-ip>'); process.exit(2); }
const agent = new https.Agent({ rejectUnauthorized: false });
function get(ip, path) {
  return new Promise((res, rej) => {
    const req = https.request({ host: ip, path, method: 'GET', agent,
      headers: { Authorization: 'Basic ' + Buffer.from(USER + ':' + PASS).toString('base64') } }, r => {
      let d = ''; r.on('data', c => d += c); r.on('end', () => { try { res(JSON.parse(d)); } catch (e) { res({}); } });
    });
    req.on('error', rej); req.setTimeout(20000, () => { req.destroy(); rej(new Error('timeout')); }); req.end();
  });
}
async function inv(ip) {
  const coll = await get(ip, '/redfish/v1/UpdateService/FirmwareInventory');
  const ids = (coll.Members || []).map(m => m['@odata.id']).filter(u => /Installed/i.test(u));
  const out = {};
  for (const u of ids) { const o = await get(ip, u); if (o && o.Name) out[o.Name.trim()] = (o.Version || '?').trim(); }
  return out;
}
(async () => {
  const a = await inv(A), b = await inv(B);
  const keys = [...new Set([...Object.keys(a), ...Object.keys(b)])].sort();
  const diffs = [], same = [];
  for (const k of keys) { const va = a[k] || '(absent)', vb = b[k] || '(absent)'; (va === vb ? same : diffs).push({ k, va, vb }); }
  const W = 58;
  console.log('COMPONENT'.padEnd(W) + ' | ' + A.padEnd(20) + ' | ' + B);
  console.log('-'.repeat(W) + '-+-' + '-'.repeat(20) + '-+-' + '-'.repeat(20));
  console.log('### DIFFERENCES (' + diffs.length + ') ###');
  for (const d of diffs) console.log(d.k.slice(0, W).padEnd(W) + ' | ' + d.va.slice(0, 20).padEnd(20) + ' | ' + d.vb.slice(0, 20));
  console.log('\n### IDENTICAL (' + same.length + ') ###');
  for (const s of same) console.log(s.k.slice(0, W).padEnd(W) + ' | ' + s.va.slice(0, 20).padEnd(20) + ' | =');
  process.exit(diffs.length ? 1 : 0);
})();
