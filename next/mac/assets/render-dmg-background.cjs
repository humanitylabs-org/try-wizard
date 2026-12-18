// Renders the DMG window background (next/mac/assets/dmg/background.png + background@2x.png): the classic drag to
// Applications window (Miguel, 18 Dec 2026). A calm, light surface with a soft UV glow, the hat and WizardOS wordmark
// at the top, a gentle arrow from WizardOS.app (left) to the Applications shortcut (right) and one line, "Drag
// WizardOS to Applications". Finder draws the real icons and their labels on top. With a custom background Finder
// draws the window as in Light Mode and the labels in black, in Dark Mode too, so the icons sit on a light area and
// the picture reads the same in both appearances. The layout numbers below must match next/mac/tools/dmg-window.sh
// (next/mac/Tests/test_dmg_layout.py checks it).
// Usage (repo root): NODE_PATH=<dir with playwright> WIZARD_ICON_BROWSER=/usr/bin/chromium \
//   DMG_FONT=<wizard-ux>/web/brand/fonts/inter-var-latin.woff2 node next/mac/assets/render-dmg-background.cjs [preview.png]
// With a preview path it also writes a picture of the intended window: the background with the app icon, a folder
// standing in for Finder's Applications icon and black labels composited at their positions (Finder itself can't
// be run off a Mac).
const { chromium } = require('playwright'); const fs = require('fs'); const path = require('path'); const crypto = require('crypto');
const BRAND = path.join(__dirname, 'brand'); const OUT = path.join(__dirname, 'dmg');
const b64 = f => 'data:image/png;base64,' + fs.readFileSync(f).toString('base64');
const mark = b64(path.join(BRAND, 'wizard-mark-purple.png'));
const appIcon = b64(process.env.DMG_APP_ICON || path.join(BRAND, 'pwa', 'wizard-icon-256.png'));
const font = process.env.DMG_FONT ? 'data:font/woff2;base64,' + fs.readFileSync(process.env.DMG_FONT).toString('base64') : '';
// LAYOUT (points): window content size, icon size, the two icon centres. Keep in step with dmg-window.sh.
const W = 640, H = 400, ICON = 128, APP_X = 160, APPS_X = 480, ROW_Y = 190;
const html = `<html><head><style>${font ? `@font-face{font-family:Brand;src:url(${font}) format('woff2');font-weight:100 900}` : ''}</style></head>
<body style="margin:0"><canvas id=c></canvas><script>
const UV='#7A5CFF', INK='#1B1530', MUTED='#5E5878', F='${font ? 'Brand, ' : ''}-apple-system, Helvetica, Arial, sans-serif';
async function img(src){ const im=new Image(); im.src=src; await im.decode(); return im; }
window.bg=async(S, preview)=>{
 await document.fonts.load('600 20px Brand').catch(()=>{}); await document.fonts.ready;
 const hat=await img('${mark}');
 const c=document.getElementById('c'); c.width=${W}*S; c.height=${H}*S; const x=c.getContext('2d'); x.scale(S,S);
 // Light, calm surface: near-white with the faintest lavender, so black labels read in Light and Dark Mode alike.
 const g=x.createLinearGradient(0,0,0,${H}); g.addColorStop(0,'#F6F4FD'); g.addColorStop(1,'#FFFFFF');
 x.fillStyle=g; x.fillRect(0,0,${W},${H});
 // Two soft UV glows behind the icons (the app icon's light), very low so it stays calm.
 for (const gx of [${APP_X}, ${APPS_X}]) {
   const r=x.createRadialGradient(gx,${ROW_Y},0,gx,${ROW_Y},140); r.addColorStop(0,'rgba(122,92,255,0.13)'); r.addColorStop(1,'rgba(122,92,255,0)');
   x.fillStyle=r; x.fillRect(0,0,${W},${H}); }
 // Hat + WizardOS, centred at the top.
 x.font='600 22px '+F; x.textBaseline='middle';
 const word='WizardOS', ww=x.measureText(word).width, mh=30, mw=mh*hat.width/hat.height, gap=10;
 const left=(${W}-(mw+gap+ww))/2, ty=54;
 x.drawImage(hat,left,ty-mh/2-1,mw,mh);
 x.fillStyle=INK; x.fillText(word,left+mw+gap,ty+1);
 // Arrow from the app to Applications: a soft line with a rounded head, centred on the icon row.
 const ax0=${APP_X}+${ICON}/2+34, ax1=${APPS_X}-${ICON}/2-34, ay=${ROW_Y};
 const lg=x.createLinearGradient(ax0,0,ax1,0); lg.addColorStop(0,'rgba(122,92,255,0.45)'); lg.addColorStop(1,'rgba(122,92,255,0.95)');
 x.strokeStyle=lg; x.lineWidth=3; x.lineCap='round'; x.lineJoin='round';
 x.beginPath(); x.moveTo(ax0,ay); x.lineTo(ax1-1,ay); x.stroke();
 x.strokeStyle=UV; x.beginPath(); x.moveTo(ax1-11,ay-10); x.lineTo(ax1,ay); x.lineTo(ax1-11,ay+10); x.stroke();
 // The one instruction, well below the labels.
 x.textAlign='center'; x.fillStyle=MUTED; x.font='500 15px '+F;
 x.fillText('Drag WizardOS to Applications', ${W}/2, 334);
 x.textAlign='left';
 if (preview) {
   // The intended window: Finder draws these. App icon, a folder standing in for Applications, black 13 pt labels.
   const ai=await img('${appIcon}');
   x.drawImage(ai, ${APP_X}-${ICON}/2, ${ROW_Y}-${ICON}/2, ${ICON}, ${ICON});
   const fx=${APPS_X}-${ICON}/2+6, fy=${ROW_Y}-${ICON}/2+18, fw=${ICON}-12, fh=${ICON}-34;
   x.fillStyle='#5BA8E8'; x.beginPath(); x.roundRect(fx,fy,fw*0.42,18,5); x.fill();
   const fg=x.createLinearGradient(0,fy+8,0,fy+fh); fg.addColorStop(0,'#8CCBF7'); fg.addColorStop(1,'#5FB0EE');
   x.fillStyle=fg; x.beginPath(); x.roundRect(fx,fy+9,fw,fh-9,8); x.fill();
   x.strokeStyle='rgba(30,90,150,0.55)'; x.lineWidth=5; x.lineCap='round';
   const cx=${APPS_X}, cy=fy+9+(fh-9)/2;
   x.beginPath(); x.moveTo(cx-14,cy+16); x.lineTo(cx,cy-16); x.lineTo(cx+14,cy+16); x.moveTo(cx-8,cy+6); x.lineTo(cx+8,cy+6); x.stroke();
   x.fillStyle='#000'; x.font='13px -apple-system, Helvetica, Arial, sans-serif'; x.textAlign='center'; x.textBaseline='top';
   x.fillText('WizardOS', ${APP_X}, ${ROW_Y}+${ICON}/2+6); x.fillText('Applications', ${APPS_X}, ${ROW_Y}+${ICON}/2+6);
 }
 return c.toDataURL('image/png');};
</script></body></html>`;
(async () => {
  const b = await chromium.launch(process.env.WIZARD_ICON_BROWSER ? { executablePath: process.env.WIZARD_ICON_BROWSER } : { channel: 'chrome' });
  const p = await b.newPage(); await p.setContent(html);
  fs.mkdirSync(OUT, { recursive: true });
  const sums = {};
  for (const [S, name] of [[1, 'background.png'], [2, 'background@2x.png']]) {
    const d = await p.evaluate(S => bg(S, false), S); const buf = Buffer.from(d.split(',')[1], 'base64');
    fs.writeFileSync(path.join(OUT, name), buf); sums[name] = crypto.createHash('sha256').update(buf).digest('hex');
  }
  const preview = process.argv[2];
  if (preview) {
    const d = await p.evaluate(() => bg(2, true));
    fs.mkdirSync(path.dirname(preview), { recursive: true });
    fs.writeFileSync(preview, Buffer.from(d.split(',')[1], 'base64'));
    sums.preview = preview;
  }
  await b.close();
  console.log(JSON.stringify(sums, null, 2)); console.log('DMG_BACKGROUND_OK');
})();
