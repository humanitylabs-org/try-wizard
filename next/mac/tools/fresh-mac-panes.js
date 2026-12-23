// Fresh Mac check, step panes (try-wizard#468): open a setup pane in the real Mac window and say what the window sees.
// fresh-mac-check.sh sends it through the window's QA hook as `eval (<this function>)('<cmd>', '<pane>')`; it runs in
// Wizard UX's main frame and answers synchronously with a string (WKWebView's evaluateJavaScript can't wait on a
// promise), so the check opens a pane once and then asks for its status until it is ready or 20 s have passed.
//   ready            the shell's desktop host is up: {"host":bool,"onboarding":bool,"boundary":bool,"width":n}
//   open <pane>      importer, messenger, any installed app id, or phone (the phone steps, a shell page):
//                    'opening' | 'not-installed' | 'no-host' | 'no-onboarding'
//   status <pane>    JSON: found, src, sandbox, readyMs (the app's WizardApp ready signal since the open, or null),
//                    and for a same-origin pane (the phone steps) its own font, stylesheets and readiness.
//   close <pane>     closes the pane's window again.
// A sandboxed app frame is another origin to the main frame, so its CSP refusals and styles come from the app's own
// frame report (App/WizardQAFrames.swift, `qa frames`); fresh-mac-panes.py judges both together.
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
  const ids = id => Array.from(new Set([id, 'wizard-' + id, String(id).replace(/^wizard-/, '')]));
  const appWindows = id => (host ? host.windows() : []).filter(w => w.appId === id);
  const PHONE = /\/phone\/(?:[?#]|$)/;
  if (cmd === 'ready') {
    return JSON.stringify({ host: !!host, onboarding: !!W.WosChatOnboarding, width: W.innerWidth,
      boundary: !!(W.WizBrowserBoundary && W.WizBrowserBoundary.enabled) });
  }
  if (cmd === 'open') {
    const p = P.panes[pane] = { openedAt: now(), how: '', appId: '' };
    if (pane === 'phone') {
      const O = W.WosChatOnboarding;
      if (!O || typeof O.openPhonePane !== 'function') return 'no-onboarding';
      for (const f of frames()) if (PHONE.test(f.getAttribute('src') || '')) f.setAttribute('data-fmc-old', '1');
      p.before = new Set(frames());
      O.openPhonePane({ another: true }); p.how = 'onboarding phone pane'; return 'opening';
    }
    if (!host) return 'no-host';
    // A window of this app that is already open is closed first, so the check sees this load's ready signal.
    for (const id of ids(pane)) for (const w of appWindows(id)) { try { host.close(w.id); } catch (e) {} }
    p.before = new Set(frames());
    for (const id of ids(pane)) { if (host.openApp(id)) { p.appId = id; p.how = 'openApp ' + id; return 'opening'; } }
    return 'not-installed';
  }
  const p = P.panes[pane];
  if (cmd === 'close') {
    if (p && p.appId && host) for (const w of appWindows(p.appId)) { try { host.close(w.id); } catch (e) {} }
    if (pane === 'phone') { try { W.WosChatOnboarding._closeDock && W.WosChatOnboarding._closeDock(); } catch (e) {} }
    return 'closed';
  }
  if (cmd !== 'status') return 'unknown ' + cmd;
  if (!p) return JSON.stringify({ found: false, why: 'never opened' });
  let f = null;
  if (p.appId && host) { const w = appWindows(p.appId).pop(); if (w) f = host.frame(w.id); }
  if (!f && pane === 'phone') {
    const all = frames().filter(x => PHONE.test(x.getAttribute('src') || ''));
    f = all.find(x => !p.before.has(x)) || all.find(x => !x.hasAttribute('data-fmc-old')) || all.pop() || null;
  }
  if (!f) f = frames().find(x => !p.before.has(x)) || null;
  const ms = now() - p.openedAt;
  if (!f) return JSON.stringify({ found: false, how: p.how, ms });
  const win = f.contentWindow;
  const r = P.seen.frames.find(x => x.el === f && x.at >= p.openedAt) || P.seen.sources.find(x => x.src === win && x.at >= p.openedAt);
  const out = { found: true, how: p.how, appId: p.appId, src: f.src || '', sandbox: f.getAttribute('sandbox'), ms,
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
