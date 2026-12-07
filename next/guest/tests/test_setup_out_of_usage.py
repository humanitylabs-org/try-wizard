"""try-wizard#307: a brain that is out of usage (or can't be reached) says so within seconds, never "no reply in time".

Hermes retries a turn its provider turned away for now: a Claude plan out of usage answers 429 and the pinned engine
(v0.23.3-wizard3) logs "Retrying API call in 600.0s", a ChatGPT plan answers 429 usage_limit_reached, an outage gives
"auto-recovery cycle". Its chat API shows nothing while it waits, so setup used to sit out its whole 180 s. The engine
log lines below are what that engine logged for those answers (rig: api.anthropic.com / chatgpt.com pointed at a
stand-in). Runs the real setup server in process (aiohttp test client); Hermes and docker are test doubles.
"""
import asyncio
from datetime import datetime, timezone
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

from aiohttp.test_utils import TestClient, TestServer

SETUP = Path(__file__).resolve().parents[1] / "overlay/opt/wizard/setup"
CLAUDE_429 = ("2026-12-06 08:24:50,536 WARNING agent.conversation_loop: API call failed (attempt 1/3) "
              "error_type=RateLimitError thread=hermes-gateway_1:126079415256768 provider=anthropic "
              "base_url=https://api.anthropic.com model=claude-fable-5-2 summary=HTTP 429: This request would exceed "
              "your account's rate limit. Please try again later.")
CLAUDE_RETRY = ("2026-12-06 08:24:50,538 WARNING agent.conversation_loop: Retrying API call in 600.0s (attempt 1/3) "
                "thread=hermes-gateway_1:126079415256768 provider=anthropic base_url=https://api.anthropic.com "
                "model=claude-fable-5-2 policy=default error=Error code: 429 - {'type': 'error', 'error': "
                "{'type': 'rate_limit_error', 'message': \"This request would exceed your account's rate limit.\"}}")
CODEX_429 = ("2026-12-06 08:46:15,062 WARNING agent.conversation_loop: API call failed (attempt 1/3) "
             "error_type=RateLimitError thread=hermes-gateway_1:129133856708288 provider=openai-codex "
             "base_url=https://chatgpt.com/backend-api/codex model=gpt-6-sol summary=HTTP 429: The usage limit has "
             "been reached")
CLAUDE_401 = ("2026-12-06 08:14:28,447 WARNING agent.conversation_loop: API call failed (attempt 1/3, not retryable) "
              "error_type=AuthenticationError thread=hermes-gateway_1:138751693485760 provider=anthropic "
              "base_url=https://api.anthropic.com model=claude-fable-5-2 summary=HTTP 401: OAuth access token is "
              "invalid.")
OVERLOADED = ("2026-12-06 08:51:25,505 WARNING agent.conversation_loop: API call failed (attempt 3/3) "
              "error_type=OverloadedError thread=hermes-gateway_1:127456762652352 provider=anthropic "
              "base_url=https://api.anthropic.com model=claude-fable-5-2 summary=HTTP 529: Overloaded")
RECOVERY = ("2026-12-06 08:51:25,530 WARNING agent.conversation_loop: Provider unavailable (overloaded) — "
            "auto-recovery cycle 1/5, retrying in 17s thread=hermes-gateway_1:127456762652352 provider=anthropic "
            "base_url=https://api.anthropic.com model=claude-fable-5-2")
TITLE_429 = ("2026-12-06 08:24:50,562 WARNING agent.title_generator: Title generation failed: Error code: 429 - "
             "{'type': 'error', 'error': {'type': 'rate_limit_error'}}")
OK = {"object": "hermes.session.chat.completion", "status": "completed", "session_id": "api_1",
      "message": {"role": "assistant", "content": "Hello, I'm Merlin, glad to be awake."},
      "usage": {"input_tokens": 900, "output_tokens": 12, "total_tokens": 912}}
CODEX_GAVE_UP = {"object": "hermes.session.chat.completion", "status": "failed", "session_id": "api_1",
                 "message": {"role": "assistant", "content": "API call failed after 3 retries.\n\nProvider said: HTTP "
                                                             "429: The usage limit has been reached"},
                 "usage": {"input_tokens": 0, "output_tokens": 0, "total_tokens": 0}}
NO_CREDITS = {"object": "hermes.session.chat.completion", "status": "failed", "session_id": "api_1",
              "message": {"role": "assistant", "content": "Anthropic rejected the request and retrying won't help.\n\n"
                          "Provider said: HTTP 400: Your credit balance is too low to access the Anthropic API."},
              "usage": {"input_tokens": 0, "output_tokens": 0, "total_tokens": 0}}
# The reset is later today (UTC): server words name only the time then, and a fixed date stopped matching the day after.
RESET_AT = datetime.now(timezone.utc).strftime("%Y-%m-%dT11:47:14+00:00")
SPENT = {"provider": "anthropic", "known": True, "out": True, "resetAt": RESET_AT,
         "window": "Current session", "windows": []}
FINE = {"provider": "anthropic", "known": True, "out": False, "resetAt": None, "window": None, "windows": []}


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load(SETUP / "server.py", "wizard_setup_server_out_of_usage_test")


class OutOfUsage(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.calls = []
        self.log = []            # what the engine has logged since the turn started
        self.log_after = 0       # engine_trouble calls before the log shows anything
        self.usage = FINE
        self.reply = OK
        self.hang = False        # the chat never answers (Hermes waits 600 s before its next try)
        self.patches = [
            patch.object(server, "ROOT", self.root),
            patch.object(server, "STATE_PATH", self.root / "setup.json"),
            patch.object(server, "PORTRAIT_PATH", self.root / "portrait"),
            patch.object(server, "wait_hermes_ready", side_effect=self.ready),
            patch.object(server, "hermes", side_effect=self.fake_hermes),
            patch.object(server, "brain_exec", side_effect=self.brain),
            patch.object(server, "docker", side_effect=self.fake_docker),
            patch.object(server, "engine", return_value="engine-1"),
            patch.object(server, "restart_hermes", side_effect=self.restart),
            patch.object(server, "WATCH_EVERY_S", 0.01),
            patch.object(server, "_stopped_turn", False),
        ]
        for p in self.patches:
            p.start()
        self.claude()

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.tmp.cleanup()

    def claude(self):
        server.save_state(name="Merlin", brain={"kind": "claude", "provider": "anthropic", "model": "claude",
                                                 "label": "Claude account"}, verified=False)

    async def ready(self, timeout=60):
        return True

    async def restart(self):
        self.calls.append(("restart",))
        server._stopped_turn = False

    def brain(self, command, payload=None, **_):
        self.calls.append(("brain", command))
        if command == "usage":
            return self.usage
        return {}

    def fake_docker(self, *args, **_):
        if args[0] == "logs":
            self.calls.append(("logs", args[2]))
            shown = self.log if len([c for c in self.calls if c[0] == "logs"]) > self.log_after else []
            return types.SimpleNamespace(returncode=0, stdout="", stderr="\n".join(shown) + "\n")
        return types.SimpleNamespace(returncode=0, stdout="", stderr="")

    async def fake_hermes(self, method, path, body=None, **_):
        self.calls.append((method, path))
        if path == "/api/sessions":
            return 200, {"object": "hermes.session", "session": {"id": "api_1"}}
        if path.endswith("/chat"):
            if self.hang:
                await asyncio.sleep(3600)
            return 200, self.reply
        return 200, {}

    def post(self, path, limit=10):
        async def run():
            async with TestClient(TestServer(server.build_app())) as client:
                response = await asyncio.wait_for(client.post(path), limit)
                return response.status, json.loads(await response.text())
        return asyncio.run(run())

    def state(self):
        return json.loads((self.root / "setup.json").read_text())

    # 1. Out of usage: within seconds, with the reset time and what to do.
    def test_claude_out_of_usage_answers_at_once_with_the_reset_time(self):
        self.hang, self.usage, self.log = True, SPENT, [CLAUDE_429, CLAUDE_RETRY]
        status, data = self.post("/api/verify", limit=5)
        self.assertEqual(status, 502, data)
        self.assertEqual(data["error"], "This Claude account is out of usage until 11:47 UTC. "
                                        "Sign in with another account or choose another brain.")
        self.assertEqual(data["usageLimit"], {"who": "This Claude account", "what": "usage",
                                              "resetAt": RESET_AT,
                                              "fix": "Sign in with another account or choose another brain."})
        self.assertNotIn("no reply in time", json.dumps(data))
        self.assertFalse(data.get("brainRejected"))
        self.assertFalse(self.state()["verified"])
        self.assertIn(("DELETE", "/api/sessions/api_1"), self.calls)

    def test_the_usage_check_alone_stops_the_wait(self):
        """Claude's usage API says the plan is used up: no need to wait for Hermes's own try."""
        self.hang, self.usage = True, SPENT
        status, data = self.post("/api/verify", limit=5)
        self.assertEqual(status, 502, data)
        self.assertIn("out of usage until 11:47 UTC", data["error"])
        self.assertEqual(data["detail"], "Current session: 100% used")

    def test_hermes_429_without_a_usage_reading_still_answers_at_once(self):
        self.hang, self.usage, self.log, self.log_after = True, {"known": False}, [TITLE_429, CLAUDE_429], 2
        status, data = self.post("/api/verify", limit=5)
        self.assertEqual(status, 502, data)
        self.assertEqual(data["error"], "This Claude account is out of usage. "
                                        "Sign in with another account or choose another brain.")
        self.assertIsNone(data["usageLimit"]["resetAt"])
        self.assertIn("HTTP 429: This request would exceed your account's rate limit", data["detail"])

    def test_chatgpt_out_of_usage(self):
        server.save_state(brain={"kind": "chatgpt", "provider": "openai-codex", "model": "gpt-6-sol",
                                 "label": "ChatGPT account"})
        self.hang, self.log = True, [CODEX_429]
        self.usage = dict(SPENT, provider="openai-codex", window="Session")
        status, data = self.post("/api/verify", limit=5)
        self.assertEqual(status, 502, data)
        self.assertTrue(data["error"].startswith("This ChatGPT account is out of usage until 11:47 UTC."), data)
        self.assertEqual(data["usageLimit"]["who"], "This ChatGPT account")

    def test_a_limit_hermes_gave_up_on_by_itself_gets_the_same_answer(self):
        server.save_state(brain={"kind": "chatgpt", "provider": "openai-codex", "label": "ChatGPT account"})
        self.reply, self.usage = CODEX_GAVE_UP, dict(SPENT, provider="openai-codex")
        status, data = self.post("/api/verify")
        self.assertEqual(status, 502, data)
        self.assertIn("This ChatGPT account is out of usage until", data["error"])
        self.assertEqual(data["detail"], "HTTP 429: The usage limit has been reached")
        self.assertFalse(data.get("planRefused"))

    def test_a_key_without_credits_says_so(self):
        server.save_state(brain={"kind": "apikey", "provider": "anthropic", "label": "Anthropic key"})
        self.reply = NO_CREDITS
        status, data = self.post("/api/verify")
        self.assertEqual(status, 502, data)
        self.assertEqual(data["error"], "This Anthropic key is out of credits. Use another key or choose another brain.")
        self.assertEqual(data["usageLimit"]["what"], "credits")
        self.assertNotIn(("brain", "usage"), self.calls)   # a key has no plan usage to read

    # 2. Other provider errors: the real reason right away.
    def test_a_provider_that_is_down_says_so_instead_of_timing_out(self):
        self.hang, self.log = True, [OVERLOADED, RECOVERY]
        status, data = self.post("/api/verify", limit=5)
        self.assertEqual(status, 502, data)
        self.assertEqual(data["providerDown"], "Claude")
        self.assertIn("Claude isn't answering right now", data["error"])
        self.assertEqual(data["detail"], "HTTP 529: Overloaded")
        self.assertNotIn("usageLimit", data)

    def test_a_refusal_hermes_does_not_retry_is_left_to_the_turn(self):
        self.assertIsNone(server.engine_trouble(0))
        self.log = [CLAUDE_401]
        self.assertIsNone(server.engine_trouble(0))
        self.log = [TITLE_429]
        self.assertIsNone(server.engine_trouble(0))
        self.log = [CLAUDE_401, CODEX_429]
        self.assertEqual(server.engine_trouble(0), {"kind": "usage",
                                                    "said": "HTTP 429: The usage limit has been reached"})

    # 4. A working account still gets its first reply.
    def test_a_working_account_wakes_up_as_before(self):
        status, data = self.post("/api/verify")
        self.assertEqual(status, 200, data)
        self.assertEqual(data["reply"], "Hello, I'm Merlin, glad to be awake.")
        self.assertTrue(self.state()["verified"])
        self.assertNotIn(("restart",), self.calls)

    def test_the_stopped_turn_ends_with_the_engine_before_the_next_wake_up(self):
        self.hang, self.log = True, [CLAUDE_429]
        self.post("/api/verify", limit=5)
        self.assertTrue(server._stopped_turn)
        self.hang, self.log = False, []
        status, data = self.post("/api/verify")
        self.assertEqual(status, 200, data)
        self.assertEqual(self.calls.count(("restart",)), 1)
        self.assertFalse(server._stopped_turn)

    def test_reset_time_words(self):
        self.assertEqual(server._reset_words(None), "")
        self.assertEqual(server._reset_words("soon"), "")
        self.assertRegex(server._reset_words("2030-01-02T03:04:05Z"), r"^ until Wed 02 Jan 03:04 UTC$")

    # 1. The page: Change account, the reset time in the Mac's own time.
    def test_page_offers_change_account_with_the_local_reset_time(self):
        page = (SETUP / "static/index.html").read_text()
        body = page.split("async function verify()", 1)[1].split("\n}\n", 1)[0]
        limit = body.split("if (err.data?.usageLimit) {", 1)[1].split("return\n", 1)[0]
        self.assertIn("untilWords(limit.resetAt)", limit)
        self.assertIn("'Change account'", limit)
        self.assertIn("$('#next3').onclick = () => changeAccount(brain)", limit)
        change = page.split("function changeAccount(brain) {", 1)[1].split("\n}\n", 1)[0]
        self.assertIn("show(2)", change)
        self.assertIn("choice.click()", change)
        self.assertIn("toLocaleTimeString", page.split("function untilWords(iso) {", 1)[1].split("\n}\n", 1)[0])
        self.assertIn("if (err.data?.providerDown) {", body)


class UsageReading(unittest.TestCase):
    """hermes_brain.py `usage` with Hermes's account-usage reader stubbed (its real output is checked in the rig)."""

    def run_usage(self, snapshot, provider="anthropic", env=None, importable=True):
        window = types.SimpleNamespace
        fetched = []
        account_usage = types.ModuleType("agent.account_usage")
        account_usage.fetch_account_usage = lambda p, **kw: fetched.append((p, kw)) or snapshot
        config = types.ModuleType("hermes_cli.config")
        config.read_raw_config = lambda: {"model": {"provider": provider}}
        config.get_env_value = lambda key: (env or {}).get(key)
        modules = {"hermes_cli": types.ModuleType("hermes_cli"), "hermes_cli.config": config,
                   "agent": types.ModuleType("agent")}
        if importable:
            modules["agent.account_usage"] = account_usage
        else:
            modules["agent.account_usage"] = None   # import fails, as on an engine without the reader
        brain = load(SETUP / "hermes_brain.py", "wizard_hermes_brain_usage_test")
        said = []
        with patch.dict(sys.modules, modules), patch.object(brain, "say", side_effect=said.append):
            brain.usage()
        self.window = window
        return said[-1], fetched

    @staticmethod
    def snap(windows, details=()):
        return types.SimpleNamespace(windows=tuple(windows), details=tuple(details), unavailable_reason=None)

    def test_a_used_up_session_window_is_out_until_it_resets(self):
        from datetime import datetime, timezone
        reset = datetime(2026, 12, 6, 11, 47, tzinfo=timezone.utc)
        w = types.SimpleNamespace
        said, fetched = self.run_usage(self.snap([
            w(label="Current session", used_percent=100.0, reset_at=reset, scope="account"),
            w(label="Current week", used_percent=63.0, reset_at=None, scope="account"),
            w(label="Opus week", used_percent=100.0, reset_at=None, scope="model")]),
            env={"ANTHROPIC_TOKEN": "sk-ant-oat01-abc"})
        self.assertEqual((said["out"], said["resetAt"], said["window"]),
                         (True, "2026-12-06T11:47:00+00:00", "Current session"))
        # The saved sign-in is read directly: Hermes's resolver hands back nothing once a 429 benched it.
        self.assertEqual(fetched, [("anthropic", {"api_key": "sk-ant-oat01-abc"})])

    def test_only_a_model_window_used_up_is_not_out(self):
        w = types.SimpleNamespace
        said, _ = self.run_usage(self.snap([
            w(label="Current session", used_percent=40.0, reset_at=None, scope="account"),
            w(label="Opus week", used_percent=100.0, reset_at=None, scope="model")]),
            env={"ANTHROPIC_TOKEN": "sk-ant-oat01-abc"})
        self.assertEqual((said["known"], said["out"]), (True, False))

    def test_paid_extra_usage_is_not_out(self):
        w = types.SimpleNamespace
        said, _ = self.run_usage(self.snap(
            [w(label="Session", used_percent=100.0, reset_at=None, scope="account")],
            details=["Credits balance: $12.00"]), provider="openai-codex")
        self.assertFalse(said["out"])

    def test_nothing_to_read_is_unknown(self):
        said, fetched = self.run_usage(None, env={})
        self.assertEqual(said, {"provider": "anthropic", "known": False})
        self.assertEqual(fetched, [])
        said, _ = self.run_usage(None, provider="openrouter")
        self.assertEqual(said, {"provider": "openrouter", "known": False})
        said, _ = self.run_usage(None, importable=False)
        self.assertEqual(said, {"provider": "anthropic", "known": False})


if __name__ == "__main__":
    unittest.main()
