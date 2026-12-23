#!/usr/bin/env python3
"""The Fresh Mac check opens each setup pane and fails one that loads unstyled or dead (try-wizard#468).

Robert's fresh Mac (22 Dec 2026, Mac 0.8.91) drew the onboarding's Importer and Messages panes as unstyled, dead HTML
(WebKit refused each app's own files in its sandboxed frame, CSP 'self', fixed in 0.8.92 by #467) while the check
passed: it never opened a pane. Here:
  - the judge (next/mac/tools/fresh-mac-panes.py) on what 0.8.91 and 0.8.92 panes report;
  - the window probe (next/mac/tools/fresh-mac-panes.js), sent the way the check sends it, in a stand-in shell (node);
  - the check's own panes step, run with a stand-in window, writes one verdict and one picture per pane;
  - on macOS: the probe and the app's real frame report (App/WizardQAFrames.swift) in a real WKWebView, against an
    app whose own files are refused (FAIL) and one that loads (PASS).
"""
import http.server
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MAC = ROOT / 'next/mac'
CHECK = MAC / 'tools/fresh-mac-check.sh'
JUDGE = MAC / 'tools/fresh-mac-panes.py'
PROBE = MAC / 'tools/fresh-mac-panes.js'
HARNESS = ROOT / 'tests/fresh-mac-panes-webkit.swift'
QA_FRAMES = MAC / 'App/WizardQAFrames.swift'
APP = 'http://127.0.0.1:48023/messenger/'


def judge(pane, status, frames):
    with tempfile.TemporaryDirectory() as tmp:
        s, f = Path(tmp) / 's.json', Path(tmp) / 'f.json'
        s.write_text(json.dumps(status))
        if frames is not None:
            f.write_text(json.dumps(frames))
        p = subprocess.run([sys.executable, str(JUDGE), 'judge', pane, str(s), str(f)], capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    return p.stdout.strip()


def status(ready: 'int | None' = 1800, **kw):
    return dict({'found': True, 'how': 'openApp messenger', 'appId': 'messenger', 'src': APP,
                 'sandbox': 'allow-scripts allow-forms allow-downloads', 'openedAt': 1000, 'ms': 6000, 'readyMs': ready,
                 'readyHow': 'boundary-ready'}, **kw)


def report(font, loaded, violations=(), href=APP, scripts=(), frame_url=None):
    return {'why': 'load+3s', 'href': href, 'frameURL': frame_url or href, 'mainFrame': False, 'readyState': 'complete',
            'font': font, 'links': [{'href': APP + 'app.css', 'loaded': loaded}], 'sheets': [APP + 'app.css'] if loaded else [],
            'violations': list(violations), 'scripts': list(scripts)}


# What 0.8.91's Messages pane reported: its own app.css and app.js refused, the body in the browser's serif.
REFUSED = [{'blocked': APP + 'app.css', 'directive': 'style-src'}, {'blocked': APP + 'app.js', 'directive': 'script-src'}]
BROKEN = {'version': 1, 'reports': [report('Times', False, REFUSED)]}
GOOD = {'version': 1, 'reports': [{'href': 'http://127.0.0.1:48023/', 'mainFrame': True, 'font': 'Times', 'links': [],
                                   'violations': [{'blocked': 'http://127.0.0.1:48023/x.js', 'directive': 'script-src'}]},
                                  report('-apple-system, system-ui, sans-serif', True)]}


class Judge(unittest.TestCase):
    def test_a_0891_pane_fails_on_all_three(self):
        out = judge('messenger', status(ready=None, ms=24000), BROKEN)
        self.assertTrue(out.startswith('FAIL messenger (/messenger/): '), out)
        self.assertIn('CSP refused its own files: style-src ' + APP + 'app.css; script-src ' + APP + 'app.js', out)
        self.assertIn("unstyled: body font is the browser default (Times); its own stylesheet did not load: " + APP + 'app.css', out)
        self.assertIn('its scripts did not run within 20 s (no WizardApp ready signal after 24.0 s)', out)

    def test_a_0892_pane_passes(self):
        out = judge('messenger', status(), GOOD)   # the main frame's own report is never the pane's
        self.assertEqual(out, 'PASS messenger (/messenger/): ready in 1.8 s (boundary-ready), font '
                              '-apple-system, system-ui, sans-serif, no CSP refusal')

    def test_each_sign_alone_fails(self):
        only_csp = {'reports': [report('system-ui', True, [REFUSED[1]])]}
        self.assertIn('CSP refused its own files', judge('importer', status(), only_csp))
        self.assertIn('unstyled: body font is the browser default (Times)', judge('importer', status(), {'reports': [
            dict(report('Times', True), links=[])]}))
        self.assertIn('its own stylesheet did not load', judge('importer', status(), {'reports': [report('system-ui', False)]}))
        self.assertIn('did not run within 20 s', judge('importer', status(ready=21000), GOOD))
        # Someone else's file refused (another origin) is not the pane's own: it still passes.
        other = {'reports': [report('system-ui', True, [{'blocked': 'https://cdn.example/x.js', 'directive': 'script-src'}])]}
        self.assertTrue(judge('importer', status(), other).startswith('PASS '))

    def test_a_pane_served_from_another_folder_is_still_judged_by_its_own_report(self):
        # Asked for at /messenger/ (the frame's request), answered from another folder: still this pane's report.
        moved = {'reports': [report('Times', False, REFUSED, href='http://127.0.0.1:48023/apps/messenger/index.html',
                                    frame_url=APP)]}
        out = judge('messenger', status(), moved)
        self.assertIn('CSP refused its own files', out)
        self.assertIn('unstyled: body font is the browser default (Times)', out)
        # Another frame's report on the same origin (another open window reloading) is never judged as this pane.
        other = {'reports': [report('Times', False, REFUSED, href='http://127.0.0.1:48023/wizard-notes/')]}
        out = judge('messenger', status(), other)
        self.assertTrue(out.startswith('PASS ') and 'the frame sent no report' in out, out)

    def test_a_pane_with_no_ready_signal_whose_own_scripts_ran_is_ready(self):
        # The tester's WebKit run (PR #469): the phone steps, a shell page, came back sandboxed, sent no ready signal the
        # main frame could see, and drew its steps. Its own frame report shows its scripts ran: it is ready.
        src = 'http://127.0.0.1:48023/wizard-os-home/phone/'
        ran = [{'src': 'http://127.0.0.1:48023/wizard-os-home/core/phone-banner.js', 'ran': True, 'at': 1000 + 2400}]
        phone = status(src=src, appId='wizard-phone-steps', readyMs=None, readyHow='', ms=24000)
        out = judge('phone', phone, {'reports': [report('system-ui', True, href=src, scripts=ran)]})
        self.assertTrue(out.startswith('PASS phone (/wizard-os-home/phone/): ready in 2.4 s (its own scripts ran, '
                                       'seen inside the frame)'), out)
        self.assertIn('the phone steps (a shell page) opened sandboxed (allow-scripts allow-forms allow-downloads)', out)
        # Its scripts refused (error events only), or run only after 20 s, or another site's script: not ready.
        refused = [dict(ran[0], ran=False)]
        late = [dict(ran[0], at=1000 + 21000)]
        cdn = [dict(ran[0], src='https://cdn.example/x.js')]
        for scripts in (refused, late, cdn, []):
            out = judge('phone', phone, {'reports': [report('system-ui', True, href=src, scripts=scripts)]})
            self.assertTrue(out.startswith('FAIL ') and 'its scripts did not run within 20 s' in out, (scripts, out))

    def test_a_kit_link_the_page_disabled_itself_is_not_unstyled(self):
        # The tester's real WebKit run (PR #469): inside Wizard, core/app-client.js swapKit disables the app's bundled
        # wizard-ui.css for the shell's live one; a disabled link has no sheet and is not in document.styleSheets.
        r = report('ui-sans-serif, system-ui', True)
        r['links'].insert(0, {'href': 'http://127.0.0.1:48023/importer/wizard-ui.css', 'loaded': False, 'disabled': True})
        out = judge('importer', status(src='http://127.0.0.1:48023/importer/'), {'reports': [dict(r, href='http://127.0.0.1:48023/importer/')]})
        self.assertTrue(out.startswith('PASS importer (/importer/): ready in 1.8 s'), out)
        # The same link not loaded and not disabled is still a missing stylesheet.
        r['links'][0]['disabled'] = False
        out = judge('importer', status(src='http://127.0.0.1:48023/importer/'), {'reports': [dict(r, href='http://127.0.0.1:48023/importer/')]})
        self.assertIn('its own stylesheet did not load: http://127.0.0.1:48023/importer/wizard-ui.css', out)

    def test_an_app_build_without_the_frame_report_is_judged_by_its_ready_signal(self):
        # 0.8.91 has no frame report: its dead panes never send the ready signal, so they still fail.
        out = judge('messenger', status(ready=None, ms=24000), None)
        self.assertTrue(out.startswith('FAIL ') and 'no WizardApp ready signal' in out, out)
        out = judge('messenger', status(), None)
        self.assertTrue(out.startswith('PASS ') and 'no frame report from this app build' in out, out)

    def test_same_origin_pane_is_read_from_the_window(self):
        phone = {'found': True, 'how': 'onboarding phone pane', 'src': 'http://127.0.0.1:48023/phone/', 'sandbox': None,
                 'ms': 5000, 'readyMs': 5000, 'readyHow': 'drew itself', 'sameOrigin': True, 'font': 'system-ui',
                 'links': [{'href': 'http://127.0.0.1:48023/core/base.css', 'loaded': True}],
                 'sheets': ['http://127.0.0.1:48023/core/base.css', 'inline']}
        self.assertTrue(judge('phone', phone, {'reports': []}).startswith('PASS phone (/phone/): ready in 5.0 s'))
        dead = dict(phone, readyMs=None, font='Times', links=[{'href': 'http://127.0.0.1:48023/core/base.css', 'loaded': False}])
        out = judge('phone', dead, {'reports': []})
        self.assertIn('unstyled: body font is the browser default (Times)', out)
        self.assertIn('did not run within 20 s', out)

    def test_a_pane_that_never_opened_fails(self):
        self.assertEqual(judge('importer', {'found': False, 'how': 'openApp importer', 'ms': 24000}, None),
                         'FAIL importer: the pane did not open in the window (openApp importer)')


# A stand-in Wizard UX main frame for the probe: the desktop host opens app windows as sandboxed frames, and the
# phone steps as a same-origin frame (a shell page).
NODE_SHELL = r'''
const fs = require('fs'), vm = require('vm');
const probe = fs.readFileSync(process.argv[1], 'utf8').split('\n').filter(l => !/^ *\/\//.test(l)).join('\n');
const listeners = { doc: [], win: [] }, iframes = [];
let clock = 1000;
const frame = (src, sandbox, doc) => ({ src, contentWindow: { name: src }, getAttribute: k => k === 'src' ? src : k === 'sandbox' ? sandbox : null,
  setAttribute() {}, hasAttribute: () => false, get contentDocument() { if (!doc) throw new Error('cross-origin'); return doc; } });
const wins = [];
const host = { windows: () => wins.map(w => ({ id: w.id, appId: w.appId })), frame: id => (wins.find(w => w.id === id) || {}).f,
  close: id => { const i = wins.findIndex(w => w.id === id); if (i >= 0) { iframes.splice(iframes.indexOf(wins[i].f), 1); wins.splice(i, 1); } return true; },
  openApp: id => { if (!['messenger', 'wizard-notes'].includes(id)) return false; const f = frame('http://127.0.0.1:48023/' + id + '/', 'allow-scripts allow-forms allow-downloads');
    iframes.push(f); wins.push({ id: 'w' + wins.length + id, appId: id, f }); return true; } };
const phoneDoc = { URL: 'http://127.0.0.1:48023/phone/', readyState: 'complete', body: {},
  querySelector: s => s === '[data-phone-steps]' ? { children: [1, 2] } : null,
  querySelectorAll: () => [{ href: 'http://127.0.0.1:48023/core/base.css', sheet: {} }], styleSheets: [{ href: 'http://127.0.0.1:48023/core/base.css' }] };
let refreshed = null;
const window = { innerWidth: 1120, WizDesktop: { host }, WizBrowserBoundary: { enabled: true },
  WizCore: { refreshApps: () => new Promise(r => { refreshed = r; }) },
  WosChatOnboarding: { openPhonePane(...a) { out.phoneArgs = a.length; const f = frame('/phone/', null, phoneDoc); f.contentWindow.getComputedStyle = () => ({ fontFamily: 'system-ui' });
    iframes.push(f); wins.push({ id: 'w' + wins.length + 'phone', appId: 'wizard-phone-steps', f }); } },
  addEventListener: (t, fn) => listeners.win.push([t, fn]) };
const document = { addEventListener: (t, fn) => listeners.doc.push([t, fn]), querySelectorAll: () => iframes.slice(), querySelector: () => null };
const ctx = vm.createContext({ window, document, Date: { now: () => clock }, JSON, Array, Set, String, Error });
const out = {};
(async () => {
const ev = (cmd, pane) => vm.runInContext('(' + probe + ')(' + JSON.stringify(cmd) + ', ' + JSON.stringify(pane) + ')', ctx);
out.ready = ev('ready', '-');
// The window read its app list before the check installed the Store app: read again before any pane opens.
out.refresh1 = ev('refresh', '-');
out.refresh2 = ev('refresh', '-');
refreshed(true);
await new Promise(r => setTimeout(r, 0));
out.refresh3 = ev('refresh', '-');
out.open = ev('open', 'messenger');
clock += 1500;
// the app's own script answered: the shell raises wizard:boundary-ready on its frame
for (const [t, fn] of listeners.doc) if (t === 'wizard:boundary-ready') fn({ target: iframes[0] });
clock += 3000;
out.status = JSON.parse(ev('status', 'messenger'));
out.missing = ev('open', 'importer');
out.notes = ev('open', 'notes');  // the Store app's id as the window knows it
clock += 30000;
out.notesStatus = JSON.parse(ev('status', 'notes'));  // never answered: no ready signal
out.phone = ev('open', 'phone');
clock += 2000;
out.phoneStatus = JSON.parse(ev('status', 'phone'));
out.close = ev('close', 'messenger');
out.phoneAgain = ev('open', 'phone');   // an open phone pane is closed through the host first, then opened as the onboarding does
out.phoneWins = host.windows().filter(w => w.appId === 'wizard-phone-steps').length;
out.left = host.windows().map(w => w.appId);
out.phoneClose = ev('close', 'phone');
out.leftAfterPhone = host.windows().map(w => w.appId);
console.log(JSON.stringify(out));
})();
'''


@unittest.skipUnless(shutil.which('node'), 'node not installed')
class Probe(unittest.TestCase):
    def test_probe_in_a_stand_in_shell(self):
        p = subprocess.run(['node', '-e', NODE_SHELL, str(PROBE)], capture_output=True, text=True, timeout=60)
        self.assertEqual(p.returncode, 0, p.stderr)
        o = json.loads(p.stdout)
        self.assertEqual(json.loads(o['ready']), {'host': True, 'onboarding': True, 'width': 1120, 'boundary': True})
        self.assertEqual((o['refresh1'], o['refresh2'], o['refresh3']), ('pending', 'pending', 'done'))
        self.assertEqual(o['open'], 'opening')
        s = o['status']
        self.assertEqual((s['found'], s['appId'], s['readyMs'], s['readyHow'], s['ms']), (True, 'messenger', 1500, 'boundary-ready', 4500))
        self.assertEqual(s['sandbox'], 'allow-scripts allow-forms allow-downloads')
        self.assertNotIn('sameOrigin', s)   # a sandboxed app frame can't be read from the window
        self.assertEqual(o['missing'], 'not-installed')
        self.assertEqual(o['notes'], 'opening')
        self.assertEqual((o['notesStatus']['appId'], o['notesStatus']['readyMs']), ('wizard-notes', None))
        self.assertEqual(o['phone'], 'opening')
        ps = o['phoneStatus']
        self.assertEqual((ps['found'], ps['sameOrigin'], ps['scriptsRan'], ps['font'], ps['readyHow']), (True, True, True, 'system-ui', 'drew itself'))
        self.assertEqual((ps['appId'], o['phoneArgs']), ('wizard-phone-steps', 0))   # as the onboarding's phone step opens it
        self.assertEqual(o['close'], 'closed')
        self.assertEqual((o['phoneAgain'], o['phoneWins']), ('opening', 1))
        self.assertEqual(o['left'], ['wizard-notes', 'wizard-phone-steps'])
        self.assertEqual((o['phoneClose'], o['leftAfterPhone']), ('closed', ['wizard-notes']))


def panes_step():
    """The check's qa_eval helper and its panes step, exactly as fresh-mac-check.sh has them."""
    src = CHECK.read_text()
    h = re.search(r'^QA_EVAL=.*?^qa_eval\(\) \{.*?^\}\n', src, re.S | re.M)
    m = re.search(r'^# ---- panes ----\n(.*?)^snap 8-end\n', src, re.S | re.M)
    assert h and m, 'qa_eval or the panes step not found in fresh-mac-check.sh'
    return h.group(0) + m.group(1)


class CheckStep(unittest.TestCase):
    """The check's own panes step with a stand-in window: each pane opens, is judged, and gets its picture."""

    def run_step(self, answers):
        with tempfile.TemporaryDirectory() as tmp:
            ev = Path(tmp) / 'ev'; ev.mkdir()
            ans = Path(tmp) / 'answers.json'; ans.write_text(json.dumps(answers))
            qa_eval = Path(tmp) / 'eval.txt'
            stand_in = f'''
set -u
EV={ev}; HERE={MAC}; STORE_APP=wizard-notes; QA_EVAL={qa_eval}
result() {{ echo "RESULT $1 $2 $3"; }}
fmw_until() {{ shift 2; "$@"; }}
sleep() {{ :; }}
snap() {{ echo "SNAP $1"; touch "$EV/$1.png"; }}
qa() {{ python3 - "$1" {ans} {qa_eval} <<'PY'
import json, re, sys
cmd, answers, out = sys.argv[1:4]
a = json.load(open(answers))
if cmd.startswith('frames '):
    pane = open(answers + '.last').read()
    path = cmd.split(' ', 1)[1]
    if path.startswith('{ev}'): sys.exit()   # Thales: the app hangs writing into the runner's folder (run 51375299960)
    if pane in a.get('frames', {{}}): open(path, 'w').write(json.dumps(a['frames'][pane]))
    sys.exit()
m = re.search(r"\\('(\\w+)', '([\\w-]+)'\\)$", cmd)
if not cmd.startswith('eval ') or not m: sys.exit()
c, pane = m.groups()
if c != 'ready': open(answers + '.last', 'w').write(pane)
v = a['ready'] if c == 'ready' else a.get(c, {{}}).get(pane, '')
if isinstance(v, list):   # answers in turn: the n-th ask gets the n-th answer, then the last one
    n = a.setdefault('_asked', {{}}).get(c + pane, 0); a['_asked'][c + pane] = n + 1; json.dump(a, open(answers, 'w'))
    v = v[min(n, len(v) - 1)]
open(out, 'w').write(v if isinstance(v, str) else json.dumps(v))
PY
}}
'''
            p = subprocess.run(['bash', '-c', stand_in + panes_step()], capture_output=True, text=True, timeout=120)
            pics = sorted(x.name for x in ev.glob('9-pane-*.png'))
            saved = sorted(x.name for x in (ev / 'panes').glob('*')) if (ev / 'panes').exists() else []
        return p, pics, saved

    def answers(self, broken=()):
        ok = {'importer': 'opening', 'messenger': 'opening', 'phone': 'opening', 'wizard-notes': 'opening'}
        st = {k: status(src=f'http://127.0.0.1:48023/{k}/') for k in ok}
        fr = {k: {'reports': [dict(report('system-ui', True, href=f'http://127.0.0.1:48023/{k}/'),
                                   links=[], sheets=[])]} for k in ok}
        for k in broken:
            st[k] = status(src=f'http://127.0.0.1:48023/{k}/', readyMs=None, ms=24000)
            fr[k] = {'reports': [report('Times', False, href=f'http://127.0.0.1:48023/{k}/')]}
        return {'ready': '{"host":true}', 'refresh': {'-': 'done'}, 'open': ok, 'status': st, 'close': {k: 'closed' for k in ok}, 'frames': fr}

    def test_every_pane_passes_with_a_picture_each(self):
        p, pics, saved = self.run_step(self.answers())
        self.assertEqual(p.returncode, 0, p.stderr)
        line = [l for l in p.stdout.splitlines() if l.startswith('RESULT panes ')]
        self.assertEqual(len(line), 1, p.stdout)
        self.assertTrue(line[0].startswith('RESULT panes PASS PASS importer (/importer/): ready in 1.8 s'), line[0])
        for k in ('messenger', 'phone', 'wizard-notes'):
            self.assertIn(f'| PASS {k} ', line[0])
        self.assertEqual(pics, ['9-pane-importer.png', '9-pane-messenger.png', '9-pane-phone.png', '9-pane-wizard-notes.png'])
        self.assertIn('messenger-status.json', saved)
        self.assertIn('messenger-frames.json', saved)

    def test_a_dead_pane_fails_the_step_and_is_named_first(self):
        p, pics, _ = self.run_step(self.answers(broken=('messenger',)))
        line = [l for l in p.stdout.splitlines() if l.startswith('RESULT panes ')][0]
        self.assertTrue(line.startswith('RESULT panes FAIL FAIL messenger (/messenger/): '), line)
        self.assertIn('no WizardApp ready signal', line)
        self.assertEqual(len(pics), 4)   # every pane still has its picture

    def test_a_pane_that_does_not_open_fails_and_a_silent_hook_is_a_test_fault(self):
        a = self.answers(); a['open']['importer'] = 'not-installed'
        line = [l for l in self.run_step(a)[0].stdout.splitlines() if l.startswith('RESULT panes ')][0]
        self.assertTrue(line.startswith('RESULT panes FAIL FAIL importer: the pane could not be opened (not-installed)'), line)
        a = self.answers(); a['ready'] = ''
        line = [l for l in self.run_step(a)[0].stdout.splitlines() if l.startswith('RESULT panes ')][0]
        self.assertEqual(line, "RESULT panes TEST-FAULT the window's QA hook did not answer the pane probe")

    def test_an_app_the_window_does_not_know_yet_is_opened_after_reading_the_list_again(self):
        # Thales run 51365548069: Messages and the Store app were installed after the window read its app list, so the
        # host answered not-installed for both. The step reads the list again and opens once more.
        a = self.answers(); a['open']['messenger'] = 'not-installed'
        line = [l for l in self.run_step(a)[0].stdout.splitlines() if l.startswith('RESULT panes ')][0]
        self.assertIn('FAIL messenger: the pane could not be opened (not-installed)', line)   # still unknown: a real fail
        a = self.answers(); a['open']['messenger'] = ['not-installed', 'opening']   # known once the list is read again
        line = [l for l in self.run_step(a)[0].stdout.splitlines() if l.startswith('RESULT panes ')][0]
        self.assertTrue(line.startswith('RESULT panes PASS ') and '| PASS messenger ' in line, line)

    def test_panes_is_a_step_of_the_verdict(self):
        src = CHECK.read_text()
        self.assertIn("'install-app', 'messenger', 'panes']", src)
        self.assertIn('#   panes ', src)
        self.assertIn('panes', (MAC / 'tools/FRESH-MAC.md').read_text())


class AppPage(http.server.BaseHTTPRequestHandler):
    """The shell page and three versions of one app: refused (its own files refused on every engine), self (CSP 'self'
    only, what 0.8.91 served; WebKit with bug 316847 refuses it too) and fixed (the window's address beside 'self',
    what 0.8.92's front door sends)."""
    port = 0

    def log_message(self, format, *args):
        pass

    def send(self, body, kind, csp=None):
        b = body.encode()
        self.send_response(200); self.send_header('content-type', kind); self.send_header('content-length', str(len(b)))
        if csp:
            self.send_header('content-security-policy', csp)
        self.end_headers(); self.wfile.write(b)

    def do_GET(self):
        me = f'http://127.0.0.1:{self.port}'
        csp = {'refused': "default-src 'none'", 'self': "default-src 'self'", 'fixed': f"default-src 'self' {me}",
               'quiet': f"default-src 'self' {me}"}
        parts = self.path.strip('/').split('/')
        if self.path == '/':
            return self.send(SHELL, 'text/html')
        if len(parts) >= 1 and parts[0] in csp:
            name = parts[1] if len(parts) > 1 else ''
            if name == 'app.css':
                return self.send('body { font-family: -apple-system, Helvetica, sans-serif; }', 'text/css', csp[parts[0]])
            if name == 'kit.css':
                return self.send('body { color: #222; }', 'text/css', csp[parts[0]])
            if name == 'app.js' and parts[0] == 'quiet':   # a page that runs but sends no ready signal (the phone steps)
                return self.send("document.body.dataset.drawn = '1';", 'text/javascript', csp[parts[0]])
            if name == 'app.js':   # like core/app-client.js swapKit: the bundled kit copy is switched off, then ready
                return self.send("document.querySelector('link[href=\"kit.css\"]').disabled = true;\n"
                                 "parent.postMessage({ type: 'wizard:boundary', version: 1, op: 'ready' }, '*');",
                                 'text/javascript', csp[parts[0]])
            return self.send('<!doctype html><link rel="stylesheet" href="kit.css"><link rel="stylesheet" href="app.css">'
                             '<body>Opening your messages…<script src="app.js"></script></body>', 'text/html', csp[parts[0]])
        self.send_response(404); self.end_headers()


# A minimal Wizard UX main frame: the desktop host opens each app as a sandboxed frame (as core/browser-boundary.js
# frames every app) and raises wizard:boundary-ready on the frame when the app's own script answers.
SHELL = '''<!doctype html><body><script>
const wins = [];
window.addEventListener('message', e => { const w = wins.find(w => w.f.contentWindow === e.source);
  if (w && e.data && e.data.op === 'ready') w.f.dispatchEvent(new Event('wizard:boundary-ready')); });
window.WizDesktop = { host: {
  windows: () => wins.map(w => ({ id: w.id, appId: w.appId })),
  frame: id => (wins.find(w => w.id === id) || {}).f || null,
  close: id => { const i = wins.findIndex(w => w.id === id); if (i >= 0) { wins[i].f.remove(); wins.splice(i, 1); } return true; },
  openApp: id => { if (!['refused', 'self', 'fixed', 'quiet'].includes(id)) return false;
    const f = document.createElement('iframe'); f.setAttribute('sandbox', 'allow-scripts allow-forms allow-downloads');
    f.src = '/' + id + '/'; f.style.cssText = 'width:600px;height:400px'; document.body.appendChild(f);
    wins.push({ id: 'w-' + id, appId: id, f }); return true; } } };
</script></body>'''


@unittest.skipUnless(platform.system() == 'Darwin' and shutil.which('xcrun'), 'a real WKWebView needs macOS')
class RealWebKit(unittest.TestCase):
    """The probe and the app's frame report in a real WKWebView, judged by the check's own judge."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix='fresh-mac-panes-')
        shutil.copy(HARNESS, Path(cls.tmp) / 'main.swift')
        build = subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', str(QA_FRAMES), str(Path(cls.tmp) / 'main.swift'),
                                '-framework', 'WebKit', '-framework', 'AppKit', '-o', str(Path(cls.tmp) / 'harness')],
                               capture_output=True, text=True, timeout=600)
        if build.returncode:
            raise AssertionError('harness did not build:\n' + build.stderr[-3000:])
        cls.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), AppPage)
        AppPage.port = cls.server.server_address[1]
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown(); cls.server.server_close(); shutil.rmtree(cls.tmp, ignore_errors=True)

    def pane(self, variant):
        out = Path(self.tmp) / variant; out.mkdir(exist_ok=True)
        p = subprocess.run([str(Path(self.tmp) / 'harness'), f'http://127.0.0.1:{AppPage.port}/', str(PROBE), variant, str(out)],
                           capture_output=True, text=True, timeout=150)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        verdict = subprocess.run([sys.executable, str(JUDGE), 'judge', variant, str(out / 'status.json'), str(out / 'frames.json')],
                                 capture_output=True, text=True).stdout.strip()
        print(f'\n[{variant}] {verdict}\n  frames: {(out / "frames.json").read_text()[:1500]}', file=sys.stderr)
        return verdict

    def test_refused_own_files_fail_on_all_three(self):
        v = self.pane('refused')
        self.assertTrue(v.startswith('FAIL refused (/refused/): '), v)
        self.assertIn('CSP refused its own files', v)
        self.assertIn('unstyled: ', v)
        self.assertIn('no WizardApp ready signal', v)

    def test_a_pane_that_loads_passes(self):
        v = self.pane('fixed')
        self.assertTrue(v.startswith('PASS fixed (/fixed/): ready in '), v)
        self.assertIn('no CSP refusal', v)

    def test_a_pane_that_runs_but_sends_no_ready_signal_passes_on_its_own_scripts(self):
        v = self.pane('quiet')
        self.assertTrue(v.startswith('PASS quiet (/quiet/): ready in '), v)
        self.assertIn('(its own scripts ran, seen inside the frame)', v)

    def test_self_only_matches_this_webkit(self):
        # What 0.8.91 served. On a WebKit with bug 316847 (Robert's Mac) it fails like `refused`; a WebKit without the
        # bug loads it. Either way the verdict is one of those two, never a half-judged pane.
        v = self.pane('self')
        print(f'\nWebKit bug 316847 on this runner: {"yes" if v.startswith("FAIL") else "no"}', file=sys.stderr)
        if v.startswith('FAIL'):
            self.assertIn('CSP refused its own files', v)
            self.assertIn('no WizardApp ready signal', v)
        else:
            self.assertIn('no CSP refusal', v)


if __name__ == '__main__':
    unittest.main()
