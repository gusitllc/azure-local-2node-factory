#!/usr/bin/env node
// compare-bios.js <idracA> <idracB>  — diff ALL BIOS attributes of two iDRACs via Redfish, flag NIC/PCIe ones.
// Companion to fw-compare.js — confirms node homogeneity (no NIC disabled / NParEP / boot-mode drift) before deploy.
// Creds: IDRAC_USER/IDRAC_PASS env.
const https=require('https');
const USER=process.env.IDRAC_USER||'root', PASS=process.env.IDRAC_PASS||'';
const A=process.argv[2], B=process.argv[3];
if(!A||!B){console.error('usage: IDRAC_PASS=... node lib/compare-bios.js <idracA> <idracB>');process.exit(2);}
const agent=new https.Agent({rejectUnauthorized:false});
const get=(ip,p)=>new Promise((res,rej)=>{const r=https.request({host:ip,path:p,method:'GET',agent,headers:{Authorization:'Basic '+Buffer.from(USER+':'+PASS).toString('base64')}},x=>{let d='';x.on('data',c=>d+=c);x.on('end',()=>{try{res(JSON.parse(d))}catch(e){res({})}})});r.on('error',rej);r.setTimeout(20000,()=>{r.destroy();rej(new Error('timeout'))});r.end();});
(async()=>{
  const ba=(await get(A,'/redfish/v1/Systems/System.Embedded.1/Bios')).Attributes||{};
  const bb=(await get(B,'/redfish/v1/Systems/System.Embedded.1/Bios')).Attributes||{};
  const keys=[...new Set([...Object.keys(ba),...Object.keys(bb)])].sort();
  const diffs=keys.filter(k=>String(ba[k])!==String(bb[k])).map(k=>({k,a:ba[k],b:bb[k]}));
  const netRe=/nic|net|lan|sriov|pxe|partition|npar|integrateddevices|embnic|slot|pcie|bootmode|secureboot|tpm/i;
  console.log('BIOS attrs: '+A+'='+Object.keys(ba).length+'  '+B+'='+Object.keys(bb).length+'  DIFFS='+diffs.length+'\n');
  const W=42, rel=diffs.filter(d=>netRe.test(d.k)), oth=diffs.filter(d=>!netRe.test(d.k));
  console.log('## NIC/PCIe/boot-relevant diffs ('+rel.length+') ##');
  for(const d of rel) console.log('  '+d.k.slice(0,W).padEnd(W)+' '+A+'='+String(d.a).slice(0,18)+'  '+B+'='+String(d.b).slice(0,18));
  console.log('## other diffs ('+oth.length+') ## '+oth.map(d=>d.k).slice(0,20).join(', '));
  process.exit(rel.length?1:0);
})();
