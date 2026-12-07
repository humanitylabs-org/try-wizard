"""try-wizard#134: a fresh Mac starts private first (wizard-os DECISIONS #115, spec/AGENTS.md section 10).

Since try-wizard#171 a fresh Mac opens the front door standard first (no `?private_first=1`); private first runs when
the box asks for it or an older Mac sends `?private_first=1`. The old `PrivateFirstSetup` and `StandardFirstSetup`
switches are gone. With it on, the
setup's brain step leads with Tinfoil, runs none of its own brains (no ChatGPT device flow, no API key into Hermes'
.env), switches the box's `wizard/private-first-setup` on in the owner's Look file and gives the owner's Tinfoil key
to the wizard-tinfoil app on the box, whose hand-off has the Agent Service make the private agent the default.
try-wizard#303: setup then waits until that agent answers the owner's first chat (opened through the Agent Service)
before it is done, and the window opens on that agent (it used to hand over to the Welcome before the agent existed:
the window kept the switched-off standard agent and the first chat got 503). Claude and ChatGPT are only offered as a
separate second agent.

Runs the real setup server in process (aiohttp test client); the Agent Service is a fake behind `shell()`.
"""
import asyncio
import importlib.util
import json
import os
from pathlib import Path
import re
import tempfile
import unittest
from unittest.mock import patch

from aiohttp.test_utils import TestClient, TestServer

SETUP = Path(__file__).resolve().parents[1] / "overlay/opt/wizard/setup"
REPO = Path(__file__).resolve().parents[3]


def load_server():
    spec = importlib.util.spec_from_file_location("wizard_setup_server_private_first_test", SETUP / "server.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load_server()


class FakeAgentService:
    """GET /wizard/v1/private-first and the Pages file API for Pages/wizard-look/look.json."""

    def __init__(self, route=True, on=False, look=None, stale_reads=0, starting=0, refusing=0, replies=True):
        self.route, self.on, self.look, self.version = route, on, look, ("v1" if look is not None else None)
        self.calls = []
        # try-wizard#303: the private agent the Tinfoil hand-off makes (None until then), how many reads it is still
        # `starting`, how many chat calls it refuses with 503 agent_unavailable meanwhile, and whether it replies.
        self.private_agent, self.starting, self.refusing, self.replies = None, starting, refusing, replies
        self.sessions, self.runs = {}, []
        self.conflicts = 0
        # Reads after a save that still answer the old value (the Agent Service's 3 s switch cache).
        self.stale_reads, self.stale_left, self.answered = stale_reads, 0, []

    async def __call__(self, method, path, body=None, *, timeout=60, headers=None):
        self.calls.append((method, path, body))
        if path == server.PRIVATE_FIRST_STATE:
            if not self.route:
                return 404, {"error": "not_found"}
            on = self.on
            if self.stale_left:
                self.stale_left -= 1
                on = not self.on
            self.answered.append(on)
            return 200, {"schema": "wizard.private-first/1", "on": on, "standard_agent": "hermes",
                         "private_agent": self.private_agent, "standard_on": self.private_agent is None}
        if self.private_agent and path == f"/wizard/v1/agents/{self.private_agent}":
            status = "starting" if self.starting > 0 else "running"
            self.starting -= 1
            return 200, {"agent": {"id": self.private_agent, "privacy": "private", "status": status}}
        if path.startswith("/wizard/hermes/"):
            agent = body.get("agent") if isinstance(body, dict) else (path.split("agent=")[1] if "agent=" in path else None)
            if agent != self.private_agent:
                return 404, {"error": "agent_not_found"}
            if self.refusing > 0:
                self.refusing -= 1
                return 503, {"error": "agent_unavailable", "check": "agent.history"}
            if method == "POST" and path == "/wizard/hermes/api/sessions":
                self.sessions[body["id"]] = {"title": None, "messages": []}
                return 201, {"session": {"id": body["id"]}}
            if method == "PATCH" and path.startswith("/wizard/hermes/api/sessions/"):
                self.sessions[path.rsplit("/", 1)[1]]["title"] = body.get("title")
                return 200, {"ok": True}
            if method == "POST" and path == "/wizard/hermes/v1/runs":
                self.runs.append(body)
                chat = self.sessions[body["session_id"]]["messages"]
                chat.append({"role": "user", "content": body["input"]})
                if self.replies:
                    chat.append({"role": "assistant", "content": [{"type": "text", "text": "Hello, I'm Merlin."}]})
                return 201, {"run_id": f"run_{len(self.runs)}"}
            if method == "GET" and "/messages" in path:
                sid = path.split("/wizard/hermes/api/sessions/")[1].split("/")[0]
                return (200, {"messages": self.sessions[sid]["messages"]}) if sid in self.sessions else (404, {})
        if path == server.LOOK_FILE and method == "GET":
            if self.look is None:
                return 404, {"error": "file_not_found", "exists": False}
            return 200, {"exists": True, "text": self.look, "version": self.version}
        if path == server.LOOK_FILE and method == "PUT":
            if self.conflicts:
                self.conflicts -= 1
                self.look, self.version = json.dumps({"version": 1, "skin": {"id": "nebula", "at": 7}, "tweaks": {}}), "v9"
                return 409, {"error": "stale_version"}
            if body.get("version") != self.version:
                return 409, {"error": "stale_version"}
            self.look, self.version = body["text"], "v2"
            # The Agent Service reads the switch from this file (channels-switch.mjs lookSwitchOn).
            look = json.loads(self.look)
            on = look.get("version") == 1 and look.get("tweaks", {}).get(server.PRIVATE_FIRST_SWITCH, {}).get("on") is True
            if on != self.on:
                self.stale_left = self.stale_reads
            self.on = on
            return 200, {"exists": True, "version": "v2"}
        return 404, {"error": "not_found"}


class FakeTinfoil:
    """The wizard-tinfoil app's POST /api/connect (app/server.py): its trusted-page checks, a refused key's 400, and
    on a good key the private-first hand-off to the Agent Service (the private agent becomes the box's default)."""

    def __init__(self, service, refuse=False, hand_off=True):
        self.service, self.refuse, self.hand_off, self.calls = service, refuse, hand_off, []

    async def __call__(self, method, url, body, headers, timeout):
        self.calls.append((method, url, body, dict(headers)))
        self.seen_on = list(self.service.answered)   # what the Agent Service had said when the key came
        origin = url.split("/api/")[0]
        assert headers.get("Origin") == origin and headers.get("X-Wizard-Request") == "1", headers
        if self.refuse:
            return 400, {"error": "Tinfoil didn't accept this key, or its enclave check failed. Nothing was saved."}
        if not self.service.on:
            return 200, {"chatIntegration": "registered", "error": None}   # private first off: main Hermes
        if not self.hand_off:
            return 200, {"chatIntegration": "unavailable", "keyVerified": True,
                         "error": "Tinfoil accepted your key, but your Wizard couldn't add Tinfoil to your agent "
                                  "(agent not reachable). Try again in a minute or open Troubleshoot."}
        self.service.private_agent = "private"
        return 200, {"chatIntegration": "private_agent", "keyVerified": True, "error": None}


KEY = "tk_" + "k" * 40
_real_sleep = asyncio.sleep


async def _no_sleep(_seconds):
    await _real_sleep(0)


class PrivateFirstSetup(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.root = base / "state"
        self.root.mkdir()
        self.runtipi = base / "runtipi"
        (self.runtipi / "app-data/wizardapps/wizard-shell/data").mkdir(parents=True)
        self.brains = []
        self.env = patch.dict(os.environ, {}, clear=False)
        self.env.start()
        os.environ.pop("WIZARD_PRIVATE_FIRST", None)
        self.patches = [
            patch.object(server, "ROOT", self.root),
            patch.object(server, "STATE_PATH", self.root / "setup.json"),
            patch.object(server, "PORTRAIT_PATH", self.root / "portrait"),
            patch.object(server, "VOICE_PATH", self.root / "voice.json"),
            patch.object(server, "RUNTIPI", self.runtipi),
            patch.object(server, "brain_exec", side_effect=lambda command, payload=None, timeout=120: self.brains.append(command) or {"kind": command}),
            patch.object(server, "restart_hermes", side_effect=self.no_restart),
        ]
        for p in self.patches:
            p.start()

    async def no_restart(self):
        return None

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.env.stop()
        self.tmp.cleanup()

    def run_with(self, service, steps, tinfoil=None):
        self.tinfoil = tinfoil or FakeTinfoil(service)
        async def run():
            with patch.object(server, "shell", service), patch.object(server, "_request", self.tinfoil), \
                    patch.object(server.asyncio, "sleep", new=_no_sleep):
                async with TestClient(TestServer(server.build_app())) as client:
                    out = []
                    for method, path, body in steps:
                        response = await client.request(method, path, json=body, allow_redirects=False)
                        out.append((response.status, await response.json() if response.content_type == "application/json"
                                    else {"location": response.headers.get("Location")}))
                    return out
        return asyncio.run(run())

    # ── off by default ──

    def test_off_by_default_the_old_brains_run(self):
        service = FakeAgentService()
        (state_status, state), (status, _) = self.run_with(service, [
            ("GET", "/api/state", None), ("POST", "/api/brain", {"kind": "apikey", "provider": "anthropic", "key": "sk-ant-" + "x" * 30})])
        self.assertEqual(state_status, 200)
        self.assertFalse(state["privateFirst"]["on"])
        self.assertEqual(status, 200)
        self.assertEqual(self.brains, ["apikey"])
        self.assertFalse(any(path == server.LOOK_FILE for _, path, _ in service.calls), "off never writes the Look file")

    def test_start_free_is_gone_from_setup(self):
        # try-wizard#208 (James, 30 Nov): setup no longer offers the Nous starter brain; the server refuses it
        # in plain words and never runs the Nous free-tier mint, and the page has no Start free button.
        [(status, body)] = self.run_with(FakeAgentService(), [("POST", "/api/brain", {"kind": "free"})])
        self.assertEqual((status, body["error"]), (400, server.FREE_GONE))
        self.assertEqual(self.brains, [])
        self.assertNotIn("brain", json.loads((self.root / "setup.json").read_text()) if (self.root / "setup.json").exists() else {})
        page = (SETUP / "static" / "index.html").read_text()
        self.assertNotIn('data-kind="free"', page)
        self.assertNotIn("Start free", page)
        self.assertNotIn("kind: 'free'", page)
        self.assertNotIn('"free"', (SETUP / "hermes_brain.py").read_text())

    def test_choosing_tinfoil_is_the_ask_on_a_box_with_the_route(self):
        # try-wizard#227: Tinfoil is offered on every box; with the route, choosing it turns private first on.
        # try-wizard#303: setup then gives the key to the Tinfoil app itself and waits for the private agent the
        # Agent Service makes, instead of handing over to the Welcome before it exists.
        service = FakeAgentService()
        (_, state), (status, body) = self.run_with(service, [("GET", "/api/state", None),
                                                             ("POST", "/api/brain/private", {"key": KEY})])
        self.assertTrue(state["privateFirst"]["offered"])
        self.assertTrue(state["privateFirst"]["supported"])
        self.assertEqual(status, 200, body)
        self.assertNotIn("target", body, "no hand-over: the page goes on to the wake-up check")
        self.assertTrue(service.on)
        [(method, url, sent, _)] = self.tinfoil.calls
        self.assertEqual((method, url, sent), ("POST", f"{server.TINFOIL_DEFAULT_ORIGIN}/api/connect", {"apiKey": KEY}))
        saved = json.loads((self.root / "setup.json").read_text())
        self.assertFalse(saved.get("done"), "not done until the private agent has answered")
        self.assertEqual(saved["brain"]["agent"], "private")
        self.assertEqual(saved["brain"]["via"], server.VIA_PRIVATE_FIRST)
        self.assertTrue(saved["privateFirst"])

    def test_private_brain_refused_when_forced_off(self):
        os.environ["WIZARD_PRIVATE_FIRST"] = "0"
        service = FakeAgentService()
        [(status, body)] = self.run_with(service, [("POST", "/api/brain/private", {})])
        self.assertEqual(status, 409)
        self.assertNotIn("done", json.loads((self.root / "setup.json").read_text()) if (self.root / "setup.json").exists() else {})

    def test_older_agent_service_keeps_the_old_brains_even_when_asked(self):
        service = FakeAgentService(route=False)
        (_, state), (status, _) = self.run_with(service, [
            ("POST", "/api/private-first", {"ask": True}), ("POST", "/api/brain", {"kind": "apikey", "provider": "anthropic", "key": "sk-ant-" + "x" * 30})])
        self.assertFalse(state["privateFirst"]["on"])
        self.assertFalse(state["privateFirst"]["supported"])
        self.assertEqual(status, 200)

    def test_env_zero_forces_off(self):
        os.environ["WIZARD_PRIVATE_FIRST"] = "0"
        service = FakeAgentService(on=True)
        [(_, state)] = self.run_with(service, [("POST", "/api/private-first", {"ask": True})])
        self.assertFalse(state["privateFirst"]["on"])
        self.assertNotIn("privateFirst", json.loads((self.root / "setup.json").read_text()) if (self.root / "setup.json").exists() else {})

    # ── on ──

    def test_mac_asks_then_tinfoil_leads_and_own_brains_are_refused(self):
        service = FakeAgentService()
        out = self.run_with(service, [
            ("POST", "/api/private-first", {"ask": True}),
            ("POST", "/api/brain", {"kind": "apikey", "provider": "anthropic", "key": "sk-ant-" + "x" * 30}),
            ("POST", "/api/brain", {"kind": "free"}),
            ("POST", "/api/brain/chatgpt/start", {"attempt": "a" * 32}),
        ])
        self.assertTrue(out[0][1]["privateFirst"]["on"])
        for status, body in out[1:]:
            self.assertEqual(status, 409, body)
            self.assertIn("Tinfoil", body["error"])
        self.assertEqual(self.brains, [], "no ChatGPT device flow and no API key written into Hermes")
        self.assertEqual(server._codex.get("status", "idle"), "idle")

    def test_box_switch_alone_turns_it_on(self):
        service = FakeAgentService(on=True)
        [(_, state)] = self.run_with(service, [("GET", "/api/state", None)])
        self.assertTrue(state["privateFirst"]["on"])

    def test_env_one_turns_it_on(self):
        os.environ["WIZARD_PRIVATE_FIRST"] = "1"
        [(_, state)] = self.run_with(FakeAgentService(), [("GET", "/api/state", None)])
        self.assertTrue(state["privateFirst"]["on"])

    def test_setup_is_done_only_once_the_private_agent_answers_and_the_window_opens_on_it(self):
        # try-wizard#303: on a fresh Mac the window opened the switched-off standard agent ("Default model") and the
        # first chat got 503 agent_unavailable while the private agent still started. Setup now waits for it.
        service = FakeAgentService(starting=3, refusing=2)
        (self.root / "setup.json").write_text(json.dumps({"name": "Merlin"}))
        out = self.run_with(service, [
            ("POST", "/api/brain/private", {"key": KEY}),
            ("GET", "/", None),
            ("POST", "/api/verify", None),
            ("POST", "/api/finish", None),
            ("GET", "/", None),
        ])
        (status, _), (_, before), (vstatus, verified), (fstatus, finished), (_, after) = out
        self.assertEqual(status, 200)
        self.assertIsNone(before.get("location"), "the front door stays on setup until the agent answered")
        self.assertEqual(vstatus, 200, verified)
        self.assertEqual(verified["reply"], "Hello, I'm Merlin.")
        self.assertEqual(service.starting, -1, "waited while the Agent Service said starting")
        self.assertEqual(service.refusing, 0, "asked again while the agent answered 503")
        [(sid, chat)] = service.sessions.items()
        self.assertEqual(chat["title"], "Meet Merlin")
        [run] = service.runs
        self.assertEqual((run["session_id"], run["agent"]), (sid, "private"))
        self.assertIn("Hi Merlin!", run["input"])
        self.assertEqual(fstatus, 200, finished)
        self.assertEqual(finished["target"], f"{server.PUBLIC_UX_ORIGIN}{server.UX_PATH}?agent=private")
        self.assertEqual(len(service.sessions), 1, "finish opens no second chat")
        saved = json.loads((self.root / "setup.json").read_text())
        self.assertTrue(saved["done"])
        self.assertEqual(saved["firstSessionId"], sid)
        # A relaunch opens the front door again: it still lands on the private agent.
        self.assertEqual(after["location"], f"{server.PUBLIC_UX_ORIGIN}{server.UX_PATH}?agent=private")
        self.assertEqual(self.brains, [], "nothing attached to the main Hermes by the setup itself")
        look = json.loads(service.look)
        self.assertIs(look["tweaks"]["wizard/private-first-setup"]["on"], True)

    def test_a_refused_tinfoil_key_says_so_and_saves_no_brain(self):
        service = FakeAgentService()
        [(status, body)] = self.run_with(service, [("POST", "/api/brain/private", {"key": KEY})],
                                         tinfoil=FakeTinfoil(service, refuse=True))
        self.assertEqual(status, 400)
        self.assertIn("Tinfoil didn't accept this key", body["error"])
        self.assertNotIn("brain", json.loads((self.root / "setup.json").read_text()))

    def test_no_key_or_a_broken_key_is_refused_before_anything_changes(self):
        service = FakeAgentService()
        out = self.run_with(service, [("POST", "/api/brain/private", {}), ("POST", "/api/brain/private", {"key": "short"})])
        self.assertEqual([status for status, _ in out], [400, 400])
        self.assertIn("dash.tinfoil.sh", out[0][1]["error"])
        self.assertEqual(self.tinfoil.calls, [])
        self.assertFalse(service.on, "private first is not switched on for a missing key")

    def test_a_hand_off_that_never_lands_gives_tinfoils_words(self):
        service = FakeAgentService()
        with patch.object(server, "HANDOFF_GRACE_S", 0.0):
            [(status, body)] = self.run_with(service, [("POST", "/api/brain/private", {"key": KEY})],
                                             tinfoil=FakeTinfoil(service, hand_off=False))
        self.assertEqual(status, 502)
        self.assertIn("agent not reachable", body["error"])
        self.assertEqual(body["error"].lower().count("try again"), 1, "Tinfoil's own words already say try again")
        self.assertNotIn("brain", json.loads((self.root / "setup.json").read_text()))

    def test_an_agent_that_never_replies_keeps_setup_open(self):
        service = FakeAgentService(replies=False)
        (self.root / "setup.json").write_text(json.dumps({"name": "Merlin"}))
        with patch.object(server, "FIRST_REPLY_S", 0.0):
            out = self.run_with(service, [("POST", "/api/brain/private", {"key": KEY}), ("POST", "/api/verify", None),
                                          ("POST", "/api/finish", None)])
        self.assertEqual(out[1][0], 502, out[1][1])
        self.assertIn("Merlin didn't answer", out[1][1]["error"])
        self.assertEqual(out[2][0], 409, "finish refuses until the agent has answered")
        self.assertFalse(json.loads((self.root / "setup.json").read_text()).get("done"))

    def test_an_agent_that_never_starts_says_so(self):
        service = FakeAgentService(starting=10**6)
        with patch.object(server, "PRIVATE_AGENT_START_S", 0.0):
            out = self.run_with(service, [("POST", "/api/brain/private", {"key": KEY})])
            out += self.run_with(service, [("POST", "/api/verify", None)])
        self.assertEqual(out[1][0], 503, out[1][1])
        self.assertIn("hasn't started yet (starting)", out[1][1]["error"])
        self.assertEqual(service.sessions, {}, "no chat is opened on an agent that doesn't run")

    def test_switch_is_read_on_before_tinfoil_hands_off(self):
        # The Agent Service caches the switch for 3 s; Tinfoil's hand-off asks it, so setup waits for on:true first.
        service = FakeAgentService(stale_reads=3)
        (self.root / "setup.json").write_text(json.dumps({"name": "Merlin"}))
        out = self.run_with(service, [
            ("POST", "/api/private-first", {"ask": True}), ("POST", "/api/brain/private", {"key": KEY})])
        self.assertEqual(out[1][0], 200, out[1][1])
        self.assertEqual(self.tinfoil.seen_on[-4:], [False, False, False, True], "polled until the Agent Service said on")

    def test_tinfoil_is_still_asked_if_the_agent_service_never_reads_it_on(self):
        service = FakeAgentService(stale_reads=10**6)
        (self.root / "setup.json").write_text(json.dumps({"name": "Merlin"}))
        with patch.object(server, "PRIVATE_FIRST_SETTLE_S", 0.0):
            out = self.run_with(service, [
                ("POST", "/api/private-first", {"ask": True}), ("POST", "/api/brain/private", {"key": KEY})])
        self.assertEqual(len(self.tinfoil.calls), 1)

    def test_tinfoil_address_comes_from_the_app_list(self):
        home = Path(self.tmp.name) / "oshome"
        home.mkdir()
        (home / "apps.json").write_text(json.dumps({"apps": [
            {"id": "wizard-tinfoil", "view": {"url": "http://127.0.0.1:18899/"}}]}))
        with patch.object(server, "WIZARD_OS_HOME", home):
            self.assertEqual(server.tinfoil_origin(), "http://127.0.0.1:18899")
            (home / "apps.json").write_text(json.dumps({"apps": [
                {"id": "wizard-tinfoil", "view": {"url": "https://box.example.ts.net/wizard-tinfoil/"}}]}))
            self.assertEqual(server.tinfoil_origin(), server.TINFOIL_DEFAULT_ORIGIN, "only its own loopback address")

    def test_existing_look_file_keeps_the_owners_choices(self):
        old = {"version": 1, "skin": {"id": "nebula", "at": 4},
               "tweaks": {"wizard/chat-channels": {"on": True, "at": 9}}, "views": {"desktop": {"id": "", "at": 2}}}
        service = FakeAgentService(look=json.dumps(old))
        out = self.run_with(service, [("POST", "/api/private-first", {"ask": True}), ("POST", "/api/brain/private", {"key": KEY})])
        self.assertEqual(out[1][0], 200, out[1][1])
        look = json.loads(service.look)
        self.assertEqual(look["skin"], old["skin"])
        self.assertEqual(look["views"], old["views"])
        self.assertEqual(look["tweaks"]["wizard/chat-channels"], {"on": True, "at": 9})
        self.assertEqual(look["tweaks"]["wizard/private-first-setup"], {"on": True, "at": 10})

    def test_stale_look_save_is_retried_on_the_newer_file(self):
        service = FakeAgentService(look=json.dumps({"version": 1, "skin": None, "tweaks": {}}))
        service.conflicts = 1
        out = self.run_with(service, [("POST", "/api/private-first", {"ask": True}), ("POST", "/api/brain/private", {"key": KEY})])
        self.assertEqual(out[1][0], 200, out[1][1])
        look = json.loads(service.look)
        self.assertEqual(look["skin"], {"id": "nebula", "at": 7})
        self.assertEqual(look["tweaks"]["wizard/private-first-setup"], {"on": True, "at": 8})

    def test_unreadable_look_file_is_never_overwritten(self):
        service = FakeAgentService(look="{not json")
        out = self.run_with(service, [("POST", "/api/private-first", {"ask": True}), ("POST", "/api/brain/private", {"key": KEY})])
        self.assertEqual(out[1][0], 502)
        self.assertEqual(service.look, "{not json")
        self.assertFalse(json.loads((self.root / "setup.json").read_text()).get("done"))
        self.assertEqual(self.tinfoil.calls, [], "no key goes to Tinfoil while private first is not on")

    def test_ask_after_setup_is_done_changes_nothing(self):
        (self.root / "setup.json").write_text(json.dumps({"name": "Merlin", "done": True}))
        [(_, state)] = self.run_with(FakeAgentService(), [("POST", "/api/private-first", {"ask": True})])
        self.assertFalse(state["privateFirst"]["on"], "an existing install is not moved")


class PageAndMacSwitch(unittest.TestCase):
    """The page leads with Tinfoil when on, and the Mac switch is off by default."""

    def setUp(self):
        self.html = (SETUP / "static/index.html").read_text()
        self.swift = (REPO / "next/mac/App/main.swift").read_text()

    def test_page_has_a_tinfoil_lead_and_second_agent_note(self):
        lead = re.search(r'<div class="choices hidden" id="pfChoices">(.*?)<p class="note hidden" id="pfNote"', self.html,
                         re.S).group(1)
        self.assertIn('data-kind="private"', lead)
        self.assertIn("<b>Tinfoil</b>", lead)
        self.assertIn('<span class="tag" id="pfTag">Recommended</span>', lead)
        self.assertNotIn("chatgpt", lead.lower())
        self.assertIn("Add one later as a second agent. Your private agent and its apps stay private.", self.html)
        self.assertIn("'/api/brain/private'", self.html)
        self.assertIn("private_first", self.html)

    def test_mac_opens_standard_first_for_everyone(self):
        block = self.swift[self.swift.index("enum WizardPrivateFirstSetup"):]
        block = block[:block.index("\n}\n") + 3]
        # try-wizard#171 switch-default: standard first for everyone, no switch, no ?private_first=1.
        self.assertIn('static var setupURL: URL { URL(string: "http://127.0.0.1:\\(WizardShared.setupPort)/")! }', block)
        self.assertNotIn("private_first=1", block)
        self.assertNotIn("UserDefaults", block)
        self.assertNotIn('bool(forKey: "StandardFirstSetup")', self.swift)
        self.assertNotIn("standardFirstKey", self.swift)
        self.assertNotIn('UserDefaults.standard.bool(forKey: "PrivateFirstSetup")', self.swift)
        # The stored values of both old switches are cleared at launch.
        self.assertIn('UserDefaults.standard.removeObject(forKey: "PrivateFirstSetup")', self.swift)
        self.assertIn('UserDefaults.standard.removeObject(forKey: "StandardFirstSetup")', self.swift)
        # Both places the window opens the front door on This Mac (ready, and the quiet retry).
        self.assertEqual(self.swift.count("load(WizardPrivateFirstSetup.setupURL)"), 2)
        self.assertNotIn("self.load(WizardShared.localSetupURL)", self.swift)
        self.assertNotIn("self?.load(WizardShared.localSetupURL)", self.swift)

    def test_page_asks_only_when_the_mac_sent_private_first(self):
        self.assertIn("get('private_first') === '1'", self.html)
        self.assertIn("if (pfAsked && !state.done) state = await api('/api/private-first'", self.html)


class StandardFirstMac(unittest.TestCase):
    """try-wizard#171: a Mac opens the front door without `?private_first=1`, so the page
    never asks; a fresh box (the Agent Service says off) takes Claude or ChatGPT as its first agent."""

    setUp, tearDown = PrivateFirstSetup.setUp, PrivateFirstSetup.tearDown
    no_restart, run_with = PrivateFirstSetup.no_restart, PrivateFirstSetup.run_with

    def test_fresh_box_takes_claude_and_chatgpt(self):
        started = []
        service = FakeAgentService()
        with patch.object(server, "_codex_worker", side_effect=lambda attempt: started.append(attempt)):
            out = self.run_with(service, [
                ("GET", "/api/state", None),
                ("POST", "/api/brain", {"kind": "apikey", "provider": "anthropic", "key": "sk-ant-" + "x" * 30}),
                ("POST", "/api/brain/chatgpt/start", {"attempt": "b" * 32}),
            ])
        self.assertFalse(out[0][1]["privateFirst"]["on"])
        self.assertEqual(out[1][0], 200, out[1][1])
        self.assertEqual(out[2][0], 200, out[2][1])
        for _, body in out:
            self.assertNotIn(server.PRIVATE_FIRST_REFUSAL, json.dumps(body))
        self.assertEqual(self.brains, ["apikey"])
        self.assertEqual(started, ["b" * 32])
        self.assertFalse(any(path == server.LOOK_FILE for _, path, _ in service.calls), "standard first never writes the Look file")
        with server._codex_lock:
            server._codex.clear()
            server._codex.update(status="idle")

    def test_private_first_still_runs_when_the_box_asks(self):
        os.environ["WIZARD_PRIVATE_FIRST"] = "1"
        [(status, body)] = self.run_with(FakeAgentService(), [("POST", "/api/brain", {"kind": "free"})])
        self.assertEqual((status, body["error"]), (409, server.PRIVATE_FIRST_REFUSAL))

    def test_a_setup_that_already_asked_is_not_moved(self):
        (self.root / "setup.json").write_text(json.dumps({"name": "Merlin", "privateFirst": True}))
        [(status, _)] = self.run_with(FakeAgentService(), [("POST", "/api/brain", {"kind": "free"})])
        self.assertEqual(status, 409)


if __name__ == "__main__":
    unittest.main()
