"""try-wizard#268: Mac setup's Connect step works on today's WizardOS, whose Agent Service has no phone helper.

The Mac disk is a WizardOS install (os.sh): Tailscale is on the host and the App Manager publishes the shell on it
(`wam links`). Its Agent Service answers /wizard/v1/setup/phone with `unavailable` (the 0.4.0 disk's: 404), which used
to show "Device access isn't available on this Wizard yet". Setup now drives the Wizard's own Tailscale through the
same steps. Runs the real setup server in process with a fake `tailscale` and `wam` (scripts on a state file).
"""
import asyncio
import importlib.util
import json
import os
from pathlib import Path
import stat
import tempfile
import time
import unittest
from unittest.mock import patch

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

SERVER = Path(__file__).resolve().parents[1] / "overlay/opt/wizard/setup/server.py"
AUTH = "https://login.tailscale.com/a/abc123"
HOST = "merlin.tail1234.ts.net"

FAKE_TAILSCALE = r'''#!/usr/bin/env python3
import json, sys, time
from pathlib import Path
state_path = Path(__file__).with_name("ts-state.json")
s = json.loads(state_path.read_text())
args = sys.argv[1:]
log = Path(__file__).with_name("ts-calls.log")
with log.open("a") as f:
    f.write(" ".join(args) + "\n")
if args[:1] == ["status"]:
    print(json.dumps(s["status"]))
elif args[:2] == ["serve", "status"]:
    print(json.dumps(s.get("serve") or {}))
elif args[:1] == ["cert"]:
    print("CERT AND KEY")
elif args[:1] == ["up"]:
    s["status"]["AuthURL"] = s.get("next_auth", "")
    state_path.write_text(json.dumps(s))
    print("To authenticate, visit:\n\n\t" + s["status"]["AuthURL"], flush=True)
    time.sleep(5)
else:
    sys.exit(2)
'''

FAKE_WAM = r'''#!/usr/bin/env python3
import json, sys
from pathlib import Path
state_path = Path(__file__).with_name("ts-state.json")
s = json.loads(state_path.read_text())
if sys.argv[1:2] == ["links"]:
    s["serve"] = {"Web": {"%s:8796" % s["host"]: {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8796"}}}}}
    state_path.write_text(json.dumps(s))
'''


def load_server():
    spec = importlib.util.spec_from_file_location("wizard_setup_server_phone_ts_test", SERVER)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load_server()


class PhoneOnTheWizardsOwnTailscale(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.dir = root
        self.write_state({"host": HOST, "next_auth": AUTH,
                          "status": {"BackendState": "NeedsLogin", "AuthURL": "", "Self": {"HostName": "merlin"}}})
        for name, text in (("tailscale", FAKE_TAILSCALE), ("wam", FAKE_WAM)):
            p = root / name
            p.write_text(text)
            p.chmod(p.stat().st_mode | stat.S_IXUSR)
        port = root / "shell-port"
        port.write_text("#!/bin/sh\necho 8796\n")
        port.chmod(0o755)
        self.service = ("unavailable", 200)   # today's WizardOS Agent Service (no helper socket)
        self.opened = []
        self.patches = [
            patch.object(server, "ROOT", root),
            patch.object(server, "STATE_PATH", root / "setup.json"),
            patch.object(server, "PHONE_APPS", {"ios": "", "android": "https://example.invalid/app.apk"}),
            patch.object(server, "TAILSCALE", str(root / "tailscale")),
            patch.object(server, "WAM", str(root / "wam")),
            patch.object(server, "SHELL_PORT_CMD", str(port)),
            patch.object(server, "_as_root", lambda args: args),
            patch.object(server, "_box", {"up": None, "up_at": 0.0, "up_error": None, "links": None, "links_at": 0.0}),
            patch.object(server, "open_on_mac", side_effect=lambda url: self.opened.append(url) or True),
        ]
        for p in self.patches:
            p.start()

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        proc = server._box.get("up")
        if proc is not None and proc.poll() is None:
            proc.kill()
        self.tmp.cleanup()

    def state(self):
        return json.loads((self.dir / "ts-state.json").read_text())

    def write_state(self, s):
        (self.dir / "ts-state.json").write_text(json.dumps(s))

    def set_status(self, **status):
        s = self.state()
        s["status"].update(status)
        self.write_state(s)

    def run_app(self, fn):
        async def go():
            async def shell_phone(_):
                step, code = self.service
                if code != 200:
                    return web.json_response({"error": "not_found"}, status=code)
                return web.json_response({"step": step, "auth_url": None, "phones": [],
                                          "wizard_url": getattr(self, "service_url", None)})

            async def shell_start(_):
                return web.json_response({"step": "signin", "auth_url": "https://login.tailscale.com/a/service",
                                          "phones": []})

            svc = web.Application()
            svc.add_routes([web.get("/wizard/v1/setup/phone", shell_phone),
                            web.post("/wizard/v1/setup/phone/start", shell_start)])
            fake = TestServer(svc)
            await fake.start_server()
            base = f"http://127.0.0.1:{fake.port}"

            async def shell(method, path, body=None, **_):
                import aiohttp
                async with aiohttp.ClientSession() as s:
                    async with s.request(method, base + path) as r:
                        return r.status, await r.json()

            with patch.object(server, "shell", shell):
                client = TestClient(TestServer(server.build_app()))
                await client.start_server()
                try:
                    return await fn(client)
                finally:
                    await client.close()
                    await fake.close()

        return asyncio.run(go())

    def get(self):
        async def fn(client):
            r = await client.get("/api/phone")
            self.assertEqual(r.status, 200)
            return await r.json()
        return self.run_app(fn)

    def start(self):
        async def fn(client):
            r = await client.post("/api/phone/start", json={},
                                  headers={"Origin": str(client.make_url("")).rstrip("/")})
            self.assertEqual(r.status, 200)
            return await r.json()
        return self.run_app(fn)

    def wait_for(self, pred, what):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if pred():
                return
            time.sleep(0.1)
        self.fail("timed out waiting for " + what)

    def test_unpaired_wizard_offers_connect_instead_of_unavailable(self):
        for service in (("unavailable", 200), ("", 404)):   # today's Service, and the 0.4.0 disk's
            with self.subTest(service=service):
                self.service = service
                view = self.get()
                self.assertEqual(view["step"], "off")
                self.assertEqual(view["this_device"], "merlin")

    def test_connect_starts_tailscale_and_shows_its_sign_in_link(self):
        view = self.start()
        self.assertIn(view["step"], ("signin", "off"))
        self.wait_for(lambda: self.state()["status"]["AuthURL"] == AUTH, "tailscale up")
        view = self.get()
        self.assertEqual(view["step"], "signin")
        self.assertEqual(view["signin_url"], AUTH)
        calls = (self.dir / "ts-calls.log").read_text()
        self.assertIn("up --timeout=1800s", calls)

        async def fn(client):
            r = await client.post("/api/phone/open", json={"kind": "signin"},
                                  headers={"Origin": str(client.make_url("")).rstrip("/")})
            return r.status
        self.assertEqual(self.run_app(fn), 200)
        self.assertEqual(self.opened, [AUTH])

    def test_signed_in_without_https_asks_for_https(self):
        self.set_status(BackendState="Running", Self={"DNSName": HOST + "."}, CertDomains=None,
                        CurrentTailnet={"MagicDNSEnabled": True})
        view = self.get()
        self.assertEqual(view["step"], "https")
        self.assertEqual(view["https_url"], "https://login.tailscale.com/admin/dns")

    def test_signed_in_publishes_the_shell_then_shows_the_pairing_qr(self):
        self.set_status(BackendState="Running", Self={"DNSName": HOST + "."}, CertDomains=[HOST],
                        CurrentTailnet={"MagicDNSEnabled": True},
                        Peer={"n1": {"HostName": "pixel-8", "OS": "android", "Online": True},
                              "n2": {"HostName": "laptop", "OS": "linux", "Online": True}})
        view = self.get()
        # Shell not on the tailnet yet: `wam links` publishes it, the page says it is setting up the address.
        self.assertEqual(view["step"], "https")
        self.assertFalse(view["https"])
        self.wait_for(lambda: "Web" in (self.state().get("serve") or {}), "wam links")
        view = self.get()
        self.assertEqual(view["step"], "serving")
        self.assertEqual(view["address"], HOST + ":8796")
        self.assertEqual(view["connect_url"], "wizard://connect?origin=https%3A%2F%2F" + HOST + "%3A8796")
        self.assertEqual(view["phones"], [{"name": "pixel-8", "os": "android", "online": True}])

    def test_a_service_with_phone_setup_still_wins(self):
        self.service = ("off", 200)
        view = self.start()
        self.assertEqual(view["signin_url"], "https://login.tailscale.com/a/service")
        self.assertFalse((self.dir / "ts-calls.log").exists())

    def test_no_tailscale_on_this_wizard_stays_unavailable(self):
        with patch.object(server, "TAILSCALE", str(self.dir / "missing")):
            self.assertEqual(self.get()["step"], "unavailable")

    def test_serve_must_point_at_this_box(self):
        self.assertIsNone(server._served_origin({"Web": {HOST + ":8796": {"Handlers": {"/": {"Proxy": "http://10.0.0.5:80"}}}}}, HOST, 8796))
        self.assertIsNone(server._served_origin({"Web": {HOST + ":8796": {"Handlers": {"/": {"Path": "/srv"}}}}}, HOST, 8796))
        self.assertEqual(server._served_origin({"Web": {HOST + ":443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8796"}}}}}, HOST, 443),
                         "https://" + HOST)


if __name__ == "__main__":
    unittest.main()
