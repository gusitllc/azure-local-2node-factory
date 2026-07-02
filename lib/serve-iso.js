// Range-capable static file server for iDRAC virtual media (needs HTTP Range/206).
// Also tracks per-file read activity in <root>/.serve-state.json so the deploy monitor can
// detect when the install.wim copy has gone quiet (the eject-after-copy signal, gotcha #11).
// Range parsing is done WITHOUT regex on purpose (keeps the source backslash-free + transit-safe).
// Usage: node lib/serve-iso.js <root-dir> <port>
const http = require('http'), fs = require('fs'), path = require('path');
// HARD-WON (2026-07-01): Git-Bash/MSYS passes the root as '/e/apps/iso'. node.exe resolves a leading
// '/<drive>/' as drive-relative -> 'E:\e\apps\iso' (WRONG), so fs.stat 404s EVERY file and the iDRAC
// virtual-media mount silently fails (nodes never boot the installer). Normalise a leading '/<x>/' to
// '<x>:/' + resolve, so the root is correct regardless of MSYS_NO_PATHCONV. Always start with a Windows
// path (E:/apps/iso) OR rely on this guard.
let ROOT = process.argv[2] || '.';
if (/^\/[a-zA-Z]\//.test(ROOT)) ROOT = ROOT[1] + ':' + ROOT.slice(2);
ROOT = path.resolve(ROOT);
const PORT = +(process.argv[3] || 8080);
const STATE = path.join(ROOT, '.serve-state.json');
const st = {};
function persist() { try { fs.writeFileSync(STATE, JSON.stringify(st)); } catch (e) {} }
function ts() { return new Date().toISOString(); }
http.createServer((req, res) => {
  const rel = decodeURIComponent((req.url || '/').split('?')[0]);
  const fp = path.join(ROOT, rel);
  fs.stat(fp, (e, s) => {
    if (e || !s.isFile()) { res.writeHead(404); return res.end('not found'); }
    const H = { 'Accept-Ranges': 'bytes', 'Content-Type': 'application/octet-stream' };
    let start = 0, end = s.size - 1, code = 200;
    const rng = req.headers.range;
    if (rng && rng.indexOf('bytes=') === 0) {
      const parts = rng.slice(6).split('-');
      start = +parts[0] || 0;
      end = parts[1] ? +parts[1] : s.size - 1;
      code = 206;
    }
    const len = end - start + 1;
    if (code === 206) {
      res.writeHead(206, Object.assign({}, H, { 'Content-Range': 'bytes ' + start + '-' + end + '/' + s.size, 'Content-Length': len }));
    } else {
      res.writeHead(200, Object.assign({}, H, { 'Content-Length': s.size }));
    }
    const key = rel.replace(/^\/+/, '');
    const rec = st[key] || (st[key] = { bytes: 0, reqs: 0, last: 0 });
    res.on('close', () => { rec.bytes += len; rec.reqs++; rec.last = Date.now(); persist(); });
    fs.createReadStream(fp, { start: start, end: end }).on('error', () => res.end()).pipe(res);
    console.log(ts(), req.socket.remoteAddress, code, key, start + '-' + end);
  });
}).listen(PORT, () => console.log(ts(), 'range-iso-server on :' + PORT + ' root=' + ROOT));
