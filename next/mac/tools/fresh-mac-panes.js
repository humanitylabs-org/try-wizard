// Fresh Mac check, step panes (try-wizard#468): open a setup pane in the real Mac window and say what the window sees.
// fresh-mac-check.sh sends it through the window's QA hook as `eval (<this function>)('<cmd>', '<pane>')`; it runs in
// Wizard UX's main frame and answers synchronously with a string (WKWebView's evaluateJavaScript can't wait on a
// promise), so the check opens a pane once and then asks for its status until it is ready or 20 s have passed.
//   ready            the shell's desktop host is up: {"host":bool,"onboarding":bool,"boundary":bool,"width":n}
//   refresh          reads the box's app list again (WizCore.refreshApps): 'pending' until it is read, then 'done'. The
//                    window loaded its list before the check installed Messages and the Store app, so without it the
//                    host doesn't know them yet (Thales run 51365548069: both 'not-installed').
//   open <pane>      importer, messenger, any installed app id, or phone (the phone steps, a shell page):
//                    'opening' | 'not-installed' | 'no-host' | 'no-onboarding'
//   status <pane>    JSON: found, src, sandbox, openedAt, readyMs (the app's WizardApp ready signal since the open, or
//                    null), and for a same-origin pane its own font, stylesheets and whether it drew itself.
//   close <pane>     closes the pane's window again.
// A sandboxed frame is another origin to the main frame, so its CSP refusals, styles and which of its scripts ran come
// from the app's own frame report (App/WizardQAFrames.swift, `qa frames`); fresh-mac-panes.py judges both together.
(cmd, pane) => {
  const W = window, D = document, now = () => Date.now();
  const P = W.__fmcPanes || (W.__fmcPanes = (() => {
    const seen = { frames: [], sources: [] };
    // The shell raises wizard:boundary-ready on an app's frame when the app's own script answered on this load
    // (core/browser-boundary.js); a same-origin app posts wizard:appearance:ready (core/app-client.js ready()).
    D.addEventListener('wizard:boundary-ready', e => { seen.frames.push({ el: e.target, at: now(), how: 'boundary-ready' }); }, true);
    W.addEventListener('message', e => {
      const d = e.data;
      if (d && typeof d === 'object' && (d.type === 'wizard:appearance:ready' || (d.type === 'wizard:boundary' && d.op === 'ready')))
        seen.sources.push({ src: e.source, at: now(), how: d.type === 'wizard:boundary' ? 'boundary-ready' : d.type });
    });
    return { seen, panes: {} };
  })());
  const host = W.WizDesktop && W.WizDesktop.host;
  const frames = () => Array.from(D.querySelectorAll('iframe'));
  // The phone steps' pane is a window of its own id (core/chat-onboarding.js PHONE_PANE) showing the shell page web/phone/.
  const PHONE_ID = 'wizard-phone-steps', PHONE = /\/phone\/(?:index\.html)?(?:[?#]|$)/;
  const ids = id => id === 'phone' ? [PHONE_ID] : Array.from(new Set([id, 'wizard-' + id, String(id).replace(/^wizard-/, '')]));
  const appWindows = id => (host ? host.windows() : []).filter(w => w.appId === id);
  const closeAll = id => { for (const i of ids(id)) for (const w of appWindows(i)) { try { host.close(w.id); } catch (e) {} } };
  if (cmd === 'ready') {
    return JSON.stringify({ host: !!host, onboarding: !!W.WosChatOnboarding, width: W.innerWidth,
      boundary: !!(W.WizBrowserBoundary && W.WizBrowserBoundary.enabled) });
  }
  if (cmd === 'refresh') {
    const C = W.WizCore;
    if (!C || typeof C.refreshApps !== 'function') return 'done';
    if (!P.refresh) {
      const r = P.refresh = { done: false };
      Promise.resolve(C.refreshApps()).catch(() => {}).then(() => { r.done = true; });
    }
    if (!P.refresh.done) return 'pending';
    P.refresh = null; return 'done';
  }
  if (cmd === 'open') {
    const p = P.panes[pane] = { openedAt: now(), how: '', appId: '' };
    // A window of this pane that is already open is closed first, so the check sees this load.
    if (host) closeAll(pane);
    p.before = new Set(frames());
    if (pane === 'phone') {
      const O = W.WosChatOnboarding;
      if (!O || typeof O.openPhonePane !== 'function') return 'no-onboarding';
      // The onboarding's own phone step (placeStep): the phone steps beside the chat, on their first screen.
      O.openPhonePane(); p.appId = PHONE_ID; p.how = 'onboarding phone pane'; return 'opening';
    }
    if (!host) return 'no-host';
    for (const id of ids(pane)) { if (host.openApp(id)) { p.appId = id; p.how = 'openApp ' + id; return 'opening'; } }
    return 'not-installed';
  }
  const p = P.panes[pane];
  if (cmd === 'close') {
    if (host) closeAll(pane);
    // A narrow window shows the phone steps as a docked sheet instead: its own close button.
    if (pane === 'phone') { const x = D.querySelector('.cob-dock [data-cob-dock="close"]'); if (x) x.click(); }
    return 'closed';
  }
  if (cmd !== 'status') return 'unknown ' + cmd;
  if (!p) return JSON.stringify({ found: false, why: 'never opened' });
  let f = null;
  if (p.appId && host) { const w = appWindows(p.appId).pop(); if (w) f = host.frame(w.id); }
  if (!f && pane === 'phone') f = frames().find(x => !p.before.has(x) && PHONE.test(x.getAttribute('src') || '')) || null;
  if (!f) f = frames().find(x => !p.before.has(x)) || null;
  const ms = now() - p.openedAt;
  if (!f) return JSON.stringify({ found: false, how: p.how, ms });
  const win = f.contentWindow;
  const r = P.seen.frames.find(x => x.el === f && x.at >= p.openedAt) || P.seen.sources.find(x => x.src === win && x.at >= p.openedAt);
  const out = { found: true, how: p.how, appId: p.appId, src: f.src || '', sandbox: f.getAttribute('sandbox'), openedAt: p.openedAt, ms,
    readyMs: r ? r.at - p.openedAt : null, readyHow: r ? r.how : '' };
  let doc = null; try { doc = f.contentDocument; } catch (e) { doc = null; }
  if (doc && doc.URL && doc.URL !== 'about:blank') {
    // A same-origin pane (the shell's own pages, e.g. the phone steps): the main frame can look inside it.
    out.sameOrigin = true; out.readyState = doc.readyState; out.href = doc.URL;
    try { out.font = doc.body ? win.getComputedStyle(doc.body).fontFamily : ''; } catch (e) { out.font = ''; }
    try { out.links = Array.from(doc.querySelectorAll('link[rel~="stylesheet"]')).map(l => ({ href: l.href, loaded: !!l.sheet, disabled: !!l.disabled })); } catch (e) { out.links = []; }
    try { out.sheets = Array.from(doc.styleSheets).map(s => s.href || 'inline'); } catch (e) { out.sheets = []; }
    // Its scripts ran: the phone steps drew themselves (core/phone-banner.js), or an app page has its WizardApp.
    let ran = false;
    try {
      const steps = doc.querySelector('[data-phone-steps]');
      ran = steps ? steps.children.length > 0 : !!(win.WizardApp || win.WizPhoneBanner);
    } catch (e) { ran = false; }
    out.scriptsRan = ran;
    if (ran && out.readyMs === null && doc.readyState === 'complete') { out.readyMs = ms; out.readyHow = 'drew itself'; }
  }
  return JSON.stringify(out);
}
