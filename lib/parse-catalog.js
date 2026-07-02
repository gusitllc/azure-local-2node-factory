#!/usr/bin/env node
// parse-catalog.js <Catalog.xml> [systemID=0716]  — extract FIRMWARE (FRMW) SoftwareComponents that
// support the given Dell systemID (R640=0716). Prints name | version | sizeMB | path and a total.
// Emits JSON to <Catalog.xml>.r640-fw.json for the repo builder. No external XML lib (regex on blocks).
const fs = require('fs');
const xmlPath = process.argv[2] || 'Catalog.xml';
const SYS = (process.argv[3] || '0716').toLowerCase();
const xml = fs.readFileSync(xmlPath, 'utf8');
const blocks = xml.match(/<SoftwareComponent\b[\s\S]*?<\/SoftwareComponent>/gi) || [];
const attr = (s, n) => { const m = s.match(new RegExp(n + '="([^"]*)"', 'i')); return m ? m[1] : ''; };
const firstDisplay = (s, tag) => { const b = s.match(new RegExp('<' + tag + '\\b[\\s\\S]*?<\\/' + tag + '>', 'i')); if (!b) return ''; const d = b[0].match(/<Display[^>]*>([\s\S]*?)<\/Display>/i); return d ? d[1].trim() : ''; };
const out = [];
for (const b of blocks) {
  const ctype = attr(b, 'componentType') || (b.match(/<ComponentType[^>]*value="([^"]*)"/i) || [])[1] || '';
  if (!/FRMW/i.test(ctype)) continue;
  if (!new RegExp('systemID="' + SYS + '"', 'i').test(b)) continue;
  out.push({
    name: firstDisplay(b, 'Name') || attr(b, 'path').split('/').pop(),
    category: firstDisplay(b, 'Category'),
    version: attr(b, 'dellVersion') || attr(b, 'vendorVersion'),
    path: attr(b, 'path'),
    size: parseInt(attr(b, 'size') || '0', 10),
    hashMD5: attr(b, 'hashMD5'),
  });
}
// de-dup by path, prefer entries with a path
const seen = new Set(); const uniq = out.filter(c => c.path && !seen.has(c.path) && seen.add(c.path));
uniq.sort((a, b) => a.category.localeCompare(b.category) || a.name.localeCompare(b.name));
let total = 0;
const W = 60;
console.log('R640 (systemID ' + SYS + ') FIRMWARE components in catalog: ' + uniq.length + '\n');
console.log('CATEGORY'.padEnd(20) + 'VERSION'.padEnd(16) + 'SIZE'.padEnd(9) + 'NAME');
for (const c of uniq) { total += c.size; console.log((c.category || '').slice(0,19).padEnd(20) + (c.version||'').slice(0,15).padEnd(16) + ((c.size/1e6).toFixed(1)+'M').padEnd(9) + (c.name||'').slice(0,50)); }
console.log('\nTOTAL download if all: ' + (total/1e6).toFixed(0) + ' MB across ' + uniq.length + ' DUPs');
fs.writeFileSync(xmlPath + '.r640-fw.json', JSON.stringify(uniq, null, 2));
console.log('wrote ' + xmlPath + '.r640-fw.json');
