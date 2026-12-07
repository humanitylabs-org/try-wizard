"""try-wizard#342: one onboarding on two devices (the Mac and the owner's phone), one welcome chat.

Runs the real setup server in process (aiohttp test client) against temporary folders; the Agent Service is a
test double that records what it was sent.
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
PAGE = SERVER.parent / "static/index.html"


def load_server():
    spec = importlib.util.spec_from_file_location("wizard_setup_server_shared_onboarding_test", SERVER)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load_server()
OWNER = "owner@example.com"
PHONE = {"X-Forwarded-For": "100.101.102.103", "Tailscale-User-Login": OWNER, "Host": "wiz.tailnet.ts.net"}


class SharedOnboarding(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.root = base / "state"
        self.root.mkdir()
        self.runtipi = base / "runtipi"   # today's box: wizard-agent-service, no wizard-shell app
        (self.runtipi / "app-data/wizardapps/wizard-agent-service").mkdir(parents=True)
        self.calls = []
        self.service_name = "Wizard"
        self.patches = [
            patch.object(server, "ROOT", self.root),
            patch.object(server, "STATE_PATH", self.root / "setup.json"),
            patch.object(server, "PORTRAIT_PATH", self.root / "portrait"),
            patch.object(server, "VOICE_PATH", self.root / "voice.json"),
            patch.object(server, "RUNTIPI", self.runtipi),
            patch.object(server, "brain_exec", return_value={}),
            patch.object(server, "shell", side_effect=self.fake_shell),
            patch.object(server, "owner_login", return_value=OWNER),
            patch.object(server, "serve_setup_route", return_value=None),
        ]
        for p in self.patches:
            p.start()

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.tmp.cleanup()

    async def fake_shell(self, method, path, body=None, **_):
        self.calls.append((method, path, body))
        if path == "/wizard/v1/settings" and method == "GET":
            return 200, {"settings": {"agent": {"name": self.service_name, "emoji": "x"}}}
        if path == "/wizard/v1/settings" and method == "PUT":
            self.service_name = body["agent"]["name"]
            return 200, {"settings": {"agent": body["agent"]}}
        return 200, {}

    def run_client(self, steps):
        async def run():
            async with TestClient(TestServer(server.build_app())) as client:
                out = []
                for method, path, kwargs in steps:
                    response = await client.request(method, path, allow_redirects=False, **kwargs)
                    text = await response.text()
                    out.append((response.status, json.loads(text) if response.content_type == "application/json" else text,
                                response.headers.get("Location")))
                return out
        return asyncio.run(run())

    def test_name_reaches_the_agent_service_where_every_device_reads_it(self):
        [(status, _, _)] = self.run_client([("POST", "/api/name", {"json": {"name": "Merlin"}})])
        self.assertEqual(status, 200)
        self.assertEqual(self.service_name, "Merlin")
        put = [c for c in self.calls if c[0] == "PUT"][0]
        self.assertEqual(put[2]["agent"], {"name": "Merlin", "emoji": "x"}, "the rest of the agent block is kept")

    def test_finish_makes_one_chat_and_tells_the_service_setup_is_seen(self):
        server.save_state(name="Merlin", verified=True)
        results = self.run_client([("POST", "/api/finish", {}), ("POST", "/api/finish", {"headers": PHONE})])
        (s1, first, _), (s2, second, _) = results
        self.assertEqual((s1, s2), (200, 200))
        sessions = [c for c in self.calls if c[:2] == ("POST", "/wizard/hermes/api/sessions")]
        self.assertEqual(len(sessions), 1, "exactly one welcome chat")
        sid = server.load_state()["firstSessionId"]
        self.assertTrue(first["target"].endswith(f"?session={sid}"))
        self.assertTrue(first["target"].startswith(server.PUBLIC_UX_ORIGIN))
        self.assertEqual(second["target"], f"{server.UX_PATH}?session={sid}", "the phone lands in the same chat")
        self.assertIn(("POST", "/wizard/v1/setup/seen", {}), self.calls)

    def test_brain_answering_marks_setup_seen_so_a_paired_phone_skips_its_welcome(self):
        self.assertTrue(asyncio.run(server.mark_service_setup_seen()))
        self.assertTrue(server.load_state()["serviceSeen"])
        self.calls.clear()
        self.assertTrue(asyncio.run(server.mark_service_setup_seen()))
        self.assertEqual(self.calls, [], "sent once")

    def test_step_is_shared_and_the_phone_opening_setup_counts_as_phone_seen(self):
        server.save_state(name="Merlin", verified=True, brain={"kind": "claude"})
        results = self.run_client([
            ("POST", "/api/step", {"json": {"step": "4", "by": "mac"}}),
            ("GET", "/api/state", {}),
            ("GET", "/api/state", {"headers": PHONE}),
        ])
        (st, moved, _), (_, mac, _), (_, phone, _) = results
        self.assertEqual(st, 200)
        self.assertEqual((moved["step"], moved["stepBy"]), ("4", "mac"))
        self.assertFalse(mac["viaPhone"])
        self.assertFalse(mac["phoneSeen"])
        self.assertTrue(phone["viaPhone"])
        self.assertTrue(phone["phoneSeen"])
        self.assertEqual(server.phone_seen_here({"step": "serving"})["step"], "phone_seen")

    def test_unknown_step_refused(self):
        [(status, _, _)] = self.run_client([("POST", "/api/step", {"json": {"step": "9"}})])
        self.assertEqual(status, 400)

    def test_over_the_tailnet_only_the_owner_and_only_the_onboarding(self):
        stranger = {**PHONE, "Tailscale-User-Login": "someone@else.com"}
        results = self.run_client([
            ("GET", "/api/state", {"headers": stranger}),
            ("GET", "/api/state", {"headers": {k: v for k, v in PHONE.items() if k != "Tailscale-User-Login"}}),
            ("GET", "/api/agent-import", {"headers": PHONE}),
        ])
        self.assertEqual([r[0] for r in results], [403, 403, 404])
        self.assertFalse(server.load_state().get("phoneSeenAt"))

    def test_the_mac_window_is_never_taken_for_the_phone(self):
        self.assertFalse(server.via_serve(type("R", (), {"headers": {}, "host": "wiz.example:48030"})()))
        [(status, state, _)] = self.run_client([("GET", "/api/state", {"headers": {"Host": "127.0.0.1:48030"}})])
        self.assertEqual(status, 200)
        self.assertFalse(state["viaPhone"])

    def test_phone_after_setup_goes_straight_to_the_first_chat(self):
        server.save_state(name="Merlin", verified=True, done=True, firstSessionId="wizard_1_abc")
        [(status, _, location)] = self.run_client([("GET", "/", {"headers": PHONE})])
        self.assertEqual(status, 302)
        self.assertEqual(location, f"{server.UX_PATH}?session=wizard_1_abc")

    def test_a_mac_set_up_before_this_version_is_settled_for_a_later_phone(self):
        server.save_state(name="Merlin", verified=True, done=True, firstSessionId="wizard_1_abc")
        self.assertTrue(asyncio.run(server.settle_done_setup()))
        self.assertIn(("POST", "/wizard/v1/setup/seen", {}), self.calls)
        self.assertEqual(self.service_name, "Merlin")
        self.service_name = "Renamed"
        self.assertTrue(asyncio.run(server.settle_done_setup()))
        self.assertEqual(self.service_name, "Renamed", "a name changed later in Wizard is kept")

    def test_page_follows_the_other_device(self):
        page = PAGE.read_text()
        self.assertIn("setInterval(follow, FOLLOW_MS)", page)
        self.assertIn("const FOLLOW_MS = 2000", page)
        self.assertIn("api('/api/step'", page)
        self.assertIn("location.pathname.startsWith('/wizard-setup/')", page)


if __name__ == "__main__":
    unittest.main()
