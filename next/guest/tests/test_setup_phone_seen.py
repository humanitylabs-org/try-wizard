"""try-wizard#342: the Mac's phone step sees the phone, and a paired phone never asks for the name again.

On today's Mac disk `wam links` publishes the shell and writes its https link into apps.json, and from then on the Agent
Service answers the phone step itself ("serving", managed by the host). It only ever says "phone_seen" when it noticed a
phone's visit, which these boxes never switch on, so the Mac said "Waiting for your device" for ever although the phone
had paired. Setup now asks the Wizard's own Tailscale whether it sent a phone a page's worth of traffic. It also gets
the address's certificate before the phone's first visit, and gives the name to the Agent Service (where the phone's
Wizard UX reads it). Runs the real setup server in process with the fake `tailscale` of test_setup_phone_tailscale.
"""
import asyncio
import importlib.util
import json
from pathlib import Path
import sys
import time
import unittest
from unittest.mock import patch

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_setup_phone_tailscale as base  # noqa: E402

server = base.server
HOST = base.HOST
RUNNING = dict(BackendState="Running", Self={"DNSName": HOST + ".", "HostName": "merlin"}, CertDomains=[HOST],
               CurrentTailnet={"MagicDNSEnabled": True})


class MacSeesThePhone(base.PhoneOnTheWizardsOwnTailscale):
    def setUp(self):
        super().setUp()
        # What the Agent Service answers on a Mac once `wam links` published the shell (host managed, no helper).
        self.service = ("serving", 200)
        self.service_url = f"https://{HOST}:8796/"
        server._cert_warm.update(host=None, at=0.0, ok=False, thread=None)

    def peers(self, sent):
        return {"n1": {"HostName": "pixel-10", "OS": "android", "Online": True, "TxBytes": sent, "RxBytes": 900},
                "n2": {"HostName": "laptop", "OS": "linux", "Online": True, "TxBytes": 10 ** 7}}

    def test_waits_while_the_phone_only_joined_the_network(self):
        self.set_status(**RUNNING, Peer=self.peers(300))   # a handshake's worth, not a page
        view = self.get()
        self.assertEqual(view["step"], "serving")
        self.assertNotIn("phoneOpened", json.loads((self.dir / "setup.json").read_text() or "{}")
                         if (self.dir / "setup.json").exists() else {})

    def test_the_phone_opening_wizard_moves_the_mac_on_and_is_remembered(self):
        self.set_status(**RUNNING, Peer=self.peers(300))
        self.assertEqual(self.get()["step"], "serving")
        self.set_status(Peer=self.peers(180_000))           # the app's Connect check loaded the shell
        view = self.get()
        self.assertEqual(view["step"], "phone_seen")
        self.assertEqual(view["phones"][0]["name"], "pixel-10")
        # Still done when the phone goes to sleep (its traffic counter restarts with Tailscale on the Wizard).
        self.set_status(Peer={})
        self.assertEqual(self.get()["step"], "phone_seen")

    def test_a_laptop_or_the_mac_never_counts_as_the_phone(self):
        self.set_status(**RUNNING, Peer={"n2": {"HostName": "laptop", "OS": "linux", "TxBytes": 10 ** 7},
                                         "n3": {"HostName": "mac", "OS": "macOS", "TxBytes": 10 ** 7}})
        self.assertEqual(self.get()["step"], "serving")

    def test_the_certificate_is_fetched_before_the_phone_visits(self):
        self.set_status(**RUNNING, Peer={})
        self.get()
        self.wait_for(lambda: (self.dir / "ts-calls.log").exists()
                      and f"cert --cert-file=- --key-file=- {HOST}" in (self.dir / "ts-calls.log").read_text(),
                      "tailscale cert")
        self.wait_for(lambda: server._cert_warm["ok"], "the certificate")
        self.get()
        time.sleep(0.3)
        calls = (self.dir / "ts-calls.log").read_text()
        self.assertEqual(calls.count("cert "), 1, calls)   # once, not on every poll
        self.assertNotIn("CERT AND KEY", calls)
        self.assertFalse(any(p.suffix in (".crt", ".key") for p in self.dir.iterdir()))

    def test_before_the_address_is_served_nothing_is_asked(self):
        self.service = ("unavailable", 200)
        self.assertEqual(self.get()["step"], "off")
        self.assertIsNone(server._cert_warm["thread"])


# Only this file's checks: the base class's own tests run in their own file.
for _name in dir(base.PhoneOnTheWizardsOwnTailscale):
    if _name.startswith("test_") and _name not in MacSeesThePhone.__dict__:
        setattr(MacSeesThePhone, _name, None)


class NameReachesTheAgentService(unittest.TestCase):
    """A phone paired mid setup read the default name and opened at "Name your Wizard"."""

    def run_name(self, name, agent_service_ok=True):
        calls = []
        settings = {"agent": {"name": "Wizard", "provider": "anthropic"}}

        async def shell(method, path, body=None, **kw):
            calls.append((method, path, body, (kw.get("headers") or {}).get("Origin")))
            if not agent_service_ok:
                raise server.aiohttp.ClientError("down")
            if path == "/wizard/v1/settings" and method == "GET":
                return 200, {"settings": settings}
            if path == "/wizard/v1/settings" and method == "PUT":
                settings["agent"].update(body["agent"])
                return 200, {"settings": settings}
            return 404, {}

        async def go(tmp):
            with patch.object(server, "ROOT", tmp), patch.object(server, "STATE_PATH", tmp / "setup.json"), \
                    patch.object(server, "shell", shell), patch.object(server, "app_dir", lambda _id: None), \
                    patch.object(server, "brain_exec", lambda *a, **k: None):
                client = TestClient(TestServer(server.build_app()))
                await client.start_server()
                try:
                    r = await client.post("/api/name", json={"name": name},
                                          headers={"Origin": str(client.make_url("")).rstrip("/")})
                    return r.status, json.loads((tmp / "setup.json").read_text())
                finally:
                    await client.close()

        import tempfile
        with tempfile.TemporaryDirectory() as d:
            status, state = asyncio.run(go(Path(d)))
        return status, state, calls, settings

    def test_the_name_goes_to_the_agent_service_keeping_the_rest(self):
        status, state, calls, settings = self.run_name("Merlin")
        self.assertEqual(status, 200)
        self.assertEqual(settings["agent"], {"name": "Merlin", "provider": "anthropic"})
        put = [c for c in calls if c[0] == "PUT"]
        self.assertEqual(len(put), 1)
        self.assertEqual(put[0][3], server.PUBLIC_UX_ORIGIN)
        self.assertFalse(state.get("shellSettingsPending"))

    def test_agent_service_not_up_yet_keeps_the_name_for_finish(self):
        status, state, _calls, _settings = self.run_name("Merlin", agent_service_ok=False)
        self.assertEqual(status, 200)
        self.assertEqual(state["name"], "Merlin")
        self.assertTrue(state.get("shellSettingsPending"))


if __name__ == "__main__":
    unittest.main()
