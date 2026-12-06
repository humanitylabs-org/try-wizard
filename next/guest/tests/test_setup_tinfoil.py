"""try-wizard#227: a new Mac's setup offers Tinfoil and finishes with it, on the Agent Service every Mac disk runs.

The 0.4.0 Mac disk's Agent Service (24a2b3ac) has no GET /wizard/v1/private-first (404), so the private-first
hand-over (try-wizard#134) never runs there and the brain step used to show only ChatGPT and an API key. The same
Agent Service makes private Tinfoil agents (/wizard/v1/agents, agent-options lists Tinfoil + the Private preset) and
the guest's agent runtime reads the owner's key from runtime-secrets/tinfoil-key. So setup now offers Tinfoil on
every box (James, 30 Nov: private mode is standard): without the route it takes the key, makes the private agent,
wakes that agent and opens its Chats.

Runs the real setup server in process (aiohttp test client); the Agent Service and Hermes are test doubles shaped
after the disk's Agent Service (server/agents-http.mjs at 24a2b3ac).
"""
import asyncio
import importlib.util
import json
import os
from pathlib import Path
import re
import stat
import tempfile
import unittest
from unittest.mock import patch

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

SETUP = Path(__file__).resolve().parents[1] / "overlay/opt/wizard/setup"
KEY = "tk_" + "A1b2C3d4" * 6
OTHER_KEY = "tk_" + "Z9y8X7w6" * 6


def load_server():
    spec = importlib.util.spec_from_file_location("wizard_setup_server_tinfoil_test", SETUP / "server.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load_server()

OPTIONS = {"harnesses": [{"id": "hermes", "label": "Hermes"}],
           "providers": [{"id": "tinfoil", "label": "Tinfoil (confidential)", "confidential": True,
                          "models": [{"id": "glm-5-3", "label": "GLM 5.3"}]}],
           "presets": [{"id": "private", "label": "Private", "privacy": "private"},
                       {"id": "standard", "label": "Standard", "privacy": "standard"}],
           "binding_apps": []}


class OldAgentService:
    """The Mac disk's Agent Service: no private-first route, but agents (and optionally none at all)."""

    def __init__(self, agents_route=True):
        self.agents_route = agents_route
        self.agents = {}
        self.calls = []
        self.status_after_start = "running"

    def public(self, agent):
        return {**agent, "status": agent.get("_status", "stopped"), "status_detail": agent.get("_detail", "")}

    async def __call__(self, method, path, body=None, *, timeout=60, headers=None):
        self.calls.append((method, path, body, dict(headers or {})))
        if path == server.PRIVATE_FIRST_STATE:
            return 404, {"error": "not_found"}
        if not self.agents_route and path.startswith("/wizard/v1/agent"):
            return 404, {"error": "not_found"}
        if path == "/wizard/v1/agent-options":
            return 200, OPTIONS
        if path == "/wizard/v1/agents" and method == "GET":
            return 200, {"agents": [self.public(a) for a in self.agents.values()]}
        if path == "/wizard/v1/agents" and method == "POST":
            agent_id = re.sub(r"[^a-z0-9]+", "-", body["label"].lower()).strip("-")
            agent = {"id": agent_id, "label": body["label"], "harness": "hermes", "privacy": "private",
                     "model": {"provider": body["model"]["provider"], "model": body["model"]["model"],
                               "allowed_models": [body["model"]["model"]], "fallback": False},
                     "permissions": {"preset": body["permissions"]["preset"]}, "_status": "starting"}
            self.agents[agent_id] = agent
            return 201, {"agent": self.public(agent)}
        match = re.fullmatch(r"/wizard/v1/agents/([a-z0-9-]+)(?:/(start|stop))?", path)
        if match:
            agent = self.agents.get(match.group(1))
            if not agent:
                return 404, {"error": "agent_not_found"}
            if match.group(2):
                agent["_status"] = self.status_after_start if match.group(2) == "start" else "stopped"
                return 202, {"agent": self.public(agent)}
            return 200, {"agent": self.public(agent)}
        if path.startswith("/wizard/hermes/"):
            return 200, {"ok": True}
        return 404, {"error": "not_found"}

    def named(self, method, path):
        return [c for c in self.calls if c[0] == method and c[1] == path]


class TinfoilWithoutPrivateFirstRoute(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.root = base / "state"
        self.root.mkdir()
        self.runtipi = base / "runtipi"
        (self.runtipi / "app-data/wizardapps/wizard-shell/data").mkdir(parents=True)
        self.secrets = self.runtipi / "app-data/wizard-os/runtime-secrets"
        self.secrets.mkdir(parents=True, mode=0o700)
        self.key_file = self.secrets / "tinfoil-key"
        self.env = patch.dict(os.environ, {}, clear=False)
        self.env.start()
        os.environ.pop("WIZARD_PRIVATE_FIRST", None)
        self.brains = []
        self.patches = [
            patch.object(server, "ROOT", self.root),
            patch.object(server, "STATE_PATH", self.root / "setup.json"),
            patch.object(server, "PORTRAIT_PATH", self.root / "portrait"),
            patch.object(server, "RUNTIPI", self.runtipi),
            patch.object(server, "TINFOIL_KEY_FILE", self.key_file),
            patch.object(server, "AGENTS_DIR", self.runtipi / "app-data/wizard-os/agents"),
            patch.object(server, "brain_exec", side_effect=lambda command, payload=None, timeout=120: self.brains.append(command) or {}),
        ]
        for p in self.patches:
            p.start()
        server.save_state(name="QA Wizard")

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.env.stop()
        self.tmp.cleanup()

    def run_with(self, service, steps, hermes=None):
        async def run():
            extra = [patch.object(server, "shell", service)]
            if hermes:
                extra.append(patch.object(server, "hermes", side_effect=hermes))
            for p in extra:
                p.start()
            try:
                async with TestClient(TestServer(server.build_app())) as client:
                    out = []
                    for method, path, body in steps:
                        response = await client.request(method, path, json=body, allow_redirects=False)
                        text = await response.text()
                        try:
                            data = json.loads(text)
                        except ValueError:
                            data = {"location": response.headers.get("Location")}
                        out.append((response.status, data))
                    return out
            finally:
                for p in reversed(extra):
                    p.stop()
        return asyncio.run(run())

    def state(self):
        return json.loads((self.root / "setup.json").read_text())

    # ── offered ──

    def test_old_agent_service_offers_tinfoil_with_the_key_here(self):
        [(status, state)] = self.run_with(OldAgentService(), [("GET", "/api/state", None)])
        self.assertEqual(status, 200)
        self.assertEqual(state["privateFirst"], {"on": False, "supported": False, "privateAgent": None, "offered": True})

    def test_env_zero_still_hides_and_refuses_it(self):
        os.environ["WIZARD_PRIVATE_FIRST"] = "0"
        service = OldAgentService()
        (_, state), (status, body) = self.run_with(service, [
            ("GET", "/api/state", None), ("POST", "/api/brain/private", {"key": KEY})])
        self.assertFalse(state["privateFirst"]["offered"])
        self.assertEqual(status, 409, body)
        self.assertFalse(self.key_file.exists())
        self.assertEqual(service.named("POST", "/wizard/v1/agents"), [])

    # ── connect ──

    def test_tinfoil_key_makes_the_private_agent(self):
        service = OldAgentService()
        [(status, body)] = self.run_with(service, [("POST", "/api/brain/private", {"key": "  " + KEY + "\n"})])
        self.assertEqual(status, 200, body)
        self.assertNotIn("target", body, "setup continues with the wake-up check, no hand-over")
        # The key is only in the file the guest's agent runtime reads, owner-only.
        self.assertEqual(self.key_file.read_text(), KEY + "\n")
        self.assertEqual(stat.S_IMODE(self.key_file.stat().st_mode), 0o600)
        self.assertNotIn(KEY, json.dumps(body))
        self.assertNotIn(KEY, (self.root / "setup.json").read_text())
        [create] = service.named("POST", "/wizard/v1/agents")
        self.assertNotIn(KEY, json.dumps(create[2]), "the Agent Service never gets the key")
        self.assertEqual(create[2], {"label": "QA Wizard", "harness": "hermes",
                                     "model": {"provider": "tinfoil", "model": "glm-5-3"},
                                     "permissions": {"preset": "private"}})
        self.assertEqual(create[3].get("Idempotency-Key"), server.PRIVATE_AGENT_IDEMPOTENCY)
        brain = self.state()["brain"]
        self.assertEqual(brain, {"kind": "private", "provider": "tinfoil", "model": "glm-5-3", "agent": "qa-wizard",
                                 "label": "Tinfoil (private)"})
        self.assertFalse(self.state().get("verified"))
        self.assertFalse(self.state().get("done"))
        self.assertEqual(self.brains, [], "the main Hermes is not touched")

    def test_retry_reuses_the_agent_and_a_new_key_restarts_it(self):
        service = OldAgentService()
        self.run_with(service, [("POST", "/api/brain/private", {"key": KEY})])
        service.agents["qa-wizard"]["_status"] = "running"
        service.calls.clear()
        [(status, _)] = self.run_with(service, [("POST", "/api/brain/private", {"key": KEY})])
        self.assertEqual(status, 200)
        self.assertEqual(service.named("POST", "/wizard/v1/agents"), [], "no second agent")
        self.assertEqual(service.named("POST", "/wizard/v1/agents/qa-wizard/stop"), [], "same key: no restart")
        self.assertEqual(len(service.named("POST", "/wizard/v1/agents/qa-wizard/start")), 1)
        service.calls.clear()
        [(status, _)] = self.run_with(service, [("POST", "/api/brain/private", {"key": OTHER_KEY})])
        self.assertEqual(status, 200)
        order = [c[1] for c in service.calls if c[0] == "POST"]
        self.assertEqual(order, ["/wizard/v1/agents/qa-wizard/stop", "/wizard/v1/agents/qa-wizard/start"])
        self.assertEqual(self.key_file.read_text(), OTHER_KEY + "\n")

    def test_missing_or_broken_key_is_refused_in_plain_words(self):
        service = OldAgentService()
        out = self.run_with(service, [("POST", "/api/brain/private", {}),
                                      ("POST", "/api/brain/private", {"key": "short"}),
                                      ("POST", "/api/brain/private", {"key": "tk_" + "x" * 20 + " " + "y" * 20})])
        self.assertIn("dash.tinfoil.sh", out[0][1]["error"])
        for status, body in out:
            self.assertEqual(status, 400, body)
        self.assertFalse(self.key_file.exists())
        self.assertEqual(service.named("POST", "/wizard/v1/agents"), [])

    def test_a_box_that_cannot_make_private_agents_says_so(self):
        service = OldAgentService(agents_route=False)
        [(status, body)] = self.run_with(service, [("POST", "/api/brain/private", {"key": KEY})])
        self.assertEqual((status, body["error"]), (409, server.PRIVATE_UNAVAILABLE))
        self.assertFalse(self.key_file.exists())

    def test_no_runtime_secrets_folder_says_so(self):
        for p in self.secrets.iterdir():
            p.unlink()
        self.secrets.rmdir()
        [(status, body)] = self.run_with(OldAgentService(), [("POST", "/api/brain/private", {"key": KEY})])
        self.assertEqual((status, body["error"]), (409, server.PRIVATE_UNAVAILABLE))

    # ── wake-up check and first chat through the private agent ──

    def private_state(self):
        server.save_state(brain={"kind": "private", "provider": "tinfoil", "model": "glm-5-3", "agent": "qa-wizard",
                                 "label": "Tinfoil (private)"}, verified=False)

    def test_wake_up_check_asks_the_private_agent(self):
        self.private_state()
        seen = []

        async def hermes(method, path, body=None, **kw):
            seen.append((method, path, kw.get("target")))
            if path == "/api/sessions":
                return 200, {"session": {"id": "api_1"}}
            if path.endswith("/chat"):
                return 200, {"status": "completed", "message": {"role": "assistant", "content": "I'm QA Wizard."},
                             "usage": {"input_tokens": 9, "output_tokens": 5, "total_tokens": 14}}
            return 200, {}

        async def ready(agent_id, limit=0):
            return ("http://172.18.0.9:8642", "agent-key") if agent_id == "qa-wizard" else "gone"

        with patch.object(server, "wait_private_agent", side_effect=ready), \
                patch.object(server, "wait_hermes_ready", side_effect=AssertionError("main Hermes not asked")):
            [(status, body)] = self.run_with(OldAgentService(), [("POST", "/api/verify", None)], hermes=hermes)
        self.assertEqual(status, 200, body)
        self.assertEqual(body["reply"], "I'm QA Wizard.")
        self.assertTrue(self.state()["verified"])
        self.assertEqual({t for _, _, t in seen}, {("http://172.18.0.9:8642", "agent-key")})
        self.assertIn(("DELETE", "/api/sessions/api_1", ("http://172.18.0.9:8642", "agent-key")), seen)

    def test_a_key_tinfoil_refuses_goes_back_to_the_brain_step(self):
        self.private_state()
        refused = {"object": "hermes.session.chat.completion", "session_id": "api_1",
                   "message": {"role": "assistant", "content": "API call failed.\n\nProvider said: HTTP 401: "
                                                               "Incorrect API key provided."},
                   "usage": {"input_tokens": 0, "output_tokens": 0, "total_tokens": 0}}

        async def hermes(method, path, body=None, **kw):
            return (200, {"session": {"id": "api_1"}}) if path == "/api/sessions" else (200, refused)

        async def ready(agent_id, limit=0):
            return "http://172.18.0.9:8642", "agent-key"

        with patch.object(server, "wait_private_agent", side_effect=ready):
            [(status, body)] = self.run_with(OldAgentService(), [("POST", "/api/verify", None)], hermes=hermes)
        self.assertEqual(status, 502, body)
        self.assertTrue(body["brainRejected"])
        self.assertIn("Tinfoil didn't accept that key", body["error"])
        self.assertIn("HTTP 401: Incorrect API key provided", body["error"])
        self.assertFalse(self.state()["verified"])

    def test_a_wake_up_that_takes_too_long_says_it_did_not_answer(self):
        # Seen on the Mac disk under load: the first turn ran past 180 s and the owner got "could not save this to its
        # disk" (the timeout fell through to the generic error). It is a Wizard that didn't answer: Try again.
        self.private_state()

        async def hermes(method, path, body=None, **kw):
            if path == "/api/sessions":
                return 200, {"session": {"id": "api_1"}}
            if method == "DELETE":
                return 200, {}
            raise asyncio.TimeoutError()

        async def ready(agent_id, limit=0):
            return "http://172.18.0.9:8642", "agent-key"

        with patch.object(server, "wait_private_agent", side_effect=ready):
            [(status, body)] = self.run_with(OldAgentService(), [("POST", "/api/verify", None)], hermes=hermes)
        self.assertEqual(status, 502, body)
        self.assertIn("didn't answer", body["error"])
        self.assertEqual(body["detail"], "no reply in time")
        self.assertNotIn("brainRejected", body)
        self.assertFalse(self.state()["verified"])

    def test_an_agent_that_does_not_start_says_why(self):
        self.private_state()

        async def not_ready(agent_id, limit=0):
            return "provider_not_configured"

        with patch.object(server, "wait_private_agent", side_effect=not_ready):
            [(status, body)] = self.run_with(OldAgentService(), [("POST", "/api/verify", None)],
                                             hermes=AssertionError("not asked"))
        self.assertEqual(status, 503, body)
        self.assertIn("provider_not_configured", body["error"])

    def test_wait_reports_the_agent_service_status(self):
        service = OldAgentService()
        service.agents["qa-wizard"] = {"id": "qa-wizard", "privacy": "private", "model": {"provider": "tinfoil"},
                                       "_status": "error", "_detail": "provider_not_configured"}

        async def run():
            with patch.object(server, "shell", service):
                return await server.wait_private_agent("qa-wizard", limit=0)
        self.assertEqual(asyncio.run(run()), "provider_not_configured")

    def runtime_double(self, answers):
        """The guest's agent runtime (ops/agent-runtime/agent_runtime.py): POST /agents/<id>/apply with its token."""
        (self.secrets / "runtime-token").write_text("runtime-token-fixture\n")
        calls = []

        async def apply(request):
            calls.append((request.match_info["id"], request.headers.get("Authorization")))
            status, body = answers.pop(0) if answers else (200, {"ok": True})
            return web.json_response(body, status=status)
        app = web.Application()
        app.router.add_post("/agents/{id}/apply", apply)
        return app, calls

    def wait_with_runtime(self, service, answers, *, limit, healthy_after=None, containers=()):
        """wait_private_agent against the runtime double; with healthy_after=N the agent's Hermes answers once the
        runtime has been asked N times (the Agent Service then reports it running)."""
        app, calls = self.runtime_double(answers)

        async def run():
            health = web.Application()

            async def ok(_request):
                return web.json_response({"status": "ok"})
            health.router.add_get("/health", ok)
            runners = []
            ports = []
            for one in (app, health):
                runner = web.AppRunner(one)
                await runner.setup()
                site = web.TCPSite(runner, "127.0.0.1", 0)
                await site.start()
                runners.append(runner)
                ports.append(site._server.sockets[0].getsockname()[1])

            async def shell(method, path, body=None, **kw):
                if healthy_after is not None and len(calls) >= healthy_after:
                    service.agents["qa-wizard"]["_status"] = "running"
                return await service(method, path, body, **kw)

            async def target(_id):
                return f"http://127.0.0.1:{ports[1]}", "agent-key"
            def docker(*args, **_):
                class R:   # `docker ps` for the agent's containers
                    stdout = "".join(f"{n}\n" for n in containers)
                return R()
            try:
                with patch.object(server, "shell", shell), \
                        patch.object(server, "docker", side_effect=docker), \
                        patch.object(server, "private_agent_target", side_effect=target), \
                        patch.object(server, "AGENT_RUNTIME_URL", f"http://127.0.0.1:{ports[0]}"), \
                        patch.object(server, "AGENT_RUNTIME_TOKEN_FILE", self.secrets / "runtime-token"), \
                        patch.object(server, "PRIVATE_AGENT_RETRY_S", 0.2):
                    return await server.wait_private_agent("qa-wizard", limit=limit)
            finally:
                for runner in runners:
                    await runner.cleanup()
        return asyncio.run(run()), calls

    def test_a_failed_first_install_is_installed_again_until_it_works(self):
        # try-wizard#254: the Agent Service installs the agent once, when it is made. Right after boot Runtipi was still
        # starting (`GET /marketplace/all -> 404`), the runtime said runtime_failed, and nothing ever installed it
        # again: Try again only waited 10 minutes and Connect's /start can't install. Setup asks the runtime again.
        service = OldAgentService()
        service.agents["qa-wizard"] = {"id": "qa-wizard", "privacy": "private", "model": {"provider": "tinfoil"},
                                       "_status": "error", "_detail": "runtime_failed"}
        found, calls = self.wait_with_runtime(service, [(502, {"error": "runtime_failed"})], limit=10, healthy_after=2)
        self.assertEqual(found[1], "agent-key")
        self.assertEqual(calls, [("qa-wizard", "Bearer runtime-token-fixture")] * 2)

    def test_without_the_runtime_token_it_only_waits(self):
        service = OldAgentService()
        service.agents["qa-wizard"] = {"id": "qa-wizard", "privacy": "private", "model": {"provider": "tinfoil"},
                                       "_status": "error", "_detail": "runtime_failed"}

        async def run():
            with patch.object(server, "shell", service), \
                    patch.object(server, "AGENT_RUNTIME_URL", "http://127.0.0.1:9"), \
                    patch.object(server, "AGENT_RUNTIME_TOKEN_FILE", self.secrets / "absent"):
                return await server.wait_private_agent("qa-wizard", limit=0.5)
        self.assertEqual(asyncio.run(run()), "runtime_failed")

    def test_an_install_that_keeps_failing_says_the_runtime_reason(self):
        service = OldAgentService()
        service.agents["qa-wizard"] = {"id": "qa-wizard", "privacy": "private", "model": {"provider": "tinfoil"},
                                       "_status": "error", "_detail": "runtime_failed"}
        answers = [(409, {"error": "install_missing"})] * 50
        why, calls = self.wait_with_runtime(service, answers, limit=3)
        self.assertEqual(why, "install_missing")
        self.assertGreaterEqual(len(calls), 2)

    def test_after_its_install_worked_setup_waits_for_the_agent_instead_of_reinstalling(self):
        # The Agent Service keeps its old error until the agent's Hermes answers; reinstalling every 20 s would restart a
        # Hermes that is still starting.
        service = OldAgentService()
        service.agents["qa-wizard"] = {"id": "qa-wizard", "privacy": "private", "model": {"provider": "tinfoil"},
                                       "_status": "error", "_detail": "runtime_failed"}
        why, calls = self.wait_with_runtime(service, [], limit=1.5)
        self.assertEqual(len(calls), 1)
        self.assertEqual(why, "starting")

    def test_try_again_while_its_container_starts_does_not_restart_it(self):
        # A second Try again after an install worked: the Agent Service still says runtime_failed (its Hermes isn't up
        # yet), but the agent's container runs. Installing again would stop and start a Hermes that is booting.
        service = OldAgentService()
        service.agents["qa-wizard"] = {"id": "qa-wizard", "privacy": "private", "model": {"provider": "tinfoil"},
                                       "_status": "error", "_detail": "runtime_failed"}
        why, calls = self.wait_with_runtime(service, [], limit=1,
                                            containers=["agent-qa-wizard_wizardapps-agent-qa-wizard-1"])
        self.assertEqual(calls, [])
        self.assertEqual(why, "starting")

    def test_an_agent_that_runs_but_does_not_answer_yet_is_not_reinstalled(self):
        service = OldAgentService()
        service.agents["qa-wizard"] = {"id": "qa-wizard", "privacy": "private", "model": {"provider": "tinfoil"},
                                       "_status": "error", "_detail": "not_responding"}
        why, calls = self.wait_with_runtime(service, [], limit=1)
        self.assertEqual(calls, [])
        self.assertEqual(why, "not_responding")

    def test_wait_returns_the_agent_hermes_when_it_answers(self):
        agents = self.runtipi / "app-data/wizard-os/agents/qa-wizard"
        agents.mkdir(parents=True)
        (agents / "runtime.key").write_text("agent-key\n")
        service = OldAgentService()
        service.agents["qa-wizard"] = {"id": "qa-wizard", "privacy": "private", "model": {"provider": "tinfoil"},
                                       "_status": "running"}

        async def run():
            health = web.Application()
            seen = []

            async def ok(request):
                seen.append(request.headers.get("Authorization"))
                return web.json_response({"status": "ok"})
            health.router.add_get("/health", ok)
            runner = web.AppRunner(health)
            await runner.setup()
            site = web.TCPSite(runner, "127.0.0.1", 0)
            await site.start()
            port = site._server.sockets[0].getsockname()[1]

            def docker(*args, **_):
                class R:
                    stdout = "agent-qa-wizard_wizard-os-agents-agent-qa-wizard-1\n" if args[0] == "ps" else "127.0.0.1 \n"
                return R()
            try:
                with patch.object(server, "shell", service), patch.object(server, "docker", side_effect=docker):
                    got = await server.private_agent_target("qa-wizard")
                    self.assertEqual(got, ("http://127.0.0.1:8642", "agent-key"))
                    async def target(_id):
                        return f"http://127.0.0.1:{port}", "agent-key"
                    with patch.object(server, "private_agent_target", side_effect=target):
                        return await server.wait_private_agent("qa-wizard", limit=5), seen
            finally:
                await runner.cleanup()
        found, seen = asyncio.run(run())
        self.assertEqual(found[1], "agent-key")
        self.assertEqual(seen, ["Bearer agent-key"])

    def test_first_chat_lives_in_the_private_agent_and_the_window_opens_its_chats(self):
        self.private_state()
        server.save_state(verified=True)
        service = OldAgentService()
        (status, body), (redirect, where) = self.run_with(service, [("POST", "/api/finish", None), ("GET", "/", None)])
        self.assertEqual(status, 200, body)
        self.assertEqual(body["target"], f"{server.PUBLIC_UX_ORIGIN}{server.UX_PATH}?agent=qa-wizard")
        hermes_calls = [c for c in service.calls if c[1].startswith("/wizard/hermes/")]
        self.assertEqual(len(hermes_calls), 3)
        for method, path, payload, _ in hermes_calls:
            self.assertEqual(payload.get("agent"), "qa-wizard", (method, path))
        self.assertTrue(self.state()["done"])
        self.assertEqual((redirect, where["location"]), (302, f"{server.PUBLIC_UX_ORIGIN}{server.UX_PATH}?agent=qa-wizard"))


class PageOffersTinfoil(unittest.TestCase):
    def setUp(self):
        self.html = (SETUP / "static/index.html").read_text()

    def test_tinfoil_is_offered_unless_forced_off_and_asks_for_the_key_here(self):
        self.assertIn("const offered = on || pf.offered === true", self.html)
        self.assertIn("tinfoil.classList.toggle('hidden', !offered)", self.html)
        self.assertIn('<input id="tinfoilKey" type="password"', self.html)
        self.assertIn("dash.tinfoil.sh", self.html)
        # Every box: the key is asked here (try-wizard#303: also with the private-first route), and the page goes on
        # to the wake-up check, never straight to the Wizard UX.
        self.assertIn("$('#sub-private').classList.toggle('show', brainKind === 'private')", self.html)
        self.assertIn("JSON.stringify({ key: $('#tinfoilKey').value })", self.html)
        self.assertNotIn("tinfoilHere", self.html)
        self.assertNotIn("You sign in to Tinfoil in the next step", self.html)
        self.assertIn("if (brain?.kind === 'private')", self.html)


if __name__ == "__main__":
    unittest.main()
