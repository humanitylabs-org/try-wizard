"""Mac setup's "Bring what your old AI knows" step: the Mac bridge, the Importer install, and /importer/ passing through
to the Importer app only while setup is open.

Runs the real setup server in process (aiohttp test client) against temporary folders; the Mac Host and the Importer
app are test doubles (a small aiohttp app stands in for the Importer).
"""
import asyncio
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

SERVER = Path(__file__).resolve().parents[1] / "overlay/opt/wizard/setup/server.py"
INDEX = SERVER.parent / "static/index.html"


def load_server():
    spec = importlib.util.spec_from_file_location("wizard_setup_server_bring_test", SERVER)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load_server()


class FakeMac:
    """The Host's bring-* replies, recording what was asked."""

    def __init__(self, found=None, available=True):
        self.asked, self.found, self.available, self.packing = [], found or [], available, None

    def __call__(self, command, timeout=8):
        self.asked.append(command)
        if not self.available:
            return None
        if command == "bring-scan":
            return {"ok": True, "shared": True, "found": self.found}
        if command.startswith("bring-pack "):
            self.packing = command.split(" ", 1)[1].split(",")
            return {"ok": True, "state": "packing"}
        if command == "bring-status":
            return {"state": "done", "ids": self.packing, "done": []} if self.packing else {"state": "idle"}
        if command == "bring-clean":
            return {"ok": True, "removed": 1}
        return {"ok": False}


class BringStep(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.root = base / "state"
        self.root.mkdir()
        self.mac = FakeMac(found=[{"id": "hermes", "label": "Hermes", "chats": 12, "skills": 4, "memories": 2},
                                  {"id": "claude-code", "label": "Claude Code", "chats": 3},
                                  {"id": "ssh", "label": "nope"}])
        self.origin = None
        self.installs = []
        self.patches = [
            patch.object(server, "ROOT", self.root),
            patch.object(server, "STATE_PATH", self.root / "setup.json"),
            patch.object(server, "PORTRAIT_PATH", self.root / "portrait"),
            patch.object(server, "VOICE_PATH", self.root / "voice.json"),
            patch.object(server, "mac_bridge", self.mac),
            patch.object(server, "importer_origin", lambda: self.origin),
            patch.object(server, "start_importer_install", lambda: self.installs.append(1)),
            patch.object(server, "RUNTIPI", base / "runtipi"),
        ]
        for p in self.patches:
            p.start()
        server._bring_found.clear()

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.tmp.cleanup()

    def run_client(self, scenario):
        async def go():
            client = TestClient(TestServer(server.build_app()))
            await client.start_server()
            try:
                return await scenario(client)
            finally:
                await client.close()
        return asyncio.run(go())

    def test_found_lists_only_known_sources(self):
        async def scenario(c):
            r = await c.get("/api/bring")
            return r.status, await r.json()
        status, body = self.run_client(scenario)
        self.assertEqual(status, 200)
        self.assertEqual([f["id"] for f in body["found"]], ["hermes", "claude-code"])
        self.assertEqual(body["importer"], {"installed": False, "installing": False})

    def test_packed_zips_are_ready_only_once_wizard_sees_them_in_files(self):
        self.mac.packing = ["hermes"]
        inbox = server.RUNTIPI / "media/Inbox"
        orig = self.mac.__call__

        def status(command, timeout=8):
            if command == "bring-status":
                return {"state": "done", "ids": ["hermes"], "done": ["Hermes on this Mac.zip", "../escape.zip"]}
            return orig(command, timeout)
        with patch.object(server, "mac_bridge", status):
            async def scenario(c):
                return (await (await c.get("/api/bring")).json())["pack"]["ready"]
            self.assertEqual(self.run_client(scenario), [])   # the Mac folder isn't visible in the VM yet
            inbox.mkdir(parents=True)
            (inbox / "Hermes on this Mac.zip").write_bytes(b"PK")
            self.assertEqual(self.run_client(scenario), ["Inbox/Hermes on this Mac.zip"])

    def test_older_mac_app_offers_nothing_from_the_mac(self):
        self.mac.available = False
        async def scenario(c):
            return await (await c.get("/api/bring")).json()
        body = self.run_client(scenario)
        self.assertEqual(body["found"], [])
        self.assertFalse(body["bridge"])

    def test_start_installs_the_importer_and_packs_only_ticked_known_sources(self):
        async def scenario(c):
            r = await c.post("/api/bring/start", json={"ids": ["hermes", "../etc", "ssh"]})
            return r.status, await r.json()
        status, body = self.run_client(scenario)
        self.assertEqual(status, 200)
        self.assertEqual(self.installs, [1])
        self.assertIn("bring-pack hermes", self.mac.asked)
        self.assertEqual(self.mac.packing, ["hermes"])

    def test_cross_site_start_is_refused(self):
        async def scenario(c):
            r = await c.post("/api/bring/start", json={"ids": ["hermes"]}, headers={"Origin": "https://evil.example"})
            return r.status
        self.assertEqual(self.run_client(scenario), 403)
        self.assertNotIn("bring-pack hermes", self.mac.asked)

    def test_done_records_the_choice_and_removes_the_mac_zips(self):
        async def scenario(c):
            r = await c.post("/api/bring/done", json={"skipped": True})
            return await r.json()
        body = self.run_client(scenario)
        self.assertEqual(body["bring"], "skipped")
        self.assertEqual(json.loads((self.root / "setup.json").read_text())["bring"], "skipped")
        self.assertIn("bring-clean", self.mac.asked)

    def test_importer_passes_through_same_origin_until_setup_is_done(self):
        seen = []

        async def importer(request):
            seen.append((request.method, request.path_qs, request.headers.get("Host"), request.headers.get("Origin"),
                         request.headers.get("X-Wizard-Request"), await request.read()))
            return web.json_response({"ok": True}, headers={"Content-Security-Policy": "frame-ancestors 'self'"})

        async def scenario(c):
            app = web.Application()
            app.router.add_route("*", "/{tail:.*}", importer)
            fake = TestServer(app)
            await fake.start_server()
            self.origin = f"http://127.0.0.1:{fake.port}"
            try:
                g = await c.get("/importer/api/sources?x=1")
                p = await c.post("/importer/api/scan", data=b'{"path":"Inbox/a.zip"}',
                                 headers={"Content-Type": "application/json", "X-Wizard-Request": "importer"})
                csp = g.headers.get("Content-Security-Policy")
                server.save_state(done=True)
                after = await c.get("/importer/api/sources")
                return g.status, p.status, csp, after.status
            finally:
                await fake.close()

        get_status, post_status, csp, after = self.run_client(scenario)
        self.assertEqual((get_status, post_status), (200, 200))
        self.assertEqual(csp, "frame-ancestors 'self'")
        self.assertEqual(seen[0][:3], ("GET", "/api/sources?x=1", "127.0.0.1:8799"))
        # The Importer only trusts its own loopback Host and Origin, and its own request header on writes.
        self.assertEqual(seen[1][2:], ("127.0.0.1:8799", "http://127.0.0.1:8799", "importer", b'{"path":"Inbox/a.zip"}'))
        self.assertEqual(after, 404)
        self.assertEqual(len(seen), 2)

    def test_brand_marks_only_named_svgs(self):
        async def scenario(c):
            ok = await c.get("/wizard-os-home/brand/apps/hermes.svg")
            bad = await c.get("/wizard-os-home/brand/apps/..%2Fserver.py")
            return ok.status, bad.status
        self.assertEqual(self.run_client(scenario), (200, 404))


class BringPage(unittest.TestCase):
    """The page: step 4 is the bring step, the phone moved to 5, the first chat to 6, and a finished step resumes
    at the phone."""

    def setUp(self):
        self.html = INDEX.read_text()

    def test_steps_in_order(self):
        self.assertEqual(self.html.count('<i class="dot"></i>'), 6)
        for n, heading in ((4, "Bring what your old AI knows"), (5, "Use <span"), (6, "Give it its first job")):
            section = self.html.split(f'<section data-step="{n}"', 1)[1].split("</section>", 1)[0]
            self.assertIn(heading, section)

    def test_resume_skips_a_finished_bring_step(self):
        self.assertIn("show(state.brain && state.verified ? (state.bring ? 5 : 4)", self.html)
        self.assertIn("show(state.bring ? 5 : 4)", self.html)

    def test_importer_is_shown_from_this_origin(self):
        self.assertIn("f.src = '/importer/?embedded=1'", self.html)

    def test_what_was_ticked_opens_straight_in_the_importer(self):
        # Jan, 4 Dec: after "Bring them in" the Importer must not ask again which source: it opens at the preview.
        self.assertIn("bring.queue = (b.pack?.ready || [])", self.html)
        self.assertIn("imp.startScan({ path: f.path }, f.kind)", self.html)


if __name__ == "__main__":
    unittest.main()
