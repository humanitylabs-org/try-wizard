// Renders the DMG window background (next/mac/assets/dmg/background.png + background@2x.png) from the brand
// assets: a dark Void/UV band with the white-to-UV hat (the app icon's look, render-mac-icon.cjs) over a near-white
// area where Finder draws the icons. Finder always draws icon labels in black on a custom background (Dark Mode
// too), so the icons must sit on the light part. Finder draws the real icons on top; this picture only holds the
// title, the hint and the arrow. The layout numbers below must match next/mac/tools/dmg-layout.sh
// (next/mac/Tests/test_dmg_layout.py checks it).
// Usage (repo root): NODE_PATH=<dir with playwright> WIZARD_ICON_BROWSER=/usr/bin/chromium \
//   DMG_FONT=<wizard-ux>/web/brand/fonts/inter-var-latin.woff2 node next/mac/assets/render-dmg-background.cjs
const { chromium } = require('playwright'); const fs = require('fs'); const path = require('path'); const crypto = require('crypto');
const BRAND = path.join(__dirname, 'brand'); const OUT = path.join(__dirname, 'dmg');
const mark = 'data:image/png;base64,' + fs.readFileSync(path.join(BRAND, 'wizard-mark-white.png')).toString('base64');
const font = process.env.DMG_FONT ? 'data:font/woff2;base64,' + fs.readFileSync(process.env.DMG_FONT).toString('base64') : '';
// LAYOUT (points): window content size, icon size, Install WizardOS.pkg centre. Keep in step with dmg-layout.sh.
const W = 660, H = 440, ICON = 96, PKG_X = 170, PKG_Y = 220;
const BAND = 96;
const html = `<html><head><style>${font ? `@font-face{font-family:Brand;src:url(${font}) format('woff2');font-weight:100 900}` : ''}</style></head>
<body style="margin:0"><canvas id=c></canvas><script>
const UV='#7A5CFF', VOID='#0B0A10', F='${font ? 'Brand, ' : ''}Helvetica, Arial, sans-serif';
window.bg=async(S)=>{
 await document.fonts.load('700 20px Brand').catch(()=>{}); await document.fonts.ready;
 const im=new Image(); im.src='${mark}'; await im.decode();
 const c=document.getElementById('c'); c.width=${W}*S; c.height=${H}*S; const x=c.getContext('2d'); x.scale(S,S);
 // Light area (Finder fills any extra window space with white, so it fades to white).
 const lw=x.createLinearGradient(0,${BAND},0,${H}); lw.addColorStop(0,'#F1EEFB'); lw.addColorStop(0.55,'#FAF9FE'); lw.addColorStop(1,'#FFFFFF');
 x.fillStyle=lw; x.fillRect(0,0,${W},${H});
 // Brand band: Void, UV glows and the app icon's dot grid.
 x.fillStyle=VOID; x.fillRect(0,0,${W},${BAND});
 x.save(); x.beginPath(); x.rect(0,0,${W},${BAND}); x.clip();
 for (const [gx,gr,ga] of [[70,300,0.55],[600,260,0.22]]) {
   const rg=x.createRadialGradient(gx,${BAND}*0.6,0,gx,${BAND}*0.6,gr); rg.addColorStop(0,'rgba(122,92,255,'+ga+')'); rg.addColorStop(1,'rgba(122,92,255,0)');
   x.fillStyle=rg; x.fillRect(0,0,${W},${BAND}); }
 x.fillStyle='rgba(122,92,255,0.28)'; for(let i=12;i<${W};i+=24)for(let j=12;j<${BAND};j+=24){x.beginPath();x.arc(i,j,1,0,7);x.fill();}
 x.restore();
 const edge=x.createLinearGradient(0,0,${W},0); edge.addColorStop(0,'rgba(122,92,255,0.95)'); edge.addColorStop(1,'rgba(122,92,255,0.25)');
 x.fillStyle=edge; x.fillRect(0,${BAND}-2,${W},2);
 // Hat, white to UV as on the app icon; wordmark beside it.
 const mh=58, mw=mh*im.width/im.height, mx=36, my=(${BAND}-mh)/2;
 const o=document.createElement('canvas'); o.width=${W}*S; o.height=${BAND}*S; const ox=o.getContext('2d'); ox.scale(S,S);
 ox.drawImage(im,mx,my,mw,mh); ox.globalCompositeOperation='source-in';
 const lg=ox.createLinearGradient(0,my,0,my+mh); lg.addColorStop(0,'#FFFFFF'); lg.addColorStop(1,UV); ox.fillStyle=lg; ox.fillRect(0,0,${W},${BAND});
 x.drawImage(o,0,0,${W},${BAND});
 const tx=mx+mw+16; x.textBaseline='alphabetic';
 x.fillStyle='#FFFFFF'; x.font='700 26px '+F; x.fillText('WizardOS',tx,${BAND}/2+2);
 x.fillStyle='#C9C0FF'; x.font='500 13px '+F; x.fillText('for Mac',tx,${BAND}/2+21);
 // Hint to the right of Install WizardOS (Finder centres the icon on PKG_X, PKG_Y).
 const hx=338;
 x.fillStyle='#17112F'; x.font='700 22px '+F; x.fillText('Double-click',hx,${PKG_Y}-10); x.fillText('Install WizardOS',hx,${PKG_Y}+18);
 x.fillStyle='#4F4870'; x.font='500 13px '+F; x.fillText('Then click Continue and Install.',hx,${PKG_Y}+44); x.fillText('No admin password needed.',hx,${PKG_Y}+62);
 // Arrow from the hint to the icon: a gentle arc with a filled head along its end tangent.
 const sx=hx-16, sy=${PKG_Y}-12, cx=(sx+${PKG_X}+${ICON}/2)/2+4, cy=${PKG_Y}-36, ex=${PKG_X}+${ICON}/2+22, ey=${PKG_Y}-4;
 x.strokeStyle=UV; x.fillStyle=UV; x.lineWidth=3.5; x.lineCap='round';
 const a=Math.atan2(ey-cy,ex-cx), hl=13, hw=8, bx=ex-Math.cos(a)*hl, by=ey-Math.sin(a)*hl;
 x.beginPath(); x.moveTo(sx,sy); x.quadraticCurveTo(cx,cy,bx,by); x.stroke();
 x.beginPath(); x.moveTo(ex,ey); x.lineTo(bx+Math.sin(a)*hw,by-Math.cos(a)*hw); x.lineTo(bx-Math.sin(a)*hw,by+Math.cos(a)*hw); x.closePath(); x.fill();
 return c.toDataURL('image/png');};
</script></body></html>`;
(async () => {
  const b = await chromium.launch(process.env.WIZARD_ICON_BROWSER ? { executablePath: process.env.WIZARD_ICON_BROWSER } : { channel: 'chrome' });
  const p = await b.newPage(); await p.setContent(html);
  fs.mkdirSync(OUT, { recursive: true });
  const sums = {};
  for (const [S, name] of [[1, 'background.png'], [2, 'background@2x.png']]) {
    const d = await p.evaluate(S => bg(S), S); const buf = Buffer.from(d.split(',')[1], 'base64');
    fs.writeFileSync(path.join(OUT, name), buf); sums[name] = crypto.createHash('sha256').update(buf).digest('hex');
  }
  await b.close();
  console.log(JSON.stringify(sums, null, 2)); console.log('DMG_BACKGROUND_OK');
})();
