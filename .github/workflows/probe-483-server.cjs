const http = require('http'), fs = require('fs'), path = require('path');
const ux = process.argv[2], web = path.join(ux, 'web'), prefix = '/wizard-os-home/';
const { ownerRead } = require(path.join(ux, 'tools/qa-desktop-frame-fixture.cjs'));
const T = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.mjs': 'text/javascript', '.css': 'text/css', '.svg': 'image/svg+xml', '.png': 'image/png', '.json': 'application/json', '.woff2': 'font/woff2', '.webp': 'image/webp' };
const seed = `<script>if(!localStorage.qaBoot){for(const [k,v] of Object.entries(${JSON.stringify({ qaBoot: '1', 'wos.shell': 'desktop', 'wux.shell': 'desktop', 'wos.desktop-view.v1': 'ai-apps', 'wos.coached': 'true', 'wos.tour.v1': 'true', 'wos.welcome.v1': 'done', 'wos.skin': 'nebula' })}))localStorage.setItem(k,v)}</script>`;
const s = http.createServer((q, r) => {
  const p = decodeURIComponent(new URL(q.url, 'http://x').pathname);
  const send = (c, t, b) => { r.writeHead(c, { 'content-type': t, 'cache-control': 'no-store' }); r.end(b); };
  if (p === '/plain.html') return send(200, T['.html'], '<!doctype html><title>plain</title><body style="background:#223;color:#eee;font:16px system-ui;padding:80px">A page without a top bar');
  if (p === '/') { r.writeHead(302, { location: prefix }); return r.end(); }
  if (p.startsWith(prefix)) {
    const f = path.join(web, p.slice(prefix.length) || 'index.html');
    if (!f.startsWith(web) || !fs.existsSync(f) || !fs.statSync(f).isFile()) return send(404, 'text/plain', 'no');
    let b = fs.readFileSync(f); const e = path.extname(f);
    if (e === '.html') b = String(b).replace(/<head[^>]*>/i, m => m + seed);
    return send(200, T[e] || 'application/octet-stream', b);
  }
  if (q.method !== 'GET') return send(405, T['.json'], '{}');
  if (p === '/wizard/v1/pages/wizard-look/look.json') return send(404, T['.json'], '{}');
  if (p === '/wizard/v1/ui-preferences') return send(200, T['.json'], '{"migrations":{"launcher-seed-v1":true}}');
  send(200, T['.json'], JSON.stringify(ownerRead(p)));
});
s.listen(+process.argv[3] || 0, '127.0.0.1', () => console.log(s.address().port));
