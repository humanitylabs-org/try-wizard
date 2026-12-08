"""try-wizard#342: one onboarding on two devices (the Mac and the owner's phone).

Runs the real setup server in process (aiohttp test client) against a fake Agent Service and a fake Tailscale:
- the Wizard's name reaches the Agent Service's settings (today's boxes run it as the wizard-agent-service app), so a
  paired phone never asks "Name your Wizard" again;
- the phone gets the same setup over the tailnet (Tailscale Serve at /wizard-setup), for the owner's login only and
  only the onboarding itself; opening it is the phone step done (the Mac moves past "Waiting for your device");
- the step the owner is on is shared, so either device moves it on and the other follows;
- finishing on either device makes exactly one first chat and takes the page off the tailnet; each device lands at
  its own address. Setup never tells the Agent Service the first run is seen: Wizard UX still offers private AI over
  the first chat, and skips its own Welcome on a device paired later because that chat exists (wizard-ux welcome.js).
"""
import asyncio
import importlib.util
import ipaddress
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

SERVER = Path(__file__).resolve().parents[1] / "overlay/opt/wizard/setup/server.py"
HOST = "merlin.tail1.ts.net"


def load_server():
    spec = importlib.util.spec_from_file_location("wizard_setup_server_two_devices_test", SERVER)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load_server()
OWNER = "owner@example.com"
# A phone's address on the tailnet (any address in Tailscale's 100.64.0.0/10 range).
PHONE_IP = os.environ.get("WIZARD_TEST_PHONE_IP") or str(ipaddress.ip_network("100.64.0.0/10")[0x256667])
PHONE = {"Host": f"{HOST}:8796", "X-Forwarded-For": PHONE_IP, "Tailscale-User-Login": OWNER,
         "User-Agent": "Mozilla/5.0 (Linux; Android 15) Mobile"}


class FakeAgentService:
    """The Agent Service calls setup makes: settings, setup seen, and the first chat."""

    def __init__(self):
        self.settings = {"agent": {"name": "Wizard", "adapter": "hermes-plugin"}}
        self.seen = 0
        self.sessions = []
        self.runs = []

    def app(self):
        async def get_settings(_):
            return web.json_response({"settings": self.settings})

        async def put_settings(request):
            body = await request.json()
            self.settings = {**self.settings, **body}
            return web.json_response({"settings": self.settings})

        async def seen(_):
            self.seen += 1
            return web.json_response({"ok": True})

        async def sessions(request):
            self.sessions.append(await request.json())
            return web.json_response({"ok": True})

        async def patch_session(_):
            return web.json_response({"ok": True})

        async def runs(request):
            await asyncio.sleep(0.05)   # two Finishes overlap while the first run starts
            self.runs.append(await request.json())
            return web.json_response({"run_id": "r1"})

        app = web.Application()
        app.add_routes([web.get("/wizard/v1/settings", get_settings), web.put("/wizard/v1/settings", put_settings),
                        web.post("/wizard/v1/setup/seen", seen), web.post("/wizard/hermes/api/sessions", sessions),
                        web.patch("/wizard/hermes/api/sessions/{id}", patch_session),
                        web.post("/wizard/hermes/v1/runs", runs)])
        return app


class TwoDevices(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.root = base / "state"
        self.root.mkdir()
        self.runtipi = base / "runtipi"
        (self.runtipi / "app-data/wizardapps/wizard-agent-service/data").mkdir(parents=True)
        self.routes = []
        self.patches = [
            # The two-device setup is opt-in since Mac setup lost its phone step (WIZARD_SETUP_SERVE_ROUTE=1).
            patch.object(server, "SERVE_SETUP_ROUTE", True),
            patch.object(server, "ROOT", self.root),
            patch.object(server, "STATE_PATH", self.root / "setup.json"),
            patch.object(server, "PORTRAIT_PATH", self.root / "portrait"),
            patch.object(server, "VOICE_PATH", self.root / "voice.json"),
            patch.object(server, "RUNTIPI", self.runtipi),
            patch.object(server, "brain_exec", return_value={}),
            patch.object(server, "owner_login", return_value=OWNER),
            patch.object(server, "serve_setup_route", side_effect=lambda on: self.routes.append(on) or on),
            patch.object(server, "private_first", side_effect=self._pf),
            patch.object(server, "bring_offered", side_effect=self._no),
            # Hermetic: never the test machine's own Tailscale (its phones would count as "the phone came").
            patch.object(server, "phone_that_opened_wizard", return_value=None),
            patch.object(server, "warm_certificate", return_value=None),
            patch.dict(server._route_kick, {"at": 0.0, "task": None}),
            patch.dict(server._draft, clear=True),
        ]
        for p in self.patches:
            p.start()
        self.service = FakeAgentService()

    async def _pf(self):
        return {"on": False, "supported": False}

    async def _no(self):
        return False

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.tmp.cleanup()

    def run_with(self, steps):
        """steps(client) with the setup server and the fake Agent Service both up."""
        async def run():
            async with TestServer(self.service.app()) as service:
                with patch.object(server, "SHELL_ORIGIN", str(service.make_url("")).rstrip("/")):
                    async with TestClient(TestServer(server.build_app())) as client:
                        return await steps(client)
        return asyncio.run(run())

    def test_the_name_reaches_the_agent_service_every_device_reads(self):
        async def steps(c):
            r = await c.post("/api/name", json={"name": "Merlin"})
            return r.status, await r.json()
        status, body = self.run_with(steps)
        self.assertEqual(status, 200, body)
        self.assertEqual(self.service.settings["agent"], {"name": "Merlin", "adapter": "hermes-plugin"})
        self.assertFalse(json.loads((self.root / "setup.json").read_text()).get("shellSettingsPending"))

    def test_the_phone_gets_the_same_setup_only_for_the_owner_and_only_the_onboarding(self):
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True, step="4", stepBy="mac", stepAt=1.0)

        async def steps(c):
            out = {}
            stranger = {**PHONE, "Tailscale-User-Login": "someone@else.example"}
            out["stranger"] = (await c.get("/api/state", headers=stranger)).status
            out["no login"] = (await c.get("/api/state", headers={k: v for k, v in PHONE.items()
                                                                   if k != "Tailscale-User-Login"})).status
            out["mac only"] = [(await c.get(p, headers=PHONE)).status for p in ("/api/bring", "/api/agent-import")]
            out["mac only"].append((await c.post("/api/phone/open", json={"kind": "signin"}, headers=PHONE)).status)
            out["page"] = (await c.get("/", headers=PHONE)).status
            phone = await (await c.get("/api/state", headers=PHONE)).json()
            mac = await (await c.get("/api/state")).json()
            return out, phone, mac
        out, phone, mac = self.run_with(steps)
        self.assertEqual(out["stranger"], 403)
        self.assertEqual(out["no login"], 403)
        self.assertEqual(out["mac only"], [404, 404, 404])
        self.assertEqual(out["page"], 200)
        # The phone opens at the step the Mac is on, with the Mac's answers, and knows it is the phone.
        self.assertEqual((phone["setup"], phone["step"], phone["name"], phone["viaPhone"]),
                         ("wizard-mac-setup/1", "4", "Merlin", True))
        # The phone opening it is the phone step done: the Mac sees it.
        self.assertTrue(mac["phoneSeen"])
        self.assertFalse(mac["viaPhone"])

    def test_either_device_moves_the_step_and_the_other_sees_who_moved_it(self):
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True)

        async def steps(c):
            r = await c.post("/api/step", json={"step": "5", "by": "phone-page"},
                             headers={**PHONE, "Origin": f"https://{HOST}:8796"})
            bad = await c.post("/api/step", json={"step": "9", "by": "x"})
            mac = await (await c.get("/api/state")).json()
            return r.status, bad.status, mac
        status, bad, mac = self.run_with(steps)
        self.assertEqual(status, 200)
        self.assertEqual(bad, 400)
        self.assertEqual((mac["step"], mac["stepBy"]), ("5", "phone-page"))

    def test_the_mac_phone_step_sees_the_phone_that_opened_setup(self):
        async def serving():
            return 200, {"step": "serving", "wizard_url": f"https://{HOST}:8796/", "device_name": "merlin", "phones": []}

        async def apps():
            return {"apps": {"ios": False, "android": False}, "android_app": None}

        async def steps(c):
            before = (await (await c.get("/api/phone")).json())["step"]
            await c.get("/api/state", headers=PHONE)
            after = (await (await c.get("/api/phone")).json())["step"]
            return before, after
        with patch.object(server, "_phone_status", side_effect=serving), patch.object(server, "phone_apps", side_effect=apps):
            before, after = self.run_with(steps)
        self.assertEqual((before, after), ("serving", "phone_seen"))

    def test_finishing_on_both_devices_makes_one_first_chat(self):
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True, step="5")

        async def steps(c):
            mac, phone = await asyncio.gather(
                c.post("/api/finish"),
                c.post("/api/finish", headers={**PHONE, "Origin": f"https://{HOST}:8796"}))
            later = await (await c.get("/api/state")).json()
            phone_index = await c.get("/", headers=PHONE, allow_redirects=False)
            return await mac.json(), await phone.json(), later, phone_index.status, phone_index.headers.get("Location")
        mac, phone, later, code, location = self.run_with(steps)
        self.assertEqual(len(self.service.sessions), 1, "exactly one first chat")
        self.assertEqual(len(self.service.runs), 1)
        sid = self.service.sessions[0]["id"]
        self.assertEqual(mac["target"], f"http://127.0.0.1:48023/wizard-os-home/?session={sid}")
        self.assertEqual(phone["target"], f"/wizard-os-home/?session={sid}")
        self.assertTrue(later["done"])
        self.assertEqual(later["target"], mac["target"], "a Mac page still open follows into the same chat")
        self.assertEqual(self.service.seen, 0, "Wizard UX's own first-run offers (private AI) still come")
        self.assertNotIn(False, self.routes, "the page stays on the private address until the other device followed")
        self.assertEqual((code, location), (302, f"/wizard-os-home/?session={sid}"))

    def test_after_setup_the_private_address_only_says_where_to_go(self):
        """The page never leaves the private address (a phone on it, reopening it, or paired later lands in the first
        chat, never on a dead page or a 404 that looks like 'your Wizard isn't answering'), but once done it answers
        nothing else: no answers, no steps, no drafts, no static pages."""
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True, done=True, firstSessionId="wizard_1",
                          nameSynced=True, step="5")

        async def steps(c):
            state = await (await c.get("/api/state", headers=PHONE)).json()
            index = await c.get("/", headers=PHONE, allow_redirects=False)
            others = [(await c.post(p, json={}, headers={**PHONE, "Origin": f"https://{HOST}:8796"})).status
                      for p in ("/api/step", "/api/draft", "/api/name", "/api/finish")]
            others.append((await c.get("/static/index.html", headers=PHONE)).status)
            return state, index.status, index.headers.get("Location"), others
        state, code, location, others = self.run_with(steps)
        self.assertEqual((state["done"], state["firstSessionId"], state["target"]),
                         (True, "wizard_1", "/wizard-os-home/?session=wizard_1"))
        self.assertNotIn("name", state, "nothing but where to go")
        self.assertEqual((code, location), (302, "/wizard-os-home/?session=wizard_1"))
        self.assertEqual(others, [404] * 5)

    def test_the_keeper_never_takes_the_page_off_after_setup(self):
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True, done=True, firstSessionId="wizard_1",
                          nameSynced=True)

        async def keeper(_c):
            with patch.object(server, "SERVE_ROUTE_EVERY_S", 0.01):
                task = asyncio.ensure_future(server.keep_setup_route(None))
                await asyncio.wait_for(task, 3)
        self.run_with(keeper)
        self.assertNotIn(False, self.routes)

    def test_by_default_the_page_is_never_published_and_an_old_route_comes_off(self):
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True, done=True, firstSessionId="wizard_1",
                          nameSynced=True)

        async def keeper(_c):
            with patch.object(server, "SERVE_ROUTE_EVERY_S", 0.01), patch.object(server, "SERVE_SETUP_ROUTE", False):
                task = asyncio.ensure_future(server.keep_setup_route(None))
                await asyncio.wait_for(task, 3)
                server.kick_setup_route()
        self.run_with(keeper)
        self.assertEqual(self.routes, [False])

    def test_typing_on_one_device_shows_on_the_other(self):
        server.save_state(name="", step="1")

        async def steps(c):
            r = await c.post("/api/draft", json={"name": "Merl", "by": "phone-page"},
                             headers={**PHONE, "Origin": f"https://{HOST}:8796"})
            mac = await (await c.get("/api/state")).json()
            await c.post("/api/draft", json={"name": "Merlin<script>", "brain": "chatgpt", "by": "mac-page"})
            phone = await (await c.get("/api/state", headers=PHONE)).json()
            secret = await c.post("/api/draft", json={"key": "sk-ant-123", "by": "mac-page"})
            after = await (await c.get("/api/state")).json()
            return r.status, mac, phone, after
        status, mac, phone, after = self.run_with(steps)
        self.assertEqual(status, 200)
        self.assertEqual((mac["draft"]["name"]["value"], mac["draft"]["name"]["by"]), ("Merl", "phone-page"))
        self.assertEqual(phone["draft"]["name"]["value"], "Merlin script ", "markup can't ride along")
        self.assertEqual(phone["draft"]["brain"]["value"], "chatgpt")
        self.assertNotIn("sk-ant", json.dumps(after), "only the name and the chosen card are shared, never a key")
        self.assertFalse((self.root / "setup.json").exists() and "Merl" in (self.root / "setup.json").read_text(),
                         "drafts are never written to disk")

    def test_the_phone_step_puts_the_page_on_the_private_address_at_once(self):
        async def serving():
            return 200, {"step": "serving", "wizard_url": f"https://{HOST}:8796/", "device_name": "merlin", "phones": []}

        async def apps():
            return {"apps": {"ios": False, "android": False}, "android_app": None}

        async def steps(c):
            await c.get("/api/phone")
            await asyncio.sleep(0.1)
            await c.get("/api/phone")          # kicked at most every few seconds
            await asyncio.sleep(0.1)
        with patch.object(server, "_phone_status", side_effect=serving), patch.object(server, "phone_apps", side_effect=apps):
            self.run_with(steps)
        self.assertEqual(self.routes, [True])

    def test_the_mac_moves_on_within_seconds_of_the_phone_opening_the_page(self):
        """The Mac page polls every second and leaves 'Waiting for your device' once the Wizard says the phone came."""
        page = (SERVER.parent / "static/index.html").read_text()
        self.assertIn("const FOLLOW_MS = 1000", page)
        self.assertIn("!viaPhone && current === 4 && s.phoneSeen && !phoneMovedOn", page)
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True, step="4", stepBy="mac", stepAt=1.0)

        async def steps(c):
            before = (await (await c.get("/api/state")).json())["phoneSeen"]
            await c.get("/", headers=PHONE)
            after = (await (await c.get("/api/state")).json())["phoneSeen"]
            return before, after
        self.assertEqual(self.run_with(steps), (False, True))

    def test_signing_in_from_the_phone_never_opens_a_page_on_the_mac(self):
        opened = []
        with patch.object(server, "open_on_mac", side_effect=lambda url: opened.append(url) or True), \
             patch.object(server, "refuse_if_private_first", side_effect=self._none):
            async def steps(c):
                r = await c.post("/api/brain/claude/start", json={"attempt": "a" * 32},
                                 headers={**PHONE, "Origin": f"https://{HOST}:8796"})
                return r.status, await r.json()
            status, body = self.run_with(steps)
        self.assertEqual(status, 200, body)
        self.assertFalse(body["openedOnMac"])
        self.assertTrue(body["url"].startswith("https://"))
        self.assertEqual(opened, [])

    async def _none(self):
        return None

    def test_the_bring_step_shows_on_the_phone_but_its_work_stays_on_the_mac(self):
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True, step="bring")

        async def on():
            return True

        async def steps(c):
            phone = {**PHONE, "Origin": f"https://{HOST}:8796"}
            found = (await c.get("/api/bring", headers=PHONE)).status
            start = (await c.post("/api/bring/start", json={"ids": []}, headers=phone)).status
            importer = (await c.get("/importer/", headers=PHONE)).status
            skip = await c.post("/api/bring/done", json={"skipped": True}, headers=phone)
            return found, start, importer, skip.status, await skip.json()
        with patch.object(server, "bring_offered", side_effect=on), patch.object(server, "mac_bridge", return_value=None), \
             patch.object(server, "_found_view", return_value={"found": []}), patch.object(server, "ready_zips", return_value=[]), \
             patch.object(server, "importer_state", return_value={}):
            found, start, importer, skip, body = self.run_with(steps)
        self.assertEqual((found, start, importer, skip), (200, 404, 404, 200))
        self.assertEqual(body["bring"], "skipped")

    def test_a_mac_set_up_before_this_version_gives_a_later_phone_its_name(self):
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True, done=True, firstSessionId="wizard_1")

        async def steps(_c):
            return await server.settle_done_setup()
        self.assertTrue(self.run_with(steps))
        self.assertEqual(self.service.seen, 0)
        self.assertEqual(self.service.settings["agent"]["name"], "Merlin")
        self.assertEqual(self.routes, [], "the page stays: it only says where to go")
        # Renamed in Wizard since: kept.
        server.save_state(nameSynced=False)
        self.service.settings = {"agent": {"name": "Morgana"}}
        self.assertTrue(self.run_with(steps))
        self.assertEqual(self.service.settings["agent"]["name"], "Morgana")


class SetupRouteAndPhonePeers(unittest.TestCase):
    """The Wizard's own Tailscale (today's boxes, try-wizard#268 path): publishing the page, and a phone that talked."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.status = {"BackendState": "Running", "Self": {"DNSName": HOST + ".", "HostName": "merlin", "UserID": 7},
                       "User": {"7": {"LoginName": OWNER}}, "CurrentTailnet": {"MagicDNSEnabled": True},
                       "CertDomains": [HOST], "Peer": {}}
        self.handlers = {"/": {"Proxy": "http://127.0.0.1:8796"}}
        self.write()
        ts = self.dir / "tailscale"
        ts.write_text(f"""#!/bin/sh
echo "$@" >> {self.dir}/calls
case "$1 $2" in
  "status --json") cat {self.dir}/status.json;;
  "serve status") cat {self.dir}/serve.json;;
esac
""")
        ts.chmod(0o755)
        port = self.dir / "port"
        port.write_text("#!/bin/sh\necho 8796\n")
        port.chmod(0o755)
        self.patches = [patch.object(server, "TAILSCALE", str(ts)), patch.object(server, "SHELL_PORT_CMD", str(port)),
                        patch.object(server, "_as_root", side_effect=lambda a: a)]
        for p in self.patches:
            p.start()

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.tmp.cleanup()

    def write(self):
        (self.dir / "status.json").write_text(json.dumps(self.status))
        (self.dir / "serve.json").write_text(json.dumps({"Web": {f"{HOST}:8796": {"Handlers": self.handlers}}}))

    def calls(self):
        p = self.dir / "calls"
        return [line for line in p.read_text().splitlines() if line.startswith("serve --")] if p.exists() else []

    def test_setup_page_goes_on_the_private_address_while_setup_runs_and_comes_off_after(self):
        self.assertTrue(server.serve_setup_route(True))
        self.assertEqual(self.calls(), [f"serve --bg --https=8796 --set-path=/wizard-setup http://127.0.0.1:{server.PORT}"])
        self.handlers["/wizard-setup"] = {"Proxy": f"http://127.0.0.1:{server.PORT}"}
        self.write()
        server.serve_setup_route(True)          # already there: nothing more
        self.assertEqual(len(self.calls()), 1)
        self.assertTrue(server.serve_setup_route(False))
        self.assertEqual(self.calls()[-1], "serve --https=8796 --set-path=/wizard-setup off")

    def test_never_published_before_the_shell_itself_is_on_the_tailnet(self):
        self.handlers.clear()
        self.write()
        self.assertIsNone(server.serve_setup_route(True))
        self.assertEqual(self.calls(), [])

    def test_owner_login_is_this_wizards_own_tailscale_login(self):
        server._owner.update(login=None, at=-float("inf"))
        self.assertEqual(server.owner_login(), OWNER)


if __name__ == "__main__":
    unittest.main()
