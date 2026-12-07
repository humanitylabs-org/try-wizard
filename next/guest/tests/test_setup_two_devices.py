"""try-wizard#342: one onboarding on two devices (the Mac and the owner's phone).

Runs the real setup server in process (aiohttp test client) against a fake Agent Service and a fake Tailscale:
- the Wizard's name reaches the Agent Service's settings (today's boxes run it as the wizard-agent-service app), so a
  paired phone never asks "Name your Wizard" again;
- the phone gets the same setup over the tailnet (Tailscale Serve at /wizard-setup), for the owner's login only and
  only the onboarding itself; opening it is the phone step done (the Mac moves past "Waiting for your device");
- the step the owner is on is shared, so either device moves it on and the other follows;
- finishing on either device makes exactly one first chat, tells the Agent Service setup is seen (no Welcome on any
  device after that) and takes the page off the tailnet; each device lands at its own address.
"""
import asyncio
import importlib.util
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
PHONE = {"Host": f"{HOST}:8796", "X-Forwarded-For": "100.101.102.103", "Tailscale-User-Login": OWNER,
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

    def test_finishing_on_both_devices_makes_one_first_chat_and_no_welcome_after(self):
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
        self.assertGreaterEqual(self.service.seen, 1, "the Agent Service hears setup is seen: no Welcome anywhere")
        self.assertNotIn(False, self.routes, "the page stays on the private address until the other device followed")
        self.assertEqual((code, location), (302, f"/wizard-os-home/?session={sid}"))

    def test_the_page_leaves_the_private_address_only_after_the_other_device_had_time_to_follow(self):
        import time
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True, done=True, firstSessionId="wizard_1",
                          finishedAt=time.time(), serviceSeen=True, nameSynced=True)

        async def keeper(_c):
            with patch.object(server, "SERVE_ROUTE_EVERY_S", 0.01), patch.object(server, "SERVE_ROUTE_LINGER_S", 0.3):
                task = asyncio.ensure_future(server.keep_setup_route(None))
                await asyncio.sleep(0.15)
                early = list(self.routes)
                await asyncio.wait_for(task, 3)
                return early
        early = self.run_with(keeper)
        self.assertEqual(early, [], "still there right after Finish")
        self.assertEqual(self.routes, [False], "off once the linger time is over")

    def test_a_mac_set_up_before_this_version_stops_a_later_phone_from_starting_a_welcome(self):
        server.save_state(name="Merlin", brain={"kind": "apikey"}, verified=True, done=True, firstSessionId="wizard_1")

        async def steps(_c):
            return await server.settle_done_setup()
        self.assertTrue(self.run_with(steps))
        self.assertEqual(self.service.seen, 1)
        self.assertEqual(self.service.settings["agent"]["name"], "Merlin")
        self.assertEqual(self.routes, [False])
        # Renamed in Wizard since: kept.
        server.save_state(nameSynced=False, serviceSeen=False)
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

    def test_a_phone_that_talked_to_this_wizard_is_the_phone_step_done(self):
        self.status["Peer"] = {"k": {"HostName": "pixel", "OS": "android", "Online": True, "RxBytes": 0}}
        self.write()
        self.assertEqual(server.box_phone_status()["step"], "serving", "a phone that only joined the tailnet")
        self.status["Peer"]["k"]["RxBytes"] = 444   # tunnel handshakes and keepalives
        self.write()
        self.assertEqual(server.box_phone_status()["step"], "serving")
        self.status["Peer"]["k"]["RxBytes"] = 48211
        self.write()
        self.assertEqual(server.box_phone_status()["step"], "phone_seen")


if __name__ == "__main__":
    unittest.main()
