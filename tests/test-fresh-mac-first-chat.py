#!/usr/bin/env python3
"""The Fresh Mac check reaches a real first chat (try-wizard#425).

- brain: a Claude subscription sign-in (`claude setup-token`, sk-ant-oat...) goes through setup's Claude sign-in
  hand-over (/api/brain/claude/token), an API key through "Use an API key" (/api/brain), nothing is BLOCKED.
- chat: after Start chatting, one message goes into the first chat the way Wizard UX sends it (Agent Service run with
  the shell token) and only a completed run with a real reply passes; a "Needs retry" run (wizard-agent-service#964)
  or Hermes's own error text is a FAIL that says why. Here against a fake Agent Service on Linux, and the check
  script's own chat_send carries the helper into the "guest" (a stand-in qa-guest.sh) intact.
"""
import http.server
import json
import os
import re
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / 'next/mac/tools/fresh-mac-first-chat.py'
CHECK = ROOT / 'next/mac/tools/fresh-mac-check.sh'
OAT = 'sk-ant-oat01-' + 'x' * 20


class FakeUsage:
    """Anthropic's messages API as the rotation asks it: per token, a status code and how much is used."""

    def __init__(self, answers):
        self.answers, self.asked = answers, []
        svc = self

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_POST(self):
                self.rfile.read(int(self.headers['Content-Length']))
                tok = self.headers['Authorization'].split(' ', 1)[1]
                svc.asked.append(tok)
                code, used = svc.answers.get(tok, (401, None))
                self.send_response(code)
                if used is not None:
                    self.send_header('anthropic-ratelimit-unified-7d-utilization', str(used))
                    self.send_header('anthropic-ratelimit-unified-status', 'allowed' if used < 1 else 'rejected')
                self.send_header('Content-Length', '2')
                self.end_headers()
                self.wfile.write(b'{}')

        self.httpd = http.server.HTTPServer(('127.0.0.1', 0), H)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.url = f'http://127.0.0.1:{self.httpd.server_port}/v1/messages'

    def close(self):
        self.httpd.shutdown()


def brain(**env):
    clean = {k: v for k, v in os.environ.items() if not k.startswith('WIZARD_QA_')}
    if 'WIZARD_QA_ANTHROPIC_PROBE_URL' not in env and 'oat' in env.get('WIZARD_QA_ANTHROPIC_KEY', ''):
        fake = FakeUsage({t: (200, 0.1) for t in env['WIZARD_QA_ANTHROPIC_KEY'].split()})
        try:
            return brain(WIZARD_QA_ANTHROPIC_PROBE_URL=fake.url, **env)
        finally:
            fake.close()
    r = subprocess.run(['python3', str(HELPER), 'brain-request'], env={**clean, **env}, capture_output=True, text=True)
    return r.returncode, (json.loads(r.stdout) if r.stdout.strip() else None)


class BrainRequest(unittest.TestCase):
    def test_a_claude_setup_token_uses_the_claude_sign_in_hand_over(self):
        rc, req = brain(WIZARD_QA_ANTHROPIC_KEY=OAT)
        self.assertEqual((rc, req['path'], req['body']), (0, '/api/brain/claude/token', {'token': OAT}))
        self.assertIn('Claude sign-in', req['how'])

    def test_an_api_key_still_uses_use_an_api_key(self):
        rc, req = brain(WIZARD_QA_ANTHROPIC_KEY='sk-ant-api03-key')
        self.assertEqual(req, {'path': '/api/brain', 'how': 'API key (Anthropic)',
                               'body': {'kind': 'apikey', 'provider': 'anthropic', 'key': 'sk-ant-api03-key'}})
        rc, req = brain(WIZARD_QA_OPENROUTER_KEY='sk-or-key')
        self.assertEqual(req['body']['provider'], 'openrouter')

    def test_several_sign_ins_use_the_one_with_most_usage_left(self):
        a, b, c, d = (OAT + n for n in 'abcd')
        fake = FakeUsage({a: (200, 0.9), b: (429, 1.0), c: (200, 0.2), d: (401, None)})
        try:
            rc, req = brain(WIZARD_QA_ANTHROPIC_KEY=f'{a}\n{b}\n{c}\n{d}\n', WIZARD_QA_ANTHROPIC_PROBE_URL=fake.url)
        finally:
            fake.close()
        self.assertEqual((rc, req['body']), (0, {'token': c}))
        self.assertIn('of 4', req['how'])
        self.assertEqual(sorted(fake.asked), sorted([a, b, c, d]))

    def test_a_used_up_or_cancelled_account_is_skipped(self):
        a, b = OAT + 'a', OAT + 'b'
        fake = FakeUsage({a: (429, 1.0), b: (200, 0.95)})
        try:
            rc, req = brain(WIZARD_QA_ANTHROPIC_KEY=f'{a}\n{b}', WIZARD_QA_ANTHROPIC_PROBE_URL=fake.url)
        finally:
            fake.close()
        self.assertEqual((rc, req['body']), (0, {'token': b}))

    def test_every_sign_in_refused_is_exit_3(self):
        a, b = OAT + 'a', OAT + 'b'
        fake = FakeUsage({a: (429, 1.0), b: (401, None)})
        try:
            self.assertEqual(brain(WIZARD_QA_ANTHROPIC_KEY=f'{a} {b}', WIZARD_QA_ANTHROPIC_PROBE_URL=fake.url), (3, None))
        finally:
            fake.close()

    def test_unreachable_usage_still_tries_a_sign_in(self):
        rc, req = brain(WIZARD_QA_ANTHROPIC_KEY=OAT, WIZARD_QA_ANTHROPIC_PROBE_URL='http://127.0.0.1:9/v1/messages')
        self.assertEqual((rc, req['body']), (0, {'token': OAT}))

    def test_no_credential_is_exit_1(self):
        self.assertEqual(brain(), (1, None))

    def test_the_check_script_uses_it_and_keeps_secrets_off_argv(self):
        src = CHECK.read_text()
        self.assertIn('BREQ=$(python3 "$FIRST_CHAT" brain-request 2>"$EV/brain-request.err")', src)
        self.assertIn('elif [ $BREQ_RC = 3 ]', src)
        self.assertIn('fmw_post 600 "$BPATH" "$BODY"', src)
        self.assertNotIn('"key":a or os.environ', src)
        self.assertIn('claude setup-token', src[src.index('result brain BLOCKED'):][:300])


class FakeService:
    """The Agent Service's run and chat API as Wizard UX calls it; `mode` picks how the run ends."""

    def __init__(self, mode, token='shell-secret'):
        self.mode, self.token, self.seen, self.asked = mode, token, [], ''
        svc = self

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def reply(self, code, body):
                data = json.dumps(body).encode()
                self.send_response(code)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                svc.seen.append(('POST', self.path, dict(self.headers), body))
                if self.headers.get('X-Wizard-Shell-Token') != svc.token:
                    return self.reply(401, {'error': 'shell_token_required'})
                svc.asked = body['input']
                self.reply(202, {'run_id': 'run_1', 'status': 'queued'})

            def do_GET(self):
                svc.seen.append(('GET', self.path, dict(self.headers), None))
                if self.path.startswith('/wizard/hermes/v1/runs/run_1'):
                    if svc.mode == 'needs-retry':
                        return self.reply(200, {'run_id': 'run_1', 'status': 'failed',
                                                'error': 'model claude-opus-4 not available on this sign-in'})
                    return self.reply(200, {'run_id': 'run_1', 'status': 'completed'})
                if '/messages' in self.path:
                    rows = [{'role': 'assistant', 'content': 'Welcome! I am Merlin.'},
                            {'role': 'user', 'content': svc.asked}]
                    if svc.mode == 'ok':
                        rows.append({'role': 'assistant', 'content': [{'type': 'text', 'text': '2 + 2 is 4.'}]})
                    elif svc.mode == 'provider-error':
                        rows.append({'role': 'assistant', 'content': 'API call failed. Provider said: HTTP 401'})
                    return self.reply(200, {'data': rows})
                self.reply(404, {})

        self.httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.origin = f'http://127.0.0.1:{self.httpd.server_address[1]}'

    def close(self):
        self.httpd.shutdown()


class FirstMessage(unittest.TestCase):
    def send(self, mode, token='shell-secret', via_check_script=False):
        svc = FakeService(mode)
        self.addCleanup(svc.close)
        with tempfile.TemporaryDirectory() as tmp:
            tf = Path(tmp) / 'shell-token'
            tf.write_text(token + '\n')
            env = dict(os.environ, WIZARD_SHELL_ORIGIN=svc.origin, WIZARD_SHELL_TOKEN_FILE=str(tf))
            if via_check_script:
                out = self.chat_send(tmp, env)
            else:
                out = subprocess.run(['python3', str(HELPER), 'send', 'wizard_1', '20'], env=env,
                                     capture_output=True, text=True, timeout=60).stdout
        line = [l for l in out.splitlines() if l.startswith('{') and '"verdict"' in l][-1]
        return json.loads(line), svc

    def chat_send(self, tmp, env):
        """fresh-mac-check.sh's chat_send, with a qa-guest.sh that runs the guest's shell text here (its /tmp moved)."""
        src = CHECK.read_text()
        fn = src[src.index('chat_send() {'):]
        fn = fn[:fn.index('\n}\n') + 3]
        here = Path(tmp) / 'mac'
        (here / 'tools').mkdir(parents=True)
        (here / 'qa-guest.sh').write_text(f'sed "s#/tmp/fmc-first-chat.py#{tmp}/fmc-first-chat.py#g" | bash\n')
        script = f'HERE={here}; FIRST_CHAT={HELPER}; CHAT_TIMEOUT=20\n{fn}chat_send wizard_1\n'
        r = subprocess.run(['bash', '-c', script], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual((Path(tmp) / 'fmc-first-chat.py').read_text(), HELPER.read_text(), 'helper not carried intact')
        return r.stdout

    def test_a_real_reply_passes(self):
        out, svc = self.send('ok')
        self.assertEqual((out['verdict'], out['status'], out['reply']), ('PASS', 'completed', '2 + 2 is 4.'), out)
        post = next(s for s in svc.seen if s[0] == 'POST')
        self.assertEqual(post[1], '/wizard/hermes/v1/runs')
        self.assertEqual(post[3]['session_id'], 'wizard_1')
        self.assertEqual(post[2]['Host'], '127.0.0.1:48023')
        self.assertTrue(post[2].get('Idempotency-Key'))

    def test_only_the_reply_after_the_message_counts(self):
        # The scripted welcome before the owner's message is not an answer to it.
        out, _ = self.send('no-reply')
        self.assertEqual(out['verdict'], 'FAIL')
        self.assertIn('no reply', out['detail'])

    def test_needs_retry_is_a_fail_naming_the_error(self):
        out, _ = self.send('needs-retry')
        self.assertEqual((out['verdict'], out['status']), ('FAIL', 'failed'))
        self.assertIn('not available on this sign-in', out['detail'])

    def test_hermes_error_text_is_not_a_reply(self):
        out, _ = self.send('provider-error')
        self.assertEqual(out['verdict'], 'FAIL')
        self.assertIn('Provider said', out['detail'])

    def test_without_the_shell_token_it_fails_and_says_so(self):
        out, _ = self.send('ok', token='wrong')
        self.assertEqual(out['verdict'], 'FAIL')
        self.assertIn('HTTP 401', out['detail'])

    def test_the_check_script_carries_the_helper_into_the_guest(self):
        out, _ = self.send('ok', via_check_script=True)
        self.assertEqual(out['verdict'], 'PASS', out)

    def test_the_chat_step_reads_the_verdict(self):
        src = CHECK.read_text()
        chat = src[src.index('# ---- chat ----'):src.index('# ---- store ----')]
        self.assertIn('chat_send "$SID"', chat)
        self.assertRegex(chat, re.escape('PASS) result chat PASS'))
        self.assertIn('result chat TEST-FAULT', chat)
        self.assertNotIn('limit=50', chat, 'the old wait for a reply nobody asked for is gone')


class OfferedVersion(unittest.TestCase):
    """The evidence names the installed and the offered WizardOS at the first chat, and the banner the window shows."""

    def record(self, status, banner):
        src = CHECK.read_text()
        fn = src[src.index('first_chat_update() {'):]
        fn = fn[:fn.index('\n}\n') + 3]
        with tempfile.TemporaryDirectory() as tmp:
            stubs = 'guest() { printf %s "$STATUS"; }\nqa_eval() { printf %s "$BANNER"; }\n'
            r = subprocess.run(['bash', '-c', f'{stubs}{fn}first_chat_update'], capture_output=True, text=True,
                               env={**os.environ, 'EV': tmp, 'STATUS': status, 'BANNER': banner})
            self.assertEqual(r.returncode, 0, r.stderr)
            return r.stdout.strip()

    def test_a_release_cut_during_setup_is_named(self):
        st = {'installed': '0.3.1064', 'latest': '0.3.1065', 'channel': 'latest', 'update_available': True,
              'prompt': {'show': True, 'version': '0.3.1065'}}
        out = self.record(json.dumps(st), json.dumps({'banner': 'WizardOS 0.3.1065 is ready'}))
        self.assertIn('0.3.1064 installed, 0.3.1065 offered', out)
        self.assertIn('prompt True', out)
        self.assertIn('WizardOS 0.3.1065 is ready', out)

    def test_no_answer_is_said_and_never_reads_as_no_prompt(self):
        self.assertIn('could not be read', self.record('', ''))
        self.assertIn('banner not read', self.record('{"installed": "0.3.1066", "latest": "0.3.1066"}', ''))

    def test_the_chat_step_records_it_once_the_window_shows_the_chat(self):
        src = CHECK.read_text()
        self.assertRegex(src, r'snap 7-wizard-ux\n  first_chat_update\n')


if __name__ == '__main__':
    unittest.main()
