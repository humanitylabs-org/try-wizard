"""Mac setup's "Bring what your old AI knows" step: the Mac bridge, the Importer install, and /importer/ passing through
to the Importer app only while setup is open.

Runs the real setup server in process (aiohttp test client) against temporary folders; the Mac Host and the Importer
app are test doubles (a small aiohttp app stands in for the Importer).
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
        self.real_origin = server.importer_origin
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
            patch.dict(os.environ, {"WIZARD_BRING_OLD_AI": "1"}),   # the switch (BringSwitch tests it)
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

    def test_importer_address_is_kept_while_docker_is_too_busy_to_answer(self):
        # Seen on a 4 GB Mac VM, 7 Dec: `docker ps` took over 15 s while the Mac packed Hermes, /api/bring raised
        # TimeoutExpired and the step showed "Something went wrong on your Wizard".
        import subprocess
        calls = []

        def slow(*args, **kw):
            calls.append(args[0])
            raise subprocess.TimeoutExpired(["docker", *args], 15)

        def ok(*args, **kw):
            calls.append(args[0])
            out = "importer_wizardapps-importer-1\n" if args[0] == "ps" else "127.0.0.1:8805\n"
            return subprocess.CompletedProcess(["docker", *args], 0, out, "")
        with patch.object(server, "importer_origin", self.real_origin):
            server.forget_importer_origin()
            with patch.object(server, "docker", slow):
                self.assertIsNone(server.importer_origin())          # never seen: not there yet, no exception
            with patch.object(server, "docker", ok):
                self.assertEqual(server.importer_origin(), "http://127.0.0.1:8805")
                n = len(calls)
                self.assertEqual(server.importer_origin(), "http://127.0.0.1:8805")
                self.assertEqual(len(calls), n)                       # kept: no Docker call per request
            server.forget_importer_origin()
            with patch.object(server, "docker", ok):
                server.importer_origin()
            with patch.object(server, "IMPORTER_ORIGIN_TTL", 0), patch.object(server, "docker", slow):
                self.assertEqual(server.importer_origin(), "http://127.0.0.1:8805")   # busy: the last address holds
            server.forget_importer_origin()

    def test_brand_marks_only_named_svgs(self):
        async def scenario(c):
            ok = await c.get("/wizard-os-home/brand/apps/hermes.svg")
            bad = await c.get("/wizard-os-home/brand/apps/..%2Fserver.py")
            return ok.status, bad.status
        self.assertEqual(self.run_client(scenario), (200, 404))


class BringSwitch(unittest.TestCase):
    """Behind core switch wizard/bring-old-ai-onboarding, read from the owner's Look (Agent Service Pages API).
    Off (or unreadable): /api/state says bringOffered false and none of the bring routes answer."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.look = None
        self.reads = 0

        async def shell(method, path, body=None, timeout=10):
            if path == server.LOOK_FILE:
                self.reads += 1
                return (200, {"text": json.dumps(self.look), "version": "1"}) if self.look is not None else (404, {})
            return 404, {}
        env = {k: v for k, v in os.environ.items() if k != "WIZARD_BRING_OLD_AI"}
        self.patches = [patch.object(server, "ROOT", root), patch.object(server, "STATE_PATH", root / "setup.json"),
                        patch.object(server, "PORTRAIT_PATH", root / "portrait"),
                        patch.object(server, "VOICE_PATH", root / "voice.json"),
                        patch.object(server, "shell", shell), patch.object(server, "mac_bridge", FakeMac()),
                        patch.object(server, "importer_origin", lambda: None),
                        patch.object(server, "start_importer_install", lambda: None),
                        patch.dict(os.environ, env, clear=True)]
        for p in self.patches:
            p.start()
        server._bring_switch.clear()

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.tmp.cleanup()
        server._bring_switch.clear()

    def ask(self):
        async def go():
            client = TestClient(TestServer(server.build_app()))
            await client.start_server()
            try:
                out = {"state": (await (await client.get("/api/state")).json())["bringOffered"]}
                for method, path in (("GET", "/api/bring"), ("POST", "/api/bring/start"), ("POST", "/api/bring/done"),
                                     ("GET", "/importer/"), ("GET", "/wizard-os-home/brand/apps/hermes.svg")):
                    out[path] = (await client.request(method, path, json={})).status
                return out
            finally:
                await client.close()
        server._bring_switch.clear()
        return asyncio.run(go())

    def test_on_by_default_when_the_look_has_no_switch(self):
        for look in (None, {"version": 1, "tweaks": {}}):
            self.look = look
            out = self.ask()
            self.assertIs(out["state"], True, look)
            self.assertEqual(out["/api/bring"], 200, look)

    def test_off_when_the_look_turns_it_off(self):
        for look in ({"version": 1, "tweaks": {"wizard/bring-old-ai-onboarding": {"on": False, "at": 3}}},):
            self.look = look
            out = self.ask()
            self.assertIs(out.pop("state"), False, look)
            self.assertEqual(set(out.values()), {404}, (look, out))
            self.assertNotIn("bring", server.load_state())   # a refused Not now records nothing

    def test_on_when_the_look_turns_it_on(self):
        self.look = {"version": 1, "tweaks": {"wizard/bring-old-ai-onboarding": {"on": True, "at": 3}}}
        out = self.ask()
        self.assertIs(out["state"], True)
        self.assertEqual(out["/api/bring"], 200)
        self.assertEqual(out["/importer/"], 503)          # on, the Importer just isn't running here
        self.assertEqual(out["/wizard-os-home/brand/apps/hermes.svg"], 200)

    def test_env_forces_it_either_way(self):
        self.look = {"version": 1, "tweaks": {"wizard/bring-old-ai-onboarding": {"on": True, "at": 3}}}
        with patch.dict(os.environ, {"WIZARD_BRING_OLD_AI": "0"}):
            self.assertIs(self.ask()["state"], False)
        self.look = None
        with patch.dict(os.environ, {"WIZARD_BRING_OLD_AI": "1"}):
            self.assertIs(self.ask()["state"], True)

    def test_the_look_is_read_once_for_a_burst_of_requests(self):
        self.look = {"version": 1, "tweaks": {"wizard/bring-old-ai-onboarding": {"on": True, "at": 3}}}
        self.ask()
        self.assertLessEqual(self.reads, 2)


class BringPage(unittest.TestCase):
    """The page: the bring step sits between Waking and Phone (only with the switch on), and a finished step resumes
    at the phone."""

    def setUp(self):
        self.html = INDEX.read_text()

    def test_steps_in_order(self):
        # Six dots from the first screen (the Bring step is on by default), so the count never changes mid-setup;
        # Phone is step 4, the first chat 5. The Bring step is its own section between Waking and Phone.
        # No phone step any more (Miguel, 8 Dec): five dots; the phone section stays but is never shown.
        self.assertEqual(self.html.count('<i class="dot"></i>'), 5)
        for n, heading in (("bring", "Bring what your old AI knows"), ("4", "Use <span"), ("5", "Give it its first job")):
            section = self.html.split(f'<section data-step="{n}"', 1)[1].split("</section>", 1)[0]
            self.assertIn(heading, section)
        order = [self.html.index(f'<section data-step="{n}"') for n in ("3", "bring", "4")]
        self.assertEqual(order, sorted(order))

    def test_resume_skips_a_finished_bring_step(self):
        self.assertIn("const afterWake = () => (bringOn && !state.bring ? 'bring' : 5)", self.html)
        self.assertIn("show(state.brain && state.verified ? afterWake()", self.html)
        self.assertIn("show(afterWake())", self.html)

    def test_switch_off_keeps_five_dots_and_waking_to_phone(self):
        self.assertIn("bringOn = state.bringOffered === true", self.html)
        # Switch off: one dot goes before the first step shows (never added later).
        self.assertIn("if (!bringOn && !preboot) $('.dots .dot:last-child').remove()", self.html)
        self.assertNotIn("$('.dots').append(", self.html)
        self.assertIn("const lit = step === 'bring' ? 4 : step === 5 ? (bringOn ? 5 : 4) : step", self.html)
        self.assertIn("if (step === 4) step = opts.back ? (bringOn ? 'bring' : 3) : 5", self.html)
        # Back from the phone goes to Waking, or to the Bring step when it is on.
        self.assertIn("dataset.step === '4' && bringOn ? 'bring' : Number(b.dataset.back)", self.html)

    def test_importer_is_shown_from_this_origin(self):
        self.assertIn("f.src = '/importer/?embedded=1'", self.html)

    def test_every_place_is_one_tap_away_and_opens_its_steps(self):
        # Jan, 4 Dec: "I want to see all options of what to bring in, a button to expand the list".
        for place in ("'chatgpt'", "'claude'", "'claude-code'", "'hermes'", "'other'"):
            self.assertIn(f"{{ id: {place}, label:", self.html)
        self.assertIn('id="bringMoreBtn"', self.html)
        self.assertIn("bring.openAt = pl.id; bringStart([])", self.html)
        self.assertIn("imp.openGuide(id)", self.html)

    def test_ticks_are_the_kits_check_with_a_white_tick(self):
        # Jan, 4 Dec: the ticks looked odd; the Wizard UI kit's .wz-check, a white tick on the accent.
        self.assertIn('.wz-check svg { width: 14px; height: 14px; fill: none; stroke: var(--on-accent)', self.html)
        self.assertIn("--on-accent: #fff", self.html)
        self.assertNotIn("'✓'", self.html)
        self.assertIn("'--wz-on-accent': '#fff'", self.html)   # the Importer inside the step matches
        self.assertNotIn("f.title = 'Importer'", self.html)    # no tooltip over the Importer

    def test_what_was_ticked_opens_straight_in_the_importer(self):
        # Jan, 4 Dec: after "Bring them in" the Importer must not ask again which source: it opens at the preview.
        self.assertIn("bring.queue = (b.pack?.ready || [])", self.html)
        self.assertIn("imp.startScan({ path: f.path }, f.kind)", self.html)

    def test_two_sources_open_one_after_another(self):
        # Tester, #316: with Hermes and Claude Code both ticked, Claude Code's preview replaced Hermes's within a
        # third of a second. The next source waits until this one came in (done) or the owner went back (home).
        self.assertIn("if (bring.current) {", self.html)
        self.assertIn("if (view === 'done') { bring.doneAt = bring.doneAt || Date.now(); if (Date.now() - bring.doneAt < 1500) return }", self.html)
        self.assertIn("else if (view !== 'home') { bring.doneAt = 0; return }", self.html)


if __name__ == "__main__":
    unittest.main()
