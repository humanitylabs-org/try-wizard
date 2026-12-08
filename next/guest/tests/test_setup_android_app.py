"""try-wizard#268: the Mac setup phone step offers the current WizardOS Android app (a QR of its download).

Runs the real setup server in process (aiohttp test client). The release feed (wizard-ux phone.json) and the Agent
Service are local test doubles, so no network is needed.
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
PAGE = SERVER.parent / "static/index.html"
APK = "https://github.com/humanitylabs-org/wizard-ux/releases/download/android-v0.10.92/wizard-os-0.10.92.apk"


def load_server():
    spec = importlib.util.spec_from_file_location("wizard_setup_server_android_test", SERVER)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load_server()


class AndroidApp(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.feed = {"app": "ai.wizards.os", "versionName": "0.10.92", "asset_url": APK}
        self.feed_status = 200
        self.feed_hits = 0
        self.phone_status = 404  # the 0.4.0 Mac disk's Agent Service has no phone setup
        self.opened = []
        self.patches = [
            patch.object(server, "ROOT", root),
            patch.object(server, "STATE_PATH", root / "setup.json"),
            # Hermetic: never the test machine's own Tailscale (its phones would count as "the phone came").
            patch.object(server, "phone_that_opened_wizard", return_value=None),
            patch.object(server, "warm_certificate", return_value=None),
            patch.object(server, "PHONE_APPS", {"ios": "", "android": ""}),
            patch.object(server, "_android_release", {"at": 0.0, "app": None}),
            patch.object(server, "open_on_mac", side_effect=lambda url: self.opened.append(url) or True),
            # No Tailscale on this Wizard (test_setup_phone_tailscale.py covers the Wizard's own Tailscale).
            patch.object(server, "box_phone_status", lambda start=False: None),
        ]
        for p in self.patches:
            p.start()

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.tmp.cleanup()

    def run_app(self, fn):
        async def go():
            async def phone_json(_):
                self.feed_hits += 1
                return web.Response(status=self.feed_status, text=json.dumps(self.feed), content_type="application/json")

            async def shell_phone(_):
                if self.phone_status != 200:
                    return web.json_response({"error": "not_found"}, status=self.phone_status)
                return web.json_response({"step": "serving", "device_name": "merlin",
                                          "wizard_url": "https://merlin.tail1234.ts.net/", "phones": []})

            feed_app = web.Application()
            feed_app.add_routes([web.get("/phone.json", phone_json), web.get("/wizard/v1/setup/phone", shell_phone)])
            fake = TestServer(feed_app)
            await fake.start_server()
            base = f"http://127.0.0.1:{fake.port}"

            async def shell(method, path, body=None, **_):
                import aiohttp
                async with aiohttp.ClientSession() as s:
                    async with s.request(method, base + path) as r:
                        return r.status, await r.json()

            with patch.object(server, "ANDROID_RELEASE_URL", base + "/phone.json"), patch.object(server, "shell", shell):
                client = TestClient(TestServer(server.build_app()))
                await client.start_server()
                try:
                    return await fn(client)
                finally:
                    await client.close()
                    await fake.close()

        return asyncio.run(go())

    def phone(self):
        async def fn(client):
            r = await client.get("/api/phone")
            self.assertEqual(r.status, 200)
            return await r.json()
        return self.run_app(fn)

    def test_android_offered_even_when_connect_is_unavailable(self):
        view = self.phone()
        self.assertEqual(view["step"], "unavailable")
        self.assertEqual(view["apps"], {"ios": False, "android": True})
        self.assertEqual(view["android_app"], {"url": APK, "version": "0.10.92"})

    def test_android_offered_next_to_the_connect_qr(self):
        self.phone_status = 200
        view = self.phone()
        self.assertEqual(view["step"], "serving")
        self.assertEqual(view["connect_url"], "wizard://connect?origin=https%3A%2F%2Fmerlin.tail1234.ts.net")
        self.assertEqual(view["android_app"]["url"], APK)

    def test_release_is_read_once_then_cached(self):
        async def fn(client):
            for _ in range(3):
                await client.get("/api/phone")
        self.run_app(fn)
        self.assertEqual(self.feed_hits, 1)

    def test_only_a_wizardos_apk_on_wizard_ux_releases_is_offered(self):
        for bad in ({**self.feed, "app": "com.example.other"},
                    {**self.feed, "asset_url": "https://evil.example/wizard-os.apk"},
                    {**self.feed, "asset_url": APK + "?x=1"},
                    {**self.feed, "asset_url": APK.replace(".apk", ".zip")},
                    ["not", "an", "object"]):
            with self.subTest(bad=bad):
                server._android_release.update(at=0.0, app=None)
                self.feed = bad
                view = self.phone()
                self.assertEqual(view["android_app"], {"url": server.ANDROID_RELEASES_PAGE, "version": ""})

    def test_unreachable_feed_falls_back_to_the_release_page(self):
        self.feed_status = 502
        view = self.phone()
        self.assertEqual(view["apps"]["android"], True)
        self.assertEqual(view["android_app"]["url"], "https://github.com/humanitylabs-org/wizard-ux/releases/latest")

    def test_env_link_still_wins(self):
        with patch.object(server, "PHONE_APPS", {"ios": "", "android": "https://play.google.com/apps/testing/ai.wizards.os"}):
            view = self.phone()
        self.assertEqual(view["android_app"]["url"], "https://play.google.com/apps/testing/ai.wizards.os")
        self.assertEqual(self.feed_hits, 0)

    def test_open_android_opens_the_apk_link(self):
        async def fn(client):
            r = await client.post("/api/phone/open", json={"kind": "android"},
                                  headers={"Origin": str(client.make_url("")).rstrip("/")})
            return r.status, await r.json()
        status, body = self.run_app(fn)
        self.assertEqual((status, body), (200, {"opened": True}))
        self.assertEqual(self.opened, [APK])

    def test_page_draws_the_android_qr_and_keeps_iphone_coming_soon(self):
        page = PAGE.read_text()
        self.assertIn('id="apkQr"', page)
        self.assertIn("showApk(pc.raw?.android_app)", page)
        self.assertIn("$('#appIosNote').textContent = apps.ios ? 'App Store' : 'Coming soon'", page)
        # The Android card is no longer a button that opens the APK on the Mac.
        self.assertNotIn('<button class="choice" id="appAndroid"', page)


if __name__ == "__main__":
    unittest.main()
