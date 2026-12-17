#!/usr/bin/env python3
"""The Fresh Mac check sees which apps the window shows as installed (try-wizard#419, #425).

Every daily run from 6 to 17 Dec 2026 failed install-app and messenger with "installed: nothing" while the window's
installed-apps answer listed wizard-notes and messenger as running: Wizard UX answers {"wam": [...], "shell": [...]}
and the check read only apps/items/installed/data. Here the check's own install-app helpers run against a stand-in
window serving that real answer (trimmed from run 50064535487), the older shapes, and a shape nobody reads.
"""
import http.server
import json
import re
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / 'next/mac/tools/fresh-mac-check.sh'
HELPER = ROOT / 'next/mac/tools/fresh-mac-installed.py'


def app(i, status='running'):
    return {'id': i, 'name': i, 'type': 'view', 'status': status, 'source': 'standard'}


# The window's answer on Thales, 17 Dec 2026 (run 50064535487), trimmed to a few apps.
REAL = {'architecture': 'arm64',
        'wam': [app('browser'), app('connected-accounts', 'installing'), app('messenger'), app('wizard-notes'),
                app('wizard-claude', 'restarting'), app('wizard-ux')],
        'shell': [app('browser'), app('connected-accounts', 'installing'), app('messenger'), app('wizard-notes'),
                  app('wizard-claude', 'restarting')],
        'complete': True, 'unavailable': []}


def helper(answer):
    body = answer if isinstance(answer, str) else json.dumps(answer)
    p = subprocess.run(['python3', str(HELPER)], input=body, capture_output=True, text=True, timeout=30)
    return p.returncode, p.stdout.strip()


class Window:
    """Serves one installed-apps answer at the path the check asks for."""

    def __init__(self, body):
        self.body = body.encode()
        win = self

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def do_GET(self):
                ok = self.path == '/wizard-os-home/store-data/wizard/v1/installed-apps'
                b = win.body if ok else b'{}'
                self.send_response(200 if ok else 404); self.send_header('content-type', 'application/json')
                self.send_header('content-length', str(len(b))); self.end_headers(); self.wfile.write(b)

        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = 'http://127.0.0.1:%d' % self.server.server_address[1]

    def close(self):
        self.server.shutdown(); self.server.server_close()


def check_functions():
    """The install-app helpers exactly as fresh-mac-check.sh defines them (installed_ids .. not_installed)."""
    src = CHECK.read_text()
    m = re.search(r'^installed_ids\(\) \{.*?^not_installed\(\) \{.*?^\}\n', src, re.S | re.M)
    assert m, 'installed_ids/shows_installed/not_installed not found in fresh-mac-check.sh'
    return m.group(0)


def run_check(answer, script):
    body = answer if isinstance(answer, str) else json.dumps(answer)
    win = Window(body)
    try:
        with tempfile.TemporaryDirectory() as ev:
            prog = ('set -u\nU=%s\nEV=%s\nHERE=%s\nresult() { echo "RESULT $1 $2 $3"; }\n%s\n%s\n'
                    % (win.url, ev, ROOT / 'next/mac', check_functions(), script))
            p = subprocess.run(['bash', '-c', prog], capture_output=True, text=True, timeout=60)
            saved = (Path(ev) / 'installed-apps.json').read_text()
        return p.stdout.strip(), saved
    finally:
        win.close()


class InstalledApps(unittest.TestCase):
    def test_real_window_answer(self):
        code, out = helper(REAL)
        self.assertEqual(code, 0)
        self.assertEqual(out.split(), ['browser', 'messenger', 'wizard-notes', 'wizard-claude'])   # installing skipped

    def test_older_shapes_still_read(self):
        self.assertEqual(helper([app('messenger')]), (0, 'messenger'))
        self.assertEqual(helper({'apps': [{'app_id': 'wizard-notes'}]}), (0, 'wizard-notes'))
        self.assertEqual(helper({'installed': ['messenger', 'wizard-notes']}), (0, 'messenger wizard-notes'))
        self.assertEqual(helper({'shell': []}), (0, ''))   # a real empty list: nothing installed (a FAIL)

    def test_unreadable_answer_is_not_nothing(self):
        self.assertEqual(helper({'architecture': 'arm64', 'complete': True}), (3, 'shape'))
        self.assertEqual(helper('<html>502</html>'), (3, 'shape'))

    def test_check_sees_messenger_and_store_app(self):
        out, saved = run_check(REAL, 'shows_installed messenger && echo YES-messenger\n'
                                     'shows_installed wizard-notes && echo YES-notes\n'
                                     'shows_installed notes || echo NO-notes\n'                 # whole ids only
                                     'shows_installed connected-accounts || echo NO-installing\n')
        self.assertEqual(out.split('\n'), ['YES-messenger', 'YES-notes', 'NO-notes', 'NO-installing'])
        self.assertEqual(json.loads(saved), REAL)   # the evidence keeps the window's answer

    def test_missing_app_fails_and_unreadable_is_test_fault(self):
        missing = {'shell': [app('browser')], 'wam': [app('browser')]}
        out, _ = run_check(missing, 'shows_installed messenger || not_installed messenger "Messenger is not installed"')
        self.assertEqual(out, 'RESULT messenger FAIL Messenger is not installed')
        out, _ = run_check({'architecture': 'arm64'},
                           'shows_installed messenger || not_installed messenger "Messenger is not installed"')
        self.assertTrue(out.startswith('RESULT messenger TEST-FAULT '), out)


if __name__ == '__main__':
    unittest.main()
