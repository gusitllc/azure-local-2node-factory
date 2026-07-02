#!/usr/bin/env node
// fw-plan.js <idrac-ip> <Catalog.xml> [systemID=0716]
// Builds a firmware UPDATE PLAN scoped to devices ACTUALLY PRESENT in the node:
//   1) reads the node's Dell firmware inventory (PCI identity quad + ComponentID + version per device)
//   2) matches each present device to the catalog's LATEST firmware DUP (by PCI quad, fallback ComponentID)
//   3) prints device | installed | catalog-latest | sizeMB | path, and writes <idrac>.fw-plan.json
// Creds: IDRAC_USER/IDRAC_PASS env. No external deps.
const https = require('https'), fs = require('fs');
const IP = process.argv[2], CAT = process.argv[3] || 'Catalog.xml', SYS = (process.argv[4] || '0716').toLowerCase();
const USER = process.env.IDRAC_USER || 'root', PASS = process.env.IDRAC_PASS || '';
if (!IP) { console.error('usage: IDRAC_PASS=... node lib/fw-plan.js <idrac-ip> <Catalog.xml> [systemID]'); process.exit(2); }
const agent = new https.Agent({ rejectUnauthorized: false });
const get = (path) => new Promise((res, rej) => {
  const req = https.request({ host: IP, path, method: 'GET', agent, headers: { Authorization: 'Basic ' + Buffer.from(USER + ':' + PASS).toString('base64') } },
    r => { let d = ''; r.on('data', c => d += c); r.on('end', () => { try { res(JSON.parse(d)); } catch (e) { res({}); } }); });
  req.on('error', rej); req.setTimeout(25000, () => { req.destroy(); rej(new Error('timeout')); }); req.end();
});
const A = (s, n) => { const m = s.match(new RegExp(n + '="([^"]*)"', 'i')); return m ? m[1] : ''; };

(async () => {
  // ---- 1) node inventory: present devices with identity ----
  const coll = await get('/redfish/v1/UpdateService/FirmwareInventory');
  const ids = (coll.Members || []).map(m => m['@odata.id']).filter(u => /Installed/i.test(u));
  const present = [];
  for (const u of ids) {
    const o = await get(u);
    const di = o.Oem && o.Oem.Dell && o.Oem.Dell.DellSoftwareInventory;
    let dell = di;
    if (di && di['@odata.id'] && di.ComponentID === undefined) dell = await get(di['@odata.id']);
    const quadRaw = dell && dell.IdentityInfoValue && dell.IdentityInfoValue[0] || '';
    // DCIM:firmware:VEN:DEV:SUBVEN:SUBDEV  -> VEN:DEV:SUBVEN:SUBDEV (lowercased)
    const parts = quadRaw.split(':');
    const quad = parts.length >= 6 ? parts.slice(2, 6).join(':').toLowerCase() : '';
    present.push({ name: o.Name, version: o.Version, componentID: dell && dell.ComponentID, quad, fqdd: (dell && dell.Id || o.Id || '') });
  }

  // ---- 2) parse catalog FRMW + systemID components ----
  const xml = fs.readFileSync(CAT, 'utf8');
  const blocks = xml.match(/<SoftwareComponent\b[\s\S]*?<\/SoftwareComponent>/gi) || [];
  const cat = [];
  for (const b of blocks) {
    const ctype = (b.match(/<ComponentType[^>]*value="([^"]*)"/i) || [])[1] || '';
    if (!/FRMW/i.test(ctype)) continue;
    if (!new RegExp('systemID="' + SYS + '"', 'i').test(b)) continue;
    const quads = [];
    const pci = b.match(/<PCIInfo\b[^>]*>/gi) || [];
    for (const p of pci) {
      const v = A(p, 'vendorID'), d = A(p, 'deviceID'), sv = A(p, 'subVendorID'), sd = A(p, 'subDeviceID');
      if (v && d) quads.push([v, d, sv, sd].join(':').toLowerCase());
    }
    const compIDs = (b.match(/<Device\b[^>]*componentID="([^"]*)"/gi) || []).map(x => (x.match(/componentID="([^"]*)"/i) || [])[1]);
    const nm = (b.match(/<Name>\s*<Display[^>]*>(?:<!\[CDATA\[)?([\s\S]*?)(?:\]\]>)?<\/Display>/i) || [])[1] || '';
    cat.push({ name: nm.trim(), version: A(b, 'dellVersion') || A(b, 'vendorVersion'), path: A(b, 'path'),
      size: parseInt(A(b, 'size') || '0', 10), dateTime: A(b, 'dateTime'), hashMD5: A(b, 'hashMD5'),
      quads, compIDs, block: b });
  }

  // ---- 3) match present device -> latest catalog DUP ----
  const plan = []; const seenPath = new Set();
  for (const dev of present) {
    let cands = cat.filter(c => dev.quad && c.quads.includes(dev.quad));
    if (!cands.length && dev.componentID) cands = cat.filter(c => c.compIDs.includes(String(dev.componentID)) && c.quads.length === 0);
    if (!cands.length) { plan.push({ ...dev, match: null }); continue; }
    cands.sort((a, b) => (b.dateTime || '').localeCompare(a.dateTime || ''));
    const best = cands[0];
    plan.push({ device: dev.name, installed: dev.version, latest: best.version, sizeMB: +(best.size / 1e6).toFixed(1),
      path: best.path, hashMD5: best.hashMD5, dateTime: best.dateTime, block: best.block,
      changed: String(best.version) !== String(dev.version) });
  }

  // ---- report ----
  const matched = plan.filter(p => p.path);
  const changed = matched.filter(p => p.changed);
  const W = 52;
  console.log('NODE ' + IP + ' — present firmware devices: ' + present.length + ', matched in catalog: ' + matched.length + ', differ: ' + changed.length + '\n');
  console.log('DEVICE'.padEnd(W) + 'INSTALLED'.padEnd(16) + 'CATALOG'.padEnd(16) + 'SIZE');
  for (const p of matched) console.log((p.changed ? '* ' : '  ') + (p.device || '').slice(0, W - 2).padEnd(W - 2) + (p.installed || '').slice(0,15).padEnd(16) + (p.latest || '').slice(0,15).padEnd(16) + p.sizeMB + 'M');
  const unmatched = plan.filter(p => !p.path);
  if (unmatched.length) { console.log('\n(no catalog match — likely disk/drive fw not in 0716 set): ' + unmatched.map(u => u.device).join('; ').slice(0, 300)); }
  const dl = changed.reduce((s, p) => s + (p.sizeMB || 0), 0);
  console.log('\n=> ' + changed.length + ' device(s) to UPDATE, download ~' + dl.toFixed(0) + ' MB');
  const outfile = CAT.replace(/[^/\\]*$/, '') + 'fw-plan-' + IP.replace(/\./g, '_') + '.json';
  fs.writeFileSync(outfile, JSON.stringify({ ip: IP, changed }, null, 1));
  console.log('wrote ' + outfile);
})();
