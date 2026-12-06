"""try-wizard#218: a brain that can't answer must never "wake up" the Wizard.

Hermes answers a turn the provider refused (a wrong Claude key) with HTTP 200 and its error as the message text. The
replies below are what the real engines sent for a fake Anthropic key: the pinned runtime image (v0.23.3-wizard3,
`status: failed`) and the rollback engine v2026.9.24 (no `status`, zero usage). Runs the real setup server in process
(aiohttp test client); Hermes is a test double.
"""
import asyncio
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from aiohttp.test_utils import TestClient, TestServer

SERVER = Path(__file__).resolve().parents[1] / "overlay/opt/wizard/setup/server.py"
ERROR_TEXT = ("Anthropic rejected your API key, so the model can't be reached. Update it in Settings \u2192 Providers, "
              "or run `hermes setup` in a terminal.\n\nProvider said: HTTP 401: invalid x-api-key")
NEW_ENGINE_401 = {"object": "hermes.session.chat.completion", "status": "failed", "session_id": "api_1",
                  "message": {"role": "assistant", "content": ERROR_TEXT},
                  "usage": {"input_tokens": 0, "output_tokens": 0, "total_tokens": 0}}
OLD_ENGINE_401 = {"object": "hermes.session.chat.completion", "session_id": "api_1",
                  "message": {"role": "assistant", "content": ERROR_TEXT},
                  "usage": {"input_tokens": 0, "output_tokens": 0, "total_tokens": 0}}
NEW_ENGINE_OK = {"object": "hermes.session.chat.completion", "status": "completed", "session_id": "api_1",
                 "message": {"role": "assistant", "content": "Hello, I'm Merlin, glad to be awake."},
                 "usage": {"input_tokens": 900, "output_tokens": 12, "total_tokens": 912}}
OLD_ENGINE_OK_NO_USAGE = {"object": "hermes.session.chat.completion", "session_id": "api_1",
                          "message": {"role": "assistant", "content": "Hello, I'm Merlin."},
                          "usage": {"input_tokens": 0, "output_tokens": 0, "total_tokens": 0}}
SOL_400_TEXT = ("ChatGPT or Codex Subscription rejected the request and retrying won't help. Pick another model with "
                "/model, or check the details in `~/./logs/agent.log`.\n\nProvider said: HTTP 400: The 'gpt-6-sol' "
                "model is not supported when using Codex with a ChatGPT account.")


def plan_400(model):
    return {"object": "hermes.session.chat.completion", "status": "failed", "session_id": "api_1",
            "message": {"role": "assistant", "content": SOL_400_TEXT.replace("gpt-6-sol", model)},
            "usage": {"input_tokens": 0, "output_tokens": 0, "total_tokens": 0}}


# A usage or rate limit (HTTP 429) has its own answer since try-wizard#307 (test_setup_out_of_usage.py).
NEW_ENGINE_500 = {"object": "hermes.session.chat.completion", "status": "failed", "session_id": "api_1",
                  "message": {"role": "assistant", "content": "API call failed after 3 retries.\n\n"
                                                              "Provider said: HTTP 500: Internal server error"},
                  "usage": {"input_tokens": 0, "output_tokens": 0, "total_tokens": 0}}


def load_server():
    spec = importlib.util.spec_from_file_location("wizard_setup_server_wake_up_test", SERVER)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load_server()


class WakeUp(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.calls = []
        self.patches = [
            patch.object(server, "ROOT", self.root),
            patch.object(server, "STATE_PATH", self.root / "setup.json"),
            patch.object(server, "PORTRAIT_PATH", self.root / "portrait"),
            patch.object(server, "wait_hermes_ready", side_effect=self.ready),
            patch.object(server, "hermes", side_effect=self.fake_hermes),
            patch.object(server, "shell", side_effect=self.fake_shell),
            patch.object(server, "brain_exec", return_value={}),
            patch.object(server, "engine_trouble", return_value=None),   # the engine's log: nothing (#307)
        ]
        for p in self.patches:
            p.start()
        server.save_state(name="Merlin", brain={"kind": "apikey", "provider": "anthropic", "model": "claude",
                                                 "label": "Anthropic key"}, verified=False)
        self.reply = NEW_ENGINE_401

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.tmp.cleanup()

    async def ready(self, timeout=60):
        return True

    async def fake_hermes(self, method, path, body=None, **_):
        self.calls.append((method, path))
        if path == "/api/sessions":
            return 200, {"object": "hermes.session", "session": {"id": "api_1"}}
        if path.endswith("/chat"):
            return 200, (self.reply_for_model() if getattr(self, "reply_for_model", None) else self.reply)
        return 200, {}

    async def fake_shell(self, method, path, body=None, **_):
        self.calls.append(("shell", method, path))
        return 200, {}

    def post(self, path):
        async def run():
            async with TestClient(TestServer(server.build_app())) as client:
                response = await client.post(path)
                return response.status, json.loads(await response.text())
        return asyncio.run(run())

    def state(self):
        return json.loads((self.root / "setup.json").read_text())

    def assert_refused_key(self, reply):
        self.reply = reply
        status, data = self.post("/api/verify")
        self.assertEqual(status, 502, data)
        self.assertTrue(data.get("brainRejected"), data)
        self.assertNotIn("reply", data)
        self.assertIn("Anthropic didn't accept that key", data["error"])
        self.assertIn("HTTP 401: invalid x-api-key", data["error"])
        self.assertIn("Paste the right key", data["error"])
        self.assertFalse(data["verified"])
        self.assertFalse(self.state()["verified"])
        self.assertNotIn("verifyReply", self.state())
        self.assertIn(("DELETE", "/api/sessions/api_1"), self.calls)

    def test_wrong_key_on_the_pinned_engine_is_not_its_first_words(self):
        self.assert_refused_key(NEW_ENGINE_401)

    def test_wrong_key_on_the_older_engine_is_not_its_first_words(self):
        self.assert_refused_key(OLD_ENGINE_401)

    def test_a_wrong_key_after_a_good_one_clears_verified(self):
        server.save_state(verified=True)
        self.assert_refused_key(NEW_ENGINE_401)

    def test_a_real_reply_wakes_it_up(self):
        self.reply = NEW_ENGINE_OK
        status, data = self.post("/api/verify")
        self.assertEqual(status, 200, data)
        self.assertEqual(data["reply"], "Hello, I'm Merlin, glad to be awake.")
        self.assertTrue(self.state()["verified"])

    def test_a_real_reply_without_usage_on_the_older_engine_still_counts(self):
        self.reply = OLD_ENGINE_OK_NO_USAGE
        status, data = self.post("/api/verify")
        self.assertEqual(status, 200, data)
        self.assertTrue(self.state()["verified"])

    def test_other_failures_stay_on_the_wake_up_step_with_the_reason(self):
        self.reply = NEW_ENGINE_500
        status, data = self.post("/api/verify")
        self.assertEqual(status, 502, data)
        self.assertFalse(data.get("brainRejected"))
        self.assertIn("didn't answer", data["error"])
        # The provider's own words go under Details, not into the sentence.
        self.assertNotIn("HTTP 500", data["error"])
        self.assertIn("HTTP 500", data["detail"])
        self.assertFalse(data.get("planRefused"))
        self.assertFalse(self.state()["verified"])

    def test_chatgpt_sign_in_refused_says_sign_in_again(self):
        server.save_state(brain={"kind": "chatgpt", "provider": "openai-codex", "label": "ChatGPT account"})
        self.reply = dict(NEW_ENGINE_401, message={"role": "assistant",
                                                   "content": "Provider said: HTTP 401: token expired"})
        status, data = self.post("/api/verify")
        self.assertEqual(status, 502, data)
        self.assertTrue(data.get("brainRejected"))
        self.assertIn("Sign in with ChatGPT again", data["error"])

    def chatgpt_plan(self, works):
        """A free ChatGPT plan: the sign-in is fine, only the models in `works` answer."""
        server.save_state(brain={"kind": "chatgpt", "provider": "openai-codex", "model": "gpt-6-sol",
                                 "label": "ChatGPT account"})
        self.model = "gpt-6-sol"
        self.switches = []

        def brain(command, payload=None, **_):
            if command == "codexmodels":
                return {"models": ["gpt-6-sol", "gpt-6-sol-900k", "gpt-6-luna", "gpt-6-luna-900k", "gpt-5.6-terra",
                                   "gpt-5.6-luna", "gpt-5.6-mini"]}
            if command == "usemodel":
                self.model = payload["model"]; self.switches.append(self.model)
                return {"ok": True}
            return {}

        async def restart():
            self.calls.append(("restart", self.model))

        def reply():
            return NEW_ENGINE_OK if self.model in works else plan_400(self.model)

        self.reply_for_model = reply
        for p in (patch.object(server, "brain_exec", side_effect=brain),
                  patch.object(server, "restart_hermes", side_effect=restart)):
            p.start(); self.patches.append(p)

    def test_a_chatgpt_plan_without_the_default_model_wakes_up_on_the_next_one(self):
        self.chatgpt_plan(works={"gpt-6-luna"})
        status, data = self.post("/api/verify")
        self.assertEqual(status, 200, data)
        self.assertEqual(data["reply"], "Hello, I'm Merlin, glad to be awake.")
        self.assertEqual(self.switches, ["gpt-6-luna"])
        self.assertIn(("restart", "gpt-6-luna"), self.calls)
        self.assertTrue(self.state()["verified"])
        self.assertEqual(self.state()["brain"]["model"], "gpt-6-luna")

    def test_a_chatgpt_plan_with_no_usable_model_asks_for_another_brain(self):
        self.chatgpt_plan(works=set())
        status, data = self.post("/api/verify")
        self.assertEqual(status, 502, data)
        self.assertTrue(data.get("planRefused"), data)
        self.assertFalse(data.get("brainRejected"))
        self.assertIn("doesn't include a model Merlin can use", data["error"])
        self.assertNotIn("HTTP 400", data["error"])
        self.assertIn("not supported when using Codex", data["detail"])
        self.assertEqual(len(self.switches), server.MODEL_TRIES)
        self.assertNotIn("gpt-6-sol", self.switches)
        # A refused model's long-context twin is never tried.
        self.assertEqual(self.switches, ["gpt-6-luna", "gpt-5.6-terra", "gpt-5.6-luna"])
        self.assertFalse(self.state()["verified"])

    def test_an_api_key_brain_never_switches_models(self):
        self.chatgpt_plan(works=set())
        server.save_state(brain={"kind": "apikey", "provider": "anthropic", "model": "claude", "label": "Anthropic key"})
        status, data = self.post("/api/verify")
        self.assertEqual(status, 502, data)
        self.assertEqual(self.switches, [])
        self.assertFalse(data.get("planRefused"))

    def test_page_offers_only_choose_another_brain_when_the_plan_has_no_model(self):
        page = (SERVER.parent / "static/index.html").read_text()
        body = page.split("async function verify()", 1)[1].split("\n}\n", 1)[0]
        plan = body.split("if (err.data?.planRefused) {", 1)[1].split("return\n", 1)[0]
        self.assertIn("$('#next3').textContent = 'Choose another brain'", plan)
        self.assertIn("$('#next3').onclick = () => show(2)", plan)
        self.assertIn("$('#back3').classList.add('hidden')", plan)
        self.assertIn("$('#why3Text').textContent = err.data.detail", body)

    def test_setup_does_not_finish_without_a_brain_that_answered(self):
        status, data = self.post("/api/finish")
        self.assertEqual(status, 409, data)
        self.assertFalse(self.state().get("done"))
        self.assertFalse([c for c in self.calls if c[0] == "shell"])

    def test_page_goes_back_to_the_brain_step_on_a_refused_key(self):
        page = (SERVER.parent / "static/index.html").read_text()
        self.assertIn("error.data = data", page)
        self.assertIn("if (err.data?.brainRejected) { brainRefused(err.message, err.data.brain); return }", page)
        body = page.split("function brainRefused(", 1)[1].split("\n}\n", 1)[0]
        self.assertIn("show(2)", body)
        self.assertIn("$('#key').value = ''", body)
        self.assertIn("$('#err2').textContent = message", body)


if __name__ == "__main__":
    unittest.main()
