#!/usr/bin/env python3
"""The Fresh Mac check waits like a person (try-wizard#387).

r5 on 6 Dec 2026 typed the Wizard's name while setup was still restarting after its update, never retried, and failed
the run on its own timing. next/mac/tools/fresh-mac-wait.sh is what every step now waits with. Here it runs against a
fake setup page on this machine that restarts slowly in the middle of the name step: down, up for a moment while it
refuses the name, down again, then up for good. The step must wait it out and save the name; a page that never comes
up must still time out (a real failure), and a field the window never shows must not hang the step.
"""
import http.server
import json
import os
import socket
import subprocess
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WAIT = ROOT / 'next/mac/tools/fresh-mac-wait.sh'


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


class FakeSetup:
    """A setup page that goes up and down on a timeline: [(seconds from start, 'down' | 'busy' | 'up'), ...].
    busy: /api/state answers 200 but POST /api/name gets 502 (restarting); up: everything works."""

    def __init__(self, port, timeline):
        self.port, self.timeline, self.name, self.posts = port, timeline, '', []
        self.t0 = time.time(); self.server = None; self.stop = False
        self.thread = threading.Thread(target=self.run, daemon=True); self.thread.start()

    def phase(self):
        now, cur = time.time() - self.t0, 'down'
        for at, what in self.timeline:
            if now >= at:
                cur = what
        return cur

    def handler(self):
        fake = self

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def reply(self, code, obj):
                b = json.dumps(obj).encode()
                self.send_response(code); self.send_header('content-type', 'application/json')
                self.send_header('content-length', str(len(b))); self.end_headers(); self.wfile.write(b)

            def do_GET(self):
                if self.path == '/api/state':
                    return self.reply(200, {'name': fake.name, 'step': 'name'})
                self.reply(404, {})

            def do_POST(self):
                body = self.rfile.read(int(self.headers.get('content-length') or 0))
                fake.posts.append((round(time.time() - fake.t0, 1), fake.phase()))
                if fake.phase() != 'up':
                    return self.reply(502, {'error': 'setup is restarting'})
                fake.name = json.loads(body or b'{}').get('name', '')
                self.reply(200, {'name': fake.name})
        return H

    def run(self):
        while not self.stop:
            if self.phase() != 'down' and self.server is None:
                self.server = http.server.ThreadingHTTPServer(('127.0.0.1', self.port), self.handler())
                self.server.timeout = 0.1
            if self.phase() == 'down' and self.server is not None:
                self.server.server_close(); self.server = None
            if self.server is not None:
                self.server.handle_request()
            else:
                time.sleep(0.05)
        if self.server is not None:
            self.server.server_close()

    def close(self):
        self.stop = True; self.thread.join(5)


def run_bash(port, script, **env):
    e = dict(os.environ, B=f'http://127.0.0.1:{port}', FMW_SETTLE='0.5', FMW_POLL='0.3', **env)
    return subprocess.run(['bash', '-c', f'. {WAIT}\n{script}'], capture_output=True, text=True, env=e, timeout=120)


class FreshMacWait(unittest.TestCase):
    def test_a_slow_setup_restart_is_waited_out_and_the_name_saves(self):
        port = free_port()
        # down 0-2s, up-but-restarting 2-4s (state 200, name refused), down 4-7s, then up for good.
        fake = FakeSetup(port, [(0, 'down'), (2, 'busy'), (4, 'down'), (7, 'up')])
        try:
            r = run_bash(port, 'fmw_post 60 /api/name \'{"name":"Merlin"}\' /dev/null; echo "rc=$? tries=$FMW_TRIES code=$FMW_CODE waited=$FMW_WAITED"')
        finally:
            fake.close()
        self.assertIn('rc=0', r.stdout, r.stdout + r.stderr)
        self.assertIn('code=200', r.stdout)
        self.assertEqual(fake.name, 'Merlin')
        self.assertGreaterEqual(int(r.stdout.split('waited=')[1].split()[0]), 6, r.stdout)
        # It never typed the name while the page was down, and the save landed only once the page was up for good.
        self.assertEqual(fake.posts[-1][1], 'up', fake.posts)

    def test_acting_once_without_waiting_would_have_failed(self):
        # The same restart, with the old one-shot POST right after the page first answers: refused (the r5 failure).
        port = free_port()
        fake = FakeSetup(port, [(0, 'down'), (1, 'busy'), (4, 'down'), (7, 'up')])
        try:
            r = run_bash(port, 'until curl -fsS -m 2 -o /dev/null "$B/api/state"; do sleep 0.2; done\n'
                               'curl -s -o /dev/null -w "code=%{http_code}" -XPOST "$B/api/name" -d \'{"name":"Merlin"}\'')
        finally:
            fake.close()
        self.assertIn('code=502', r.stdout)
        self.assertEqual(fake.name, '')

    def test_a_page_that_never_comes_up_still_times_out(self):
        port = free_port()  # nothing listens
        t = time.time()
        r = run_bash(port, 'fmw_post 4 /api/name \'{"name":"Merlin"}\' /dev/null; echo "rc=$? tries=$FMW_TRIES"')
        self.assertIn('rc=1 tries=0', r.stdout, r.stdout + r.stderr)
        self.assertLess(time.time() - t, 30)

    def test_a_page_that_never_takes_the_name_is_a_product_failure(self):
        port = free_port()
        fake = FakeSetup(port, [(0, 'busy')])
        try:
            r = run_bash(port, 'fmw_post 5 /api/name \'{"name":"Merlin"}\' /dev/null; echo "rc=$? code=$FMW_CODE"')
        finally:
            fake.close()
        self.assertIn('rc=3 code=502', r.stdout, r.stdout + r.stderr)
        self.assertGreater(len(fake.posts), 1)  # it retried before deciding

    def test_waits_for_the_field_then_goes_on_after_the_grace(self):
        port = free_port()
        fake = FakeSetup(port, [(0, 'up')])
        flag = Path(os.environ.get('TMPDIR', '/tmp')) / f'fmw-field-{port}'
        try:
            # Field hidden for ~2s, then shown: the step waits for it.
            flag.unlink(missing_ok=True)
            threading.Timer(2, flag.touch).start()
            check = f'f() {{ [ -e {flag} ]; }}; FMW_FIELD_CHECK=f; '
            r = run_bash(port, check + 'fmw_wait_ready 30 name; echo "rc=$? seen=$FMW_FIELD_SEEN waited=$FMW_WAITED"')
            self.assertIn('rc=0 seen=yes', r.stdout, r.stdout + r.stderr)
            self.assertGreaterEqual(int(r.stdout.split('waited=')[1]), 1)
            # Never shown (another screen first): it acts after FMW_FIELD_GRACE instead of hanging to the time limit.
            r = run_bash(port, 'f() { return 1; }; FMW_FIELD_CHECK=f; fmw_wait_ready 60 name; echo "rc=$? seen=$FMW_FIELD_SEEN waited=$FMW_WAITED"',
                         FMW_FIELD_GRACE='2')
            self.assertIn('rc=0 seen=no', r.stdout, r.stdout + r.stderr)
            self.assertLess(int(r.stdout.split('waited=')[1]), 20)
            # The window can't tell (QA hook silent): the API alone decides.
            r = run_bash(port, 'f() { return 2; }; FMW_FIELD_CHECK=f; fmw_wait_ready 10 name; echo "rc=$? seen=$FMW_FIELD_SEEN"')
            self.assertIn('rc=0 seen=unknown', r.stdout)
        finally:
            fake.close(); flag.unlink(missing_ok=True)


if __name__ == '__main__':
    unittest.main()
