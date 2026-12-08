"""try-wizard#251: Mac setup offers Sign in with Claude (the wizard-claude app's Claude subscription sign-in).

The setup server builds Claude Code's `setup-token` sign-in link (PKCE, inference only, paste-the-code redirect),
keeps the verifier in memory and hands the pasted code to hermes_brain.py `claude`, which swaps it for the one-year
credential inside the Hermes engine and saves it as ANTHROPIC_TOKEN. Runs the real setup server in process (aiohttp
test client) and the real hermes_brain.py functions against a local stand-in for Anthropic's token endpoint.
"""
import asyncio
import base64
import hashlib
import http.server
import importlib.util
import json
from pathlib import Path
import re
import sys
import tempfile
import threading
import types
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

SETUP = Path(__file__).resolve().parents[1] / "overlay/opt/wizard/setup"
CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
REDIRECT = "https://platform.claude.com/oauth/code/callback"


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load(SETUP / "server.py", "wizard_setup_server_claude_test")


class SetupClaude(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.opened, self.execs, self.restarts = [], [], []
        self.exec_result = {"kind": "claude", "provider": "anthropic", "model": "claude-x", "label": "Claude account"}
        self.patches = [
            patch.object(server, "ROOT", self.root),
            patch.object(server, "STATE_PATH", self.root / "setup.json"),
            patch.object(server, "PORTRAIT_PATH", self.root / "portrait"),
            patch.object(server, "open_on_mac", side_effect=lambda url: self.opened.append(url) or True),
            patch.object(server, "brain_exec", side_effect=self.fake_exec),
            patch.object(server, "restart_hermes", side_effect=self.fake_restart),
            patch.object(server, "private_first", side_effect=self.fake_private_first),
        ]
        for p in self.patches:
            p.start()
        server._claude.clear()
        server.save_state(name="Merlin")
        self.pf_on = False

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        server._claude.clear()
        self.tmp.cleanup()

    def fake_exec(self, command, payload=None, timeout=120):
        self.execs.append((command, payload))
        if isinstance(self.exec_result, Exception):
            raise self.exec_result
        return dict(self.exec_result)

    async def fake_restart(self):
        self.restarts.append(True)

    async def fake_private_first(self):
        return {"on": self.pf_on, "offered": True, "supported": False}

    def call(self, *requests):
        async def run():
            client = TestClient(TestServer(server.build_app()))
            await client.start_server()
            try:
                out = []
                for method, path, body in requests:
                    resp = await client.request(method, path, json=body)
                    out.append((resp.status, await resp.json()))
                return out
            finally:
                await client.close()
        return asyncio.run(run())

    def start(self, attempt="a" * 32):
        (status, body), = self.call(("POST", "/api/brain/claude/start", {"attempt": attempt}))
        self.assertEqual(status, 200, body)
        return body

    def test_start_builds_the_wizard_claude_sign_in_link_and_opens_it_on_the_mac(self):
        body = self.start()
        self.assertEqual((body["status"], body["openedOnMac"]), ("waiting", True))
        self.assertEqual(self.opened, [body["url"]])
        url = urlsplit(body["url"])
        self.assertEqual(f"{url.scheme}://{url.netloc}{url.path}", "https://claude.com/cai/oauth/authorize")
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        self.assertEqual({k: q[k] for k in ("code", "client_id", "response_type", "redirect_uri", "scope",
                                            "code_challenge_method")},
                         {"code": "true", "client_id": CLIENT_ID, "response_type": "code", "redirect_uri": REDIRECT,
                          "scope": "user:inference", "code_challenge_method": "S256"})
        verifier = server._claude["verifier"]
        expect = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        self.assertEqual(q["code_challenge"], expect)
        self.assertEqual(q["state"], server._claude["state"])
        self.assertNotIn(verifier, json.dumps(body), "the verifier never reaches the page")

    def test_pasted_code_finishes_the_sign_in_inside_hermes_once(self):
        self.start()
        state = server._claude["state"]
        verifier = server._claude["verifier"]
        (status, body), (again, second) = self.call(
            ("POST", "/api/brain/claude", {"attempt": "a" * 32, "code": f"  the-code\n#{state} "}),
            ("POST", "/api/brain/claude", {"attempt": "a" * 32, "code": f"the-code#{state}"}))
        self.assertEqual(status, 200, body)
        self.assertEqual(self.execs, [("claude", {"code": "the-code", "state": state, "verifier": verifier})])
        self.assertEqual(body["brain"]["kind"], "claude")
        self.assertFalse(body["verified"])
        self.assertEqual(server.load_state()["brain"]["label"], "Claude account")
        self.assertEqual(self.restarts, [True])
        self.assertEqual(again, 409, "a code works once; the page starts a fresh sign-in")
        self.assertNotIn("verifier", json.dumps(server.load_state()))

    def test_callback_address_and_bare_code_are_accepted(self):
        self.start()
        state = server._claude["state"]
        self.assertEqual(server.claude_pasted(f"{REDIRECT}?code=abc&state={state}"), ("abc", state))
        self.assertEqual(server.claude_pasted("abc"), ("abc", ""))
        (status, body), = self.call(("POST", "/api/brain/claude", {"attempt": "a" * 32, "code": "abc"}))
        self.assertEqual(status, 200, body)
        self.assertEqual(self.execs[0][1]["state"], state)

    def test_code_from_another_sign_in_or_stale_attempt_is_refused_without_calling_hermes(self):
        self.start()
        (wrong, w), (stale, s), (empty, e) = self.call(
            ("POST", "/api/brain/claude", {"attempt": "a" * 32, "code": "abc#not-this-sign-in"}),
            ("POST", "/api/brain/claude", {"attempt": "b" * 32, "code": "abc"}),
            ("POST", "/api/brain/claude", {"attempt": "a" * 32, "code": "   "}))
        self.assertEqual(wrong, 400)
        self.assertIn("another sign-in", w["error"])
        self.assertEqual(stale, 409)
        self.assertEqual(empty, 400)
        self.assertEqual(self.execs, [])

    def test_refused_code_shows_claudes_words_and_keeps_the_sign_in(self):
        self.start()
        self.exec_result = RuntimeError("Claude didn't accept that code (Invalid 'code' in request.). Sign in again "
                                        "and paste the new code.")
        (status, body), = self.call(("POST", "/api/brain/claude", {"attempt": "a" * 32, "code": "bad"}))
        self.assertEqual(status, 400)
        self.assertIn("Claude didn't accept that code", body["error"])
        self.assertEqual(server._claude["attempt"], "a" * 32, "Open the sign-in page again still works")
        self.assertNotIn("brain", server.load_state())

    def test_the_mac_apps_sign_in_window_starts_without_the_browser(self):
        """`open: false`: the Mac app opens the link in its own sign-in window and fills the code in."""
        (status, body), = self.call(("POST", "/api/brain/claude/start", {"attempt": "a" * 32, "open": False}))
        self.assertEqual((status, body["status"], body["openedOnMac"]), (200, "waiting", False))
        self.assertEqual(self.opened, [])
        self.assertTrue(body["url"].startswith("https://claude.com/cai/oauth/authorize?"))

    def test_page_uses_the_mac_apps_sign_in_window_when_there(self):
        page = (SETUP / "static/index.html").read_text()
        self.assertIn("window.wizardSignInWindow && window.webkit?.messageHandlers?.wizardNative", page)
        self.assertIn("open: !signInWindow", page)
        self.assertIn("signIn('open', { provider: 'claude', url: s.url })", page)
        self.assertIn("window.wizardSignInEvent = (e) =>", page)
        self.assertIn("Code pasted", page)

    def test_open_again_reopens_the_same_link(self):
        body = self.start()
        (status, out), (stale, _) = self.call(("POST", "/api/brain/claude/open", {"attempt": "a" * 32}),
                                              ("POST", "/api/brain/claude/open", {"attempt": "c" * 32}))
        self.assertEqual((status, out["opened"]), (200, True))
        self.assertEqual(self.opened, [body["url"], body["url"]])
        self.assertEqual(stale, 409)

    def test_private_first_on_runs_no_claude_sign_in(self):
        self.pf_on = True
        (status, _), = self.call(("POST", "/api/brain/claude/start", {"attempt": "a" * 32}))
        self.assertEqual(status, 409)
        self.assertEqual(self.opened, [])

    def test_a_refused_claude_sign_in_sends_the_owner_back_to_claude(self):
        response = server.wake_up_failure({"brain": {"kind": "claude"}}, "Provider said: HTTP 401: OAuth access "
                                                                         "token is invalid")
        body = json.loads(response.body)
        self.assertEqual(response.status, 502)
        self.assertTrue(body["brainRejected"])
        self.assertIn("Sign in with Claude again", body["error"])

    def test_page_offers_sign_in_with_claude_next_to_chatgpt_and_the_api_key(self):
        html = (SETUP / "static/index.html").read_text()
        choices = re.search(r'<div class="choices" id="stdChoices">(.*?)<div id="moreBlock">', html, re.S).group(1)
        kinds = re.findall(r'<button class="choice" data-kind="(\w+)"', choices)
        # try-wizard#273: Claude leads alone and is recommended; the others follow, smaller.
        self.assertEqual(kinds, ["claude"])
        self.assertIn("Sign in with Claude", choices)
        self.assertIn('<span class="tag">Recommended</span>', choices)
        more = re.search(r'<div class="choices more" id="moreChoices">(.*?)<div class="err" id="err2">', html, re.S).group(1)
        # try-wizard#317: each brain is a card (.brainopt) holding its choice and its details.
        self.assertEqual(re.findall(r'<button class="choice" data-kind="(\w+)"', more), ["chatgpt", "apikey"])
        self.assertNotIn("Recommended", more)
        for path in ("/api/brain/claude/start", "/api/brain/claude/open", "'/api/brain/claude'"):
            self.assertIn(path, html)

    def test_brain_step_masks_the_code_and_scrolls_to_connect(self):
        # try-wizard#273: the pasted code is masked, Return submits it, and a step taller than the window scrolls
        # (the body used to hide its overflow, cutting off Connect on a 13-inch MacBook Air).
        html = (SETUP / "static/index.html").read_text()
        self.assertIn('<input id="claudeCode" type="password"', html)
        self.assertIn("$('#claudeCode').addEventListener('keydown', (e) => { if (e.key === 'Enter'", html)
        body = re.search(r"\n  body \{([^}]*)\}", html).group(1)
        self.assertIn("overflow-y: auto", body)
        self.assertNotIn("overflow: hidden", body)
        self.assertIn("margin: auto", re.search(r"\n  \.card \{([^}]*)\}", html).group(1))
        # Private first on: Tinfoil goes back to lead alone, with its tag; otherwise it heads the smaller list.
        self.assertIn(";(on ? $('#pfChoices') : $('#moreChoices')).prepend(tinfoil)", html)
        self.assertIn("$('#pfTag').classList.toggle('hidden', !on)", html)


class TokenEndpoint(http.server.BaseHTTPRequestHandler):
    seen = []
    answer = (200, {"access_token": "sk-ant-oat01-" + "x" * 60, "expires_in": 31536000})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        TokenEndpoint.seen.append((self.headers.get("User-Agent"), body))
        status, out = TokenEndpoint.answer
        data = json.dumps(out).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


class BrainScript(unittest.TestCase):
    """hermes_brain.py `claude` with stock-Hermes modules as recorders."""

    def setUp(self):
        self.httpd = http.server.HTTPServer(("127.0.0.1", 0), TokenEndpoint)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        TokenEndpoint.seen = []
        self.env, self.models = {}, []
        config = types.ModuleType("hermes_cli.config")
        config.save_env_value = lambda k, v: self.env.__setitem__(k, v)
        config.remove_env_value = lambda k: self.env.pop(k, None) is not None
        models = types.ModuleType("hermes_cli.models")
        models._PROVIDER_MODELS = {"anthropic": ["claude-fable-5-2"]}
        self.modules = patch.dict(sys.modules, {"hermes_cli": types.ModuleType("hermes_cli"),
                                                "hermes_cli.config": config, "hermes_cli.models": models})
        self.modules.start()
        self.brain = load(SETUP / "hermes_brain.py", "wizard_hermes_brain_claude_test")
        self.brain.set_model = lambda provider, base_url, model: self.models.append((provider, base_url, model))
        self.brain.CLAUDE_TOKEN_URLS = (f"http://127.0.0.1:{self.httpd.server_port}/v1/oauth/token",)
        self.said = []
        self.brain.say = self.said.append

    def tearDown(self):
        self.modules.stop()
        self.httpd.shutdown()
        self.httpd.server_close()

    def run_command(self, name, payload):
        with patch.object(sys, "stdin", types.SimpleNamespace(read=lambda: json.dumps(payload))), \
                patch.dict("os.environ", {}, clear=False):
            getattr(self.brain, name)()

    def test_claude_exchanges_like_setup_token_and_saves_the_sign_in_for_hermes(self):
        self.run_command("claude", {"code": "c0de", "state": "st", "verifier": "ver"})
        (agent, body), = TokenEndpoint.seen
        self.assertEqual(agent, "axios/1.7.9")
        self.assertEqual(body, {"grant_type": "authorization_code", "code": "c0de", "redirect_uri": REDIRECT,
                                "client_id": CLIENT_ID, "code_verifier": "ver", "state": "st", "expires_in": 31536000})
        self.assertEqual(self.env, {"ANTHROPIC_TOKEN": "sk-ant-oat01-" + "x" * 60})
        self.assertEqual(self.models, [("anthropic", "https://api.anthropic.com", "claude-fable-5-2")])
        self.assertEqual(self.said, [{"kind": "claude", "provider": "anthropic", "model": "claude-fable-5-2",
                                      "label": "Claude account"}])
        self.assertNotIn("sk-ant", json.dumps(self.said), "the credential never leaves the engine")

    def test_refused_code_says_why_and_saves_nothing(self):
        TokenEndpoint.answer = (400, {"error": "invalid_grant", "error_description": "Invalid 'code' in request."})
        try:
            with self.assertRaisesRegex(RuntimeError, r"Claude didn't accept that code \(Invalid 'code' in request\.\)"):
                self.run_command("claude", {"code": "bad", "state": "st", "verifier": "ver"})
        finally:
            TokenEndpoint.answer = (200, {"access_token": "sk-ant-oat01-" + "x" * 60, "expires_in": 31536000})
        self.assertEqual(self.env, {})

    def test_an_anthropic_key_afterwards_replaces_the_claude_sign_in(self):
        self.env["ANTHROPIC_TOKEN"] = "sk-ant-oat01-old"
        self.run_command("apikey", {"provider": "anthropic", "key": "sk-ant-api03-" + "k" * 30})
        self.assertEqual(self.env, {"ANTHROPIC_API_KEY": "sk-ant-api03-" + "k" * 30})


if __name__ == "__main__":
    unittest.main()
