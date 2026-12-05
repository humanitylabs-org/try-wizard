#!/usr/bin/env python3
"""os-feed.py publishes the WizardOS disk for Mac and promotes it (try-wizard#266).

Runs the real script against a stub `aws` (objects kept in a folder) and a local HTTP server standing in for
downloads.aiwizards.com, which serves that same folder: publish, rerun, changed bytes, a stale version, expired
credentials, a promotion held for the Mac app, the promotion itself with its rollback copy, and a second run.
"""
import functools
import hashlib
import http.server
import json
import os
import shutil
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

GUEST = Path(__file__).resolve().parents[1]
ROOT = GUEST.parents[1]
FEED = GUEST / 'os-feed.py'
SPLIT = GUEST / 'split-release.sh'
WORKFLOW = ROOT / '.github/workflows/os-image.yml'

STUB_AWS = r'''#!/usr/bin/env python3
import json, os, shutil, sys
from pathlib import Path
root = Path(os.environ["STUB_BUCKET_DIR"]); meta = root / ".meta"
a = sys.argv[1:]
if os.environ.get("STUB_EXPIRED"):
    sys.stderr.write("An error occurred (ExpiredToken) when calling the PutObject operation: token expired\n"); sys.exit(254)
def opt(name, default=None):
    return a[a.index(name) + 1] if name in a else default
op = a[a.index("s3api") + 1]
assert opt("--bucket") == "aiwizards-downloads", a
key = opt("--key"); dest = root / key
with open(root.parent / "aws-calls.log", "a") as log: log.write(op + " " + key + "\n")
def metadata():
    m = opt("--metadata")
    return dict(kv.split("=", 1) for kv in m.split(",")) if m else {}
def save_meta(extra):
    (meta / key).parent.mkdir(parents=True, exist_ok=True)
    (meta / (key + ".json")).write_text(json.dumps({"Metadata": metadata(), **extra}))
if op == "head-object":
    if not dest.exists():
        sys.stderr.write("An error occurred (404) when calling the HeadObject operation: Not Found\n"); sys.exit(254)
    m = json.loads((meta / (key + ".json")).read_text()) if (meta / (key + ".json")).exists() else {}
    print(json.dumps({"ContentLength": dest.stat().st_size, "Metadata": m.get("Metadata", {})}))
elif op == "put-object":
    if not key.startswith(("os/", "os-beta/", "os-dryrun/")):
        sys.stderr.write("An error occurred (AccessDenied) when calling the PutObject operation: Access Denied\n"); sys.exit(254)
    dest.parent.mkdir(parents=True, exist_ok=True); shutil.copyfile(opt("--body"), dest)
    save_meta({"CacheControl": opt("--cache-control")}); print("{}")
elif op == "copy-object":
    src = root / opt("--copy-source").split("/", 1)[1]
    dest.parent.mkdir(parents=True, exist_ok=True); shutil.copyfile(src, dest)
    save_meta({"CacheControl": opt("--cache-control")}); print("{}")
else:
    sys.stderr.write("unexpected " + op + "\n"); sys.exit(2)
'''


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format, *args):  # noqa: A002
        pass


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


@unittest.skipUnless(shutil.which('curl'), 'needs curl')
class OSFeed(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        self.bucket = self.dir / 'bucket'
        self.bucket.mkdir()
        bin_dir = self.dir / 'bin'
        bin_dir.mkdir()
        (bin_dir / 'aws').write_text(STUB_AWS)
        (bin_dir / 'aws').chmod(0o755)
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0),
                                                 functools.partial(Quiet, directory=str(self.bucket)))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.env = {**os.environ, 'PATH': f'{bin_dir}:{os.environ["PATH"]}', 'STUB_BUCKET_DIR': str(self.bucket),
                    'DOWNLOADS': f'http://127.0.0.1:{server.server_address[1]}', 'BUCKET': 'aiwizards-downloads',
                    'CLOUDFLARE_ACCOUNT_ID': 'acct', 'ENDPOINT': 'http://stub', 'GITHUB_STEP_SUMMARY': '',
                    'GITHUB_OUTPUT': str(self.dir / 'output')}
        self.env.pop('GITHUB_STEP_SUMMARY')
        # The public disk today: os/latest.json = 0.4.0.
        (self.bucket / 'os').mkdir()
        self.live = json.dumps({'version': '0.4.0', 'parts': [{'url': '0.4.0/wizard-os-0.4.0.tar.xz.part00'}]}).encode()
        (self.bucket / 'os/latest.json').write_bytes(self.live)

    def feed(self, version='0.6.0', min_app: 'int | None' = 354, payload=b'disk bytes ' * 1000):
        d = self.dir / f'feed-{version}-{len(payload)}'
        d.mkdir(exist_ok=True)
        parts = [payload[:6000], payload[6000:]]
        rows = []
        for i, p in enumerate(parts):
            name = f'wizard-os-{version}.tar.xz.part{i:02d}'
            (d / name).write_bytes(p)
            rows.append({'url': f'{version}/{name}', 'bytes': len(p), 'sha256': sha(p)})
        feed = {'version': version, 'sha256': sha(payload), 'bytes': len(payload), 'installBytes': 1,
                'background': [], 'parts': rows}
        if min_app is not None:
            feed['minAppBuild'] = min_app
        (d / 'latest.json').write_text(json.dumps(feed, indent=2))
        return d

    def run_feed(self, *args, **env):
        return subprocess.run(['python3', str(FEED), *args], env={**self.env, **env}, capture_output=True, text=True,
                              timeout=60)

    def calls(self):
        log = self.dir / 'aws-calls.log'
        return log.read_text().splitlines() if log.exists() else []

    def test_publish_writes_parts_then_the_tester_feed_last(self):
        d = self.feed()
        r = self.run_feed('publish', str(d))
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        for name in ('wizard-os-0.6.0.tar.xz.part00', 'wizard-os-0.6.0.tar.xz.part01'):
            self.assertEqual((self.bucket / 'os-beta/0.6.0' / name).read_bytes(), (d / name).read_bytes())
        self.assertEqual((self.bucket / 'os-beta/latest.json').read_bytes(), (d / 'latest.json').read_bytes())
        puts = [c for c in self.calls() if c.startswith('put-object')]
        self.assertEqual(puts[-1], 'put-object os-beta/latest.json')
        # The public feed is untouched: only the release train writes os/.
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), self.live)
        self.assertFalse(any(' os/' in c for c in puts))
        # A rerun with the same bytes skips the parts and succeeds.
        r = self.run_feed('publish', str(d))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('already published with the same bytes', r.stdout)

    def test_publish_never_overwrites_a_published_version(self):
        self.assertEqual(self.run_feed('publish', str(self.feed())).returncode, 0)
        r = self.run_feed('publish', str(self.feed(payload=b'other bytes ' * 1000)))
        self.assertEqual(r.returncode, 1)
        self.assertIn('already holds other bytes', r.stderr)

    def test_publish_refuses_old_versions_and_feeds_without_min_app_build(self):
        for feed, why in ((self.feed('0.4.1'), 'below 0.6.0'), (self.feed('0.6.1', min_app=None), 'minAppBuild')):
            r = self.run_feed('publish', str(feed))
            self.assertEqual(r.returncode, 1, feed)
            self.assertIn(why, r.stderr)
        (self.bucket / 'os/latest.json').write_text(json.dumps({'version': '0.7.0'}))
        r = self.run_feed('publish', str(self.feed('0.6.5')))
        self.assertEqual(r.returncode, 1)
        self.assertIn('not above the public os/latest.json', r.stderr)

    def test_publish_says_when_credentials_expired(self):
        r = self.run_feed('publish', str(self.feed()), STUB_EXPIRED='1')
        self.assertEqual(r.returncode, 1)
        self.assertIn('expired or were revoked', r.stderr)

    def test_promotion_waits_for_a_public_app_that_accepts_the_disk(self):
        self.assertEqual(self.run_feed('publish', str(self.feed())).returncode, 0)
        r = self.run_feed('promote', '--public-build', '353')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('HELD', r.stdout)
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), self.live)
        self.assertIn('promoted=false', (self.dir / 'output').read_text())

    def test_promotion_copies_the_disk_keeps_a_rollback_and_switches_the_feed_last(self):
        d = self.feed()
        self.assertEqual(self.run_feed('publish', str(d)).returncode, 0)
        r = self.run_feed('promote', '--public-build', '354')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        for name in ('wizard-os-0.6.0.tar.xz.part00', 'wizard-os-0.6.0.tar.xz.part01'):
            self.assertEqual((self.bucket / 'os/0.6.0' / name).read_bytes(), (d / name).read_bytes())
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), (d / 'latest.json').read_bytes())
        self.assertEqual((self.bucket / 'os/rollback/latest-before-0.6.0.json').read_bytes(), self.live)
        puts = [c for c in self.calls() if c.startswith(('put-object', 'copy-object'))]
        self.assertEqual(puts[-1], 'put-object os/latest.json')
        self.assertIn('promoted=true', (self.dir / 'output').read_text())
        # Relative part URLs resolve under os/ just as they did under os-beta/.
        feed = json.loads((self.bucket / 'os/latest.json').read_text())
        for row in feed['parts']:
            self.assertTrue((self.bucket / 'os' / row['url']).is_file())
        r = self.run_feed('promote', '--public-build', '360')
        self.assertEqual(r.returncode, 0)
        self.assertIn('nothing to promote', r.stdout)

    def test_split_release_writes_min_app_build(self):
        if not shutil.which('xz'):
            self.skipTest('needs xz')
        text = SPLIT.read_text()
        self.assertIn('feed["minAppBuild"] = int(min_app)', text)
        self.assertIn('MIN_APP_BUILD', text)


class Workflow(unittest.TestCase):
    def test_min_app_build_is_above_every_app_that_refuses_new_disks(self):
        text = WORKFLOW.read_text()
        line = next(l for l in text.splitlines() if l.strip().startswith('MIN_APP_BUILD:'))
        # 353 (WizardOS 0.8.42 for Mac) and every build before it accept only the 0.3.0/0.4.0 disks.
        self.assertGreaterEqual(int(line.split(':', 1)[1].strip().strip("'\"")), 354)

    def test_builds_with_empty_pins_so_os_sh_installs_the_wizardos_release(self):
        text = WORKFLOW.read_text()
        self.assertIn('WAM_COMMIT= WAM_IMAGE= ', text)
        self.assertIn('bash next/guest/build-image.sh all', text)
        self.assertIn('MIN_APP_BUILD="$MIN_APP_BUILD" bash next/guest/split-release.sh', text)
        self.assertIn('bash next/guest/os-boot-test.sh', text)
        build = (GUEST / 'build-image.sh').read_text()
        # ${X-default}: an empty value must stay empty (follow the release), only an unset one takes the old pins.
        self.assertIn('WAM_COMMIT=${WAM_COMMIT-', build)
        self.assertIn('WAM_IMAGE=${WAM_IMAGE-', build)

    def test_promotion_is_held_by_release_blockers_and_never_for_dry_runs(self):
        text = WORKFLOW.read_text()
        self.assertIn('label:release-blocker state:open', text)
        self.assertIn("!inputs.dry_run", text)
        self.assertIn('os-feed.py promote --public-build', text)


class BootTest(unittest.TestCase):
    def test_a_slow_boot_says_what_it_waited_on(self):
        # try-wizard#266: the first 0.6.0 boot opened its front door only after 1502 s and the console said why not.
        text = (GUEST / 'os-boot-test.sh').read_text()
        self.assertIn('systemd.journald.forward_to_console=1', text)
        self.assertIn('BOOT_WAIT_MAX', text)
        self.assertIn('if [[ -n "$up" ]] && (( up <= WAIT )); then echo BOOT_OK; exit 0; fi', text)
        self.assertIn('diskutil info', text)

    def test_the_disk_is_installed_where_a_mac_keeps_it(self):
        # try-wizard#266: the runner's work folder is on an external drive without holes; a Mac's is internal APFS.
        text = (GUEST / 'os-boot-test.sh').read_text()
        self.assertIn('/private/var/tmp', text)
        self.assertIn('tar -xSf - -C "$D"', text)
        self.assertIn('--disk "$D/disk.img"', text)
        self.assertIn('rm -rf "$D"\' EXIT', text)
        # Only the test boots with the console journal: the disk's own command line (what the app boots) stays quiet.
        build = (GUEST / 'build-image.sh').read_text()
        self.assertNotIn('forward_to_console', build)


if __name__ == '__main__':
    unittest.main()
