#!/usr/bin/env python3
"""try-wizard#341: Name your Wizard and Connect brain answered while WizardOS still installs on a new Mac.

The Mac app shows this setup page from its own bundle during the install and keeps the answers; once WizardOS is up it
hands them to this setup server. Covered here: the setup server's side of the hand-over (a Claude sign-in the Mac
already finished, `/api/brain/claude/token` + hermes_brain.py `claudetoken`) and the page's install-time branches.
The Mac side is Tests/EarlySetup (Swift) and next/mac/Tests/test_early_setup_window.py.
"""
import asyncio
import importlib.util
import json
from pathlib import Path
import re
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

from aiohttp.test_utils import TestClient, TestServer

SETUP = Path(__file__).resolve().parents[1] / "overlay/opt/wizard/setup"
PAGE = (SETUP / "static/index.html").read_text()


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load(SETUP / "server.py", "wizard_setup_server_early_test")
TOKEN = "sk-ant-oat01-" + "t" * 40


class ClaudeTokenRoute(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.execs, self.restarts = [], []
        self.exec_result = {"kind": "claude", "provider": "anthropic", "model": "claude-x", "label": "Claude account"}
        self.pf_on = False
        self.patches = [
            patch.object(server, "ROOT", self.root),
            patch.object(server, "STATE_PATH", self.root / "setup.json"),
            patch.object(server, "PORTRAIT_PATH", self.root / "portrait"),
            patch.object(server, "brain_exec", side_effect=self.fake_exec),
            patch.object(server, "restart_hermes", side_effect=self.fake_restart),
            patch.object(server, "private_first", side_effect=self.fake_private_first),
        ]
        for p in self.patches:
            p.start()
        server.save_state(name="Merlin")

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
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

    def post(self, path, body):
        async def run():
            client = TestClient(TestServer(server.build_app()))
            await client.start_server()
            try:
                resp = await client.post(path, json=body)
                return resp.status, await resp.json()
            finally:
                await client.close()
        return asyncio.run(run())

    def test_a_sign_in_finished_on_the_mac_becomes_the_brain_and_setup_goes_on_to_waking(self):
        status, body = self.post("/api/brain/claude/token", {"token": TOKEN})
        self.assertEqual(status, 200, body)
        self.assertEqual(self.execs, [("claudetoken", {"token": TOKEN})])
        self.assertEqual(self.restarts, [True])
        self.assertEqual(body["brain"]["kind"], "claude")
        self.assertEqual((body["name"], body["verified"]), ("Merlin", False))
        self.assertNotIn(TOKEN, json.dumps(body), "the credential is not handed back")

    def test_no_token_or_a_finished_setup_or_private_first_changes_nothing(self):
        self.assertEqual(self.post("/api/brain/claude/token", {"token": "  "})[0], 400)
        self.pf_on = True
        self.assertEqual(self.post("/api/brain/claude/token", {"token": TOKEN})[0], 409)
        self.pf_on = False
        server.save_state(done=True)
        self.assertEqual(self.post("/api/brain/claude/token", {"token": TOKEN})[0], 409)
        self.assertEqual(self.execs, [])

    def test_a_refused_sign_in_says_why(self):
        self.exec_result = RuntimeError("Claude's sign-in finished without a usable sign-in. Sign in again.")
        status, body = self.post("/api/brain/claude/token", {"token": TOKEN})
        self.assertEqual(status, 400)
        self.assertIn("Sign in again", body["error"])
        self.assertIsNone(server.load_state().get("brain"))


class ClaudeTokenScript(unittest.TestCase):
    """hermes_brain.py `claudetoken` saves it the way `claude` saves its own exchange."""

    def setUp(self):
        self.env, self.models, self.said = {}, [], []
        config = types.ModuleType("hermes_cli.config")
        config.save_env_value = lambda k, v: self.env.__setitem__(k, v)
        config.remove_env_value = lambda k: self.env.pop(k, None) is not None
        models = types.ModuleType("hermes_cli.models")
        models._PROVIDER_MODELS = {"anthropic": ["claude-fable-5-2"]}
        self.modules = patch.dict(sys.modules, {"hermes_cli": types.ModuleType("hermes_cli"),
                                                "hermes_cli.config": config, "hermes_cli.models": models})
        self.modules.start()
        self.brain = load(SETUP / "hermes_brain.py", "wizard_hermes_brain_early_test")
        self.brain.set_model = lambda provider, base_url, model: self.models.append((provider, base_url, model))
        self.brain.say = self.said.append

    def tearDown(self):
        self.modules.stop()

    def run_command(self, payload):
        with patch.object(sys, "stdin", types.SimpleNamespace(read=lambda: json.dumps(payload))), \
                patch.dict("os.environ", {}, clear=False):
            self.brain.claudetoken()

    def test_saves_the_sign_in_for_hermes(self):
        self.run_command({"token": TOKEN})
        self.assertEqual(self.env, {"ANTHROPIC_TOKEN": TOKEN})
        self.assertEqual(self.models, [("anthropic", "https://api.anthropic.com", "claude-fable-5-2")])
        self.assertEqual(self.said, [{"kind": "claude", "provider": "anthropic", "model": "claude-fable-5-2",
                                      "label": "Claude account"}])

    def test_refuses_an_empty_or_broken_token(self):
        for bad in ("", "two words"):
            with self.assertRaisesRegex(RuntimeError, "Sign in again"):
                self.run_command({"token": bad})
        self.assertEqual(self.env, {})


class PageWhileInstalling(unittest.TestCase):
    def test_install_line_shows_only_while_the_mac_answers_the_page(self):
        self.assertIn('id="installLine"', PAGE)
        self.assertRegex(PAGE, r'class="installline hidden" id="installLine"')
        self.assertRegex(PAGE, r"window\.wizardInstall = \(fraction, line\) => \{\s*if \(!preboot\) return")
        self.assertIn("preboot = state.preboot === true", PAGE)

    def test_wake_up_check_waits_for_wizardos_while_it_installs(self):
        self.assertRegex(PAGE, r"async function verify\(\) \{\s*if \(preboot\) \{ waitForWizardOS\(\); return \}")

    def test_chatgpt_is_kept_and_signs_in_once_wizardos_is_ready(self):
        self.assertIn("if (brainKind === 'chatgpt' && preboot) chatgptLater()", PAGE)
        self.assertIn("api('/api/brain/chatgpt/later'", PAGE)

    def test_portrait_goes_to_the_mac_as_text(self):
        self.assertIn("JSON.stringify({ base64: b64 })", PAGE)

    def test_setup_opens_the_brain_wizardos_refused_with_why(self):
        self.assertIn("asked.get('setup_error')", PAGE)
        self.assertIn("['claude', 'chatgpt', 'apikey', 'private'].includes(pick)", PAGE)

    def test_new_words_stay_short(self):
        for text in ("You sign in once setup finishes.",):
            self.assertIn(text, PAGE)
            self.assertLessEqual(len(text.split()), 12)

    def test_waiting_card_is_quiet(self):
        # The bar above says how long; the card says nothing that could contradict it (Miguel, 7 Dec).
        self.assertNotIn("Almost done", PAGE)
        self.assertIn("$('#l3').textContent = ''   // the bar above already says how long", PAGE)

    def test_install_line_is_one_stable_line_that_never_goes_back(self):
        css = PAGE.split(".installline {", 1)[1].split("}", 1)[0]
        for rule in ("white-space: nowrap", "text-overflow: ellipsis", "font-variant-numeric: tabular-nums", "height:"):
            self.assertIn(rule, css)
        self.assertIn("installShown = Math.max(installShown,", PAGE)


if __name__ == "__main__":
    unittest.main()
