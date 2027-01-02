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
import socket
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
                    'GITHUB_OUTPUT': str(self.dir / 'output'),
                    # WizardOS releases/stable (public mirror), served by the same stub site; absent until a test puts it.
                    'WIZARDOS_STABLE_URL': f'http://127.0.0.1:{server.server_address[1]}/wizardos-stable'}
        self.env.pop('GITHUB_STEP_SUMMARY')
        # The public disk today: os/latest.json = 0.4.0.
        (self.bucket / 'os').mkdir()
        self.live = json.dumps({'version': '0.4.0', 'parts': [{'url': '0.4.0/wizard-os-0.4.0.tar.xz.part00'}]}).encode()
        (self.bucket / 'os/latest.json').write_bytes(self.live)

    def feed(self, version='0.6.0', min_app: 'int | None' = 354, payload=b'disk bytes ' * 1000, release='0.3.700'):
        d = self.dir / f'feed-{version}-{len(payload)}'
        d.mkdir(exist_ok=True)
        parts = [payload[:6000], payload[6000:]]
        rows = []
        for i, p in enumerate(parts):
            name = f'wizard-os-{version}.tar.xz.part{i:02d}'
            (d / name).write_bytes(p)
            rows.append({'url': f'{version}/{name}', 'bytes': len(p), 'sha256': sha(p)})
        feed = {'version': version, 'sha256': sha(payload), 'bytes': len(payload), 'installBytes': 1,
                'background': [], 'parts': rows, 'wizardosRelease': release}
        if min_app is not None:
            feed['minAppBuild'] = min_app
        (d / 'latest.json').write_text(json.dumps(feed, indent=2))
        return d

    def run_feed(self, *args, **env):
        # WizardOS For everyone for publish/promote: the feeds carry it (a promotion disk) unless a test says otherwise.
        if args[0] in ('publish', 'promote') and not (self.bucket / 'wizardos-stable').exists():
            (self.bucket / 'wizardos-stable').write_bytes(b'0.3.700\n')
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

    def test_promotion_waits_for_the_app_whose_guest_update_installs_on_the_disk(self):
        # try-wizard#295: 0.6.0 was published with minAppBuild 354, but app 354's bundled guest update rolls back on
        # that disk and setup never finishes. os/ waits for build 355 whatever the feed says.
        self.assertEqual(self.run_feed('publish', str(self.feed(min_app=354))).returncode, 0)
        r = self.run_feed('promote', '--public-build', '354')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('HELD: tester disk 0.6.0 needs Mac app build 355+', r.stdout)
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), self.live)
        r = self.run_feed('promote', '--public-build', '355')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertNotIn('HELD', r.stdout)
        self.assertEqual(json.loads((self.bucket / 'os/latest.json').read_text())['version'], '0.6.0')

    def test_promotion_copies_the_disk_keeps_a_rollback_and_switches_the_feed_last(self):
        d = self.feed()
        self.assertEqual(self.run_feed('publish', str(d)).returncode, 0)
        r = self.run_feed('promote', '--public-build', '355')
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

    def test_a_promotion_disk_goes_straight_to_os_without_the_promote_copy(self):
        d = self.feed()
        r = self.run_feed('publish', str(d), '--public', 'auto', '--public-build', '360')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('a promotion disk', r.stdout)
        for ch in ('os-beta', 'os'):
            for name in ('wizard-os-0.6.0.tar.xz.part00', 'wizard-os-0.6.0.tar.xz.part01'):
                self.assertEqual((self.bucket / ch / '0.6.0' / name).read_bytes(), (d / name).read_bytes())
            self.assertEqual((self.bucket / ch / 'latest.json').read_bytes(), (d / 'latest.json').read_bytes())
        self.assertEqual((self.bucket / 'os/rollback/latest-before-0.6.0.json').read_bytes(), self.live)
        calls = self.calls()
        self.assertFalse([c for c in calls if c.startswith('copy-object')])
        writes = [c for c in calls if c.startswith('put-object')]
        self.assertEqual(writes[-1], 'put-object os/latest.json')
        self.assertLess(writes.index('put-object os-beta/latest.json'), writes.index('put-object os/latest.json'))
        r = self.run_feed('promote', '--public-build', '360')
        self.assertIn('nothing to promote', r.stdout)

    def test_a_held_promotion_disk_waits_in_os_and_the_train_switches_it_without_a_copy(self):
        d = self.feed()
        r = self.run_feed('publish', str(d), '--public', 'auto', '--public-build', '')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('HELD', r.stdout)
        self.assertTrue((self.bucket / 'os/0.6.0/wizard-os-0.6.0.tar.xz.part00').is_file())
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), self.live)
        r = self.run_feed('promote', '--public-build', '360')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertFalse([c for c in self.calls() if c.startswith('copy-object')])
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), (d / 'latest.json').read_bytes())

    def test_a_tester_disk_goes_to_os_beta_only_and_is_never_promoted(self):
        for stable in (b'0.3.701\n', b'<html>'):   # testers are ahead of For everyone; stable unreadable
            shutil.rmtree(self.bucket / 'os-beta', ignore_errors=True)
            self.put('wizardos-stable', stable)
            r = self.run_feed('publish', str(self.feed()), '--public', 'auto', '--public-build', '360')
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
            self.assertIn('a tester disk', r.stdout)
            self.assertFalse((self.bucket / 'os/0.6.0').exists())
            r = self.run_feed('promote', '--public-build', '360')
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
            self.assertIn('not a promotion disk', r.stdout)
            self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), self.live)

    def test_a_dry_run_never_touches_os_even_for_a_promotion_disk(self):
        r = self.run_feed('publish', str(self.feed()), '--channel', 'os-dryrun', '--public', 'auto',
                          '--public-build', '360')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertFalse((self.bucket / 'os/0.6.0').exists())
        self.assertFalse([c for c in self.calls() if ' os/' in c])

    # try-wizard#338: the nightly run builds a disk by itself, with the next free version.
    NIGHTLY = '23 1 * * *'

    def plan(self, event, schedule='', version=''):
        out = self.dir / 'output'
        out.unlink(missing_ok=True)
        r = self.run_feed('plan', '--event', event, '--schedule', schedule, '--nightly', self.NIGHTLY,
                          '--version', version)
        lines = out.read_text().splitlines() if out.exists() else []
        return r, next((l.split('=', 1)[1] for l in lines if l.startswith('version=')), None)

    def put(self, key, data=b'x'):
        (self.bucket / key).parent.mkdir(parents=True, exist_ok=True)
        (self.bucket / key).write_bytes(data)

    def test_the_nightly_run_builds_the_next_free_version(self):
        # Today: os/ and os-beta/ serve 0.6.0; a dry run once used 0.6.90, and 0.6.1 was already used for a dry run.
        for ch in ('os', 'os-beta'):
            self.put(f'{ch}/latest.json', json.dumps({'version': '0.6.0'}).encode())
            self.put(f'{ch}/0.6.0/wizard-os-0.6.0.tar.xz.part00')
        self.put('os-dryrun/latest.json', json.dumps({'version': '0.6.90'}).encode())
        self.put('os-dryrun/0.6.1/wizard-os-0.6.1.tar.xz.part00')
        r, v = self.plan('schedule', self.NIGHTLY)
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertEqual(v, '0.6.2')
        self.assertIn('nightly', r.stdout)
        # A manual `next` does the same; the tester disk being ahead of os/ counts too.
        self.put('os-beta/latest.json', json.dumps({'version': '0.6.4'}).encode())
        r, v = self.plan('workflow_dispatch', version='next')
        self.assertEqual((r.returncode, v), (0, '0.6.5'), r.stderr)

    def test_the_first_nightly_disk_when_nothing_above_0_4_is_published(self):
        r, v = self.plan('schedule', self.NIGHTLY)
        self.assertEqual((r.returncode, v), (0, '0.6.1'), r.stderr)

    def test_the_six_hourly_schedule_and_an_empty_manual_run_only_run_the_train(self):
        for event, schedule in (('schedule', '17 */6 * * *'), ('workflow_dispatch', '')):
            r, v = self.plan(event, schedule)
            self.assertEqual((r.returncode, v), (0, ''), r.stderr)
            self.assertIn('only the release train', r.stdout)

    def test_the_train_builds_a_disk_when_wizardos_stable_moved_past_the_disks(self):
        # A new Mac should not need a WizardOS update at first setup: os/ carries 0.3.707, os-beta/ 0.3.710, stable is
        # 0.3.716 -> the 6-hourly train builds the next free disk. Equal or older stable: train only.
        self.put('os/latest.json', json.dumps({'version': '0.6.5', 'wizardosRelease': '0.3.707'}).encode())
        self.put('os-beta/latest.json', json.dumps({'version': '0.6.6', 'wizardosRelease': '0.3.710'}).encode())
        self.put('wizardos-stable', b'0.3.716\n')
        r, v = self.plan('schedule', '17 */6 * * *')
        self.assertEqual((r.returncode, v), (0, '0.6.7'), r.stderr + r.stdout)
        self.assertIn('stable is 0.3.716', r.stdout)
        for stable in (b'0.3.710\n', b'0.3.709\n'):
            self.put('wizardos-stable', stable)
            r, v = self.plan('schedule', '17 */6 * * *')
            self.assertEqual((r.returncode, v), (0, ''), r.stderr + r.stdout)
            self.assertIn('already carry WizardOS 0.3.710', r.stdout)
        # Stable unreadable or not a version: the train still runs, nothing is built, nothing fails.
        self.put('wizardos-stable', b'<html>')
        r, v = self.plan('schedule', '17 */6 * * *')
        self.assertEqual((r.returncode, v), (0, ''), r.stderr + r.stdout)
        self.assertIn('Could not read WizardOS stable', r.stdout)
        # An empty manual run never builds, however far behind.
        self.put('wizardos-stable', b'0.3.716\n')
        r, v = self.plan('workflow_dispatch', '')
        self.assertEqual((r.returncode, v), (0, ''), r.stderr)

    def test_a_typed_version_is_checked(self):
        self.put('os-beta/0.6.0/wizard-os-0.6.0.tar.xz.part00')
        r, v = self.plan('workflow_dispatch', version=' 0.7.0 ')
        self.assertEqual((r.returncode, v), (0, '0.7.0'), r.stderr)
        for typed, why in (('0.6.0', 'already published'), ('0.4.1', 'start at 0.6.0'), ('0.6', 'not a disk version'),
                           ('$(id)', 'not a disk version')):
            r, v = self.plan('workflow_dispatch', version=typed)
            self.assertEqual(r.returncode, 1, typed)
            self.assertIn(why, r.stderr)
            self.assertIsNone(v)

    def test_an_unreadable_downloads_site_builds_nothing(self):
        r = subprocess.run(['python3', str(FEED), 'plan', '--event', 'schedule', '--schedule', self.NIGHTLY,
                            '--nightly', self.NIGHTLY], env={**self.env, 'DOWNLOADS': 'http://127.0.0.1:9'},
                           capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 1)
        self.assertNotIn('version=', (self.dir / 'output').read_text() if (self.dir / 'output').exists() else '')

    # Promotion disk first (Miguel, 11 Dec 2026): the disk for the release about to go For everyone is built and
    # staged BEFORE releases/stable moves; os/latest.json switches the moment stable reaches it.
    def stage(self, version='0.6.0', release='0.3.701', stable=b'0.3.700\n'):
        self.put('wizardos-stable', stable)
        d = self.feed(version, release=release)
        r = self.run_feed('publish', str(d), '--public', 'auto', '--public-build', '360', '--candidate')
        return d, r

    def test_a_candidate_is_staged_in_os_and_os_latest_waits_for_stable(self):
        d, r = self.stage()
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('STAGED', r.stdout)
        for ch in ('os-beta', 'os'):
            for name in ('wizard-os-0.6.0.tar.xz.part00', 'wizard-os-0.6.0.tar.xz.part01'):
                self.assertEqual((self.bucket / ch / '0.6.0' / name).read_bytes(), (d / name).read_bytes())
        self.assertEqual((self.bucket / 'os-beta/latest.json').read_bytes(), (d / 'latest.json').read_bytes())
        self.assertEqual((self.bucket / 'os/candidate.json').read_bytes(), (d / 'latest.json').read_bytes())
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), self.live)
        self.assertNotIn('put-object os/latest.json', self.calls())
        # The train before stable moves: held, os/ untouched.
        r = self.run_feed('promote', '--public-build', '360')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('not a promotion disk', r.stdout)
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), self.live)
        # Stable reaches 0.3.701 (release-promote's wizardos-stable-moved): os/latest.json switches, no copy.
        self.put('wizardos-stable', b'0.3.701\n')
        r = self.run_feed('promote', '--public-build', '360', '--expect-stable', '0.3.701')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('reads 0.3.701', r.stdout)
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), (d / 'latest.json').read_bytes())
        self.assertEqual((self.bucket / 'os/rollback/latest-before-0.6.0.json').read_bytes(), self.live)
        self.assertFalse([c for c in self.calls() if c.startswith('copy-object')])
        self.assertEqual([c for c in self.calls() if c.startswith('put-object')][-1], 'put-object os/latest.json')

    def test_a_later_tester_disk_on_os_beta_does_not_strand_the_candidate(self):
        d, r = self.stage()
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        # Someone publishes another disk from the old stable meanwhile, held (no public build): os-beta/latest.json moves.
        r = self.run_feed('publish', str(self.feed('0.6.1', release='0.3.700')), '--public', 'auto', '--public-build', '')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertEqual(json.loads((self.bucket / 'os-beta/latest.json').read_text())['version'], '0.6.1')
        self.put('wizardos-stable', b'0.3.701\n')
        r = self.run_feed('promote', '--public-build', '360')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('staged candidate disk 0.6.0', r.stdout)
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), (d / 'latest.json').read_bytes())

    def test_a_candidate_must_not_be_older_than_stable_and_needs_a_readable_stable(self):
        for stable, why in ((b'0.3.702\n', 'older than For everyone'), (b'<html>', 'stable is unreadable')):
            shutil.rmtree(self.bucket / 'os-beta', ignore_errors=True)
            _d, r = self.stage(stable=stable)
            self.assertEqual(r.returncode, 1, r.stdout)
            self.assertIn(why, r.stderr)
            self.assertFalse((self.bucket / 'os/candidate.json').exists())
            self.assertFalse((self.bucket / 'os-beta/latest.json').exists())

    def test_a_candidate_that_is_already_stable_is_a_plain_promotion_disk(self):
        d, r = self.stage(stable=b'0.3.701\n')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('a promotion disk', r.stdout)
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), (d / 'latest.json').read_bytes())
        self.assertFalse((self.bucket / 'os/candidate.json').exists())

    def test_a_dry_run_candidate_never_touches_os(self):
        self.put('wizardos-stable', b'0.3.700\n')
        r = self.run_feed('publish', str(self.feed(release='0.3.701')), '--channel', 'os-dryrun', '--public', 'auto',
                          '--public-build', '360', '--candidate')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('Dry run: candidate disk', r.stdout)
        self.assertFalse([c for c in self.calls() if ' os/' in c])
        self.assertTrue((self.bucket / 'os-dryrun/latest.json').exists())

    def test_expect_stable_gives_up_after_the_wait_and_fails_closed(self):
        self.stage()
        r = self.run_feed('promote', '--public-build', '360', '--expect-stable', '0.3.701', STABLE_WAIT='1')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('still reads 0.3.700', r.stdout)
        self.assertEqual((self.bucket / 'os/latest.json').read_bytes(), self.live)

    def plan_w(self, wizardos, version='next', event='workflow_dispatch'):
        out = self.dir / 'output'
        out.unlink(missing_ok=True)
        r = self.run_feed('plan', '--event', event, '--schedule', '', '--nightly', self.NIGHTLY, '--version', version,
                          '--wizardos', wizardos)
        lines = out.read_text().splitlines() if out.exists() else []
        get = lambda k: next((l.split('=', 1)[1] for l in lines if l.startswith(k + '=')), None)  # noqa: E731
        return r, get('version'), get('wizardos')

    def test_a_candidate_run_checks_the_wizardos_release(self):
        self.put('wizardos-stable', b'0.3.700\n')
        self.put('0.3.701.json', b'{}')
        r, v, w = self.plan_w('0.3.701')
        self.assertEqual((r.returncode, v, w), (0, '0.6.1', '0.3.701'), r.stderr + r.stdout)
        self.assertIn('Promotion candidate', r.stdout)
        for wizardos, version, why in (('0.3.699', 'next', 'older than WizardOS For everyone'),
                                       ('0.3.705', 'next', 'not in the public release mirror'),
                                       ('0.3.701', '', 'needs a manual run with a version'),
                                       ('latest', 'next', 'not a disk version')):
            r, v, w = self.plan_w(wizardos, version)
            self.assertEqual(r.returncode, 1, (wizardos, r.stdout))
            self.assertIn(why, r.stderr)
        # No wizardos: the output says so (empty), the build follows stable as before.
        r, v, w = self.plan_w('')
        self.assertEqual((r.returncode, w), (0, ''), r.stderr)

    # Every For testers cut rebuilds the disk (Miguel, 29 Dec 2026): repository_dispatch wizardos-testers-cut.
    def plan_cut(self, release, **env):
        out = self.dir / 'output'
        out.unlink(missing_ok=True)
        r = self.run_feed('plan', '--event', 'repository_dispatch', '--schedule', '', '--nightly', self.NIGHTLY,
                          '--version', '', '--wizardos', '', '--dispatch', 'wizardos-testers-cut', '--release', release,
                          **env)
        lines = out.read_text().splitlines() if out.exists() else []
        get = lambda k: next((l.split('=', 1)[1] for l in lines if l.startswith(k + '=')), None)  # noqa: E731
        return r, get('version'), get('wizardos')

    def test_a_testers_cut_builds_the_next_disk_for_the_newest_testers_release(self):
        self.put('wizardos-stable', b'0.3.700\n')
        self.put('os-beta/latest.json', json.dumps({'version': '0.6.4', 'wizardosRelease': '0.3.702'}).encode())
        for v in ('0.3.703', '0.3.705'):
            self.put(f'{v}.json', b'{}')
        # The mirror's releases/latest is newer than the payload (two cuts landed): the newest one is built.
        self.put('latest', b'0.3.705\n')
        r, v, w = self.plan_cut('0.3.703')
        self.assertEqual((r.returncode, v, w), (0, '0.6.5', '0.3.705'), r.stderr + r.stdout)
        self.assertIn('newest For testers release 0.3.705', r.stdout)
        # The pointer is still cached on the older release: the dispatched one counts once its release file is public.
        self.put('latest', b'0.3.702\n')
        r, v, w = self.plan_cut('0.3.705')
        self.assertEqual((r.returncode, v, w), (0, '0.6.5', '0.3.705'), r.stderr + r.stdout)
        self.assertIn('latest pointer still reads 0.3.702', r.stdout)
        # ...but never a dispatched release that is not public.
        r, v, w = self.plan_cut('0.3.709')
        self.assertEqual((r.returncode, v, w), (0, '', ''), r.stderr + r.stdout)
        self.assertIn('not in the public release mirror', r.stdout)
        self.assertIn('already carries WizardOS 0.3.702', r.stdout)

    def test_a_testers_cut_builds_nothing_when_os_beta_already_carries_it_or_newer(self):
        self.put('wizardos-stable', b'0.3.700\n')
        self.put('0.3.705.json', b'{}')
        self.put('latest', b'0.3.705\n')
        for have in ('0.3.705', '0.3.706'):
            self.put('os-beta/latest.json', json.dumps({'version': '0.6.4', 'wizardosRelease': have}).encode())
            r, v, w = self.plan_cut('0.3.705')
            self.assertEqual((r.returncode, v, w), (0, '', ''), r.stderr + r.stdout)
            self.assertIn(f'already carries WizardOS {have}', r.stdout)

    def test_a_testers_cut_payload_is_untrusted(self):
        self.put('wizardos-stable', b'0.3.700\n')
        self.put('os-beta/latest.json', json.dumps({'version': '0.6.4', 'wizardosRelease': '0.3.701'}).encode())
        self.put('0.3.702.json', b'{}')
        self.put('latest', b'0.3.702\n')
        for bad in ('$(id)', '0.3.999; rm -rf /', '0.3.999\n::warning::x', '{"a": 1}', '../../0.3.1', '０.３.９'):
            r, v, w = self.plan_cut(bad)
            self.assertEqual((r.returncode, v, w), (0, '0.6.5', '0.3.702'), (bad, r.stderr + r.stdout))
            self.assertIn('Ignoring the dispatched release', r.stdout)
            self.assertNotIn(bad, r.stdout + r.stderr)
        # No payload at all: the mirror decides.
        r, v, w = self.plan_cut('')
        self.assertEqual((r.returncode, v, w), (0, '0.6.5', '0.3.702'), r.stderr + r.stdout)
        # Neither the pointer nor a usable payload reads: nothing is built, nothing fails.
        self.put('latest', b'<html>')
        r, v, w = self.plan_cut('nope')
        self.assertEqual((r.returncode, v, w), (0, '', ''), r.stderr + r.stdout)
        self.assertIn('newest For testers release is unreadable', r.stdout)

    def test_the_relayed_manual_run_decides_again_when_it_starts(self):
        # The repository_dispatch run relays to workflow_dispatch version=next wizardos=<hint> testers_cut=true.
        self.put('wizardos-stable', b'0.3.700\n')
        self.put('os-beta/latest.json', json.dumps({'version': '0.6.4', 'wizardosRelease': '0.3.702'}).encode())
        for v in ('0.3.703', '0.3.705'):
            self.put(f'{v}.json', b'{}')
        self.put('latest', b'0.3.705\n')
        run = lambda hint, version='next', event='workflow_dispatch': self.run_feed(  # noqa: E731
            'plan', '--event', event, '--nightly', self.NIGHTLY, '--version', version, '--wizardos', hint,
            '--testers-cut', 'true')
        out = self.dir / 'output'
        r = run('0.3.703')   # a newer cut landed while it waited: the newest is built
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('version=0.6.5\nwizardos=0.3.705\n', out.read_text())
        out.unlink()
        self.put('os-beta/latest.json', json.dumps({'version': '0.6.5', 'wizardosRelease': '0.3.705'}).encode())
        r = run('0.3.705')   # an earlier run already built it: nothing
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('version=\nwizardos=\n', out.read_text())
        for version, event in (('', 'workflow_dispatch'), ('0.7.0', 'workflow_dispatch'), ('next', 'schedule')):
            r = run('0.3.705', version, event)
            self.assertEqual(r.returncode, 1, (version, event, r.stdout))
            self.assertIn('needs a manual run with version next', r.stderr)

    def test_other_dispatches_and_events_keep_their_plan(self):
        self.put('wizardos-stable', b'0.3.700\n')
        self.put('0.3.705.json', b'{}')
        self.put('latest', b'0.3.705\n')
        # wizardos-stable-moved only runs the train, payload or not.
        out = self.dir / 'output'
        r = self.run_feed('plan', '--event', 'repository_dispatch', '--nightly', self.NIGHTLY,
                          '--dispatch', 'wizardos-stable-moved', '--release', '0.3.705')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('version=\n', out.read_text())
        self.assertIn('only the release train', r.stdout)
        # A manual run without a version still builds nothing.
        r, v = self.plan('workflow_dispatch', '')
        self.assertEqual((r.returncode, v), (0, ''), r.stderr)

    def test_scheduled_runs_build_no_disk_while_a_candidate_waits(self):
        self.put('os-beta/latest.json', json.dumps({'version': '0.4.0', 'wizardosRelease': '0.3.690'}).encode())
        self.put('wizardos-stable', b'0.3.700\n')
        self.put('os/candidate.json', json.dumps({'version': '0.6.3', 'wizardosRelease': '0.3.701',
                                                  'minAppBuild': 354}).encode())
        for schedule in (self.NIGHTLY, '17 */6 * * *'):
            r, v = self.plan('schedule', schedule)
            self.assertEqual((r.returncode, v), (0, ''), r.stderr + r.stdout)
            self.assertIn('is staged and waits for For everyone', r.stdout)
        # A manual `next` still builds (the operator's choice).
        r, v = self.plan('workflow_dispatch', version='next')
        self.assertEqual((r.returncode, v), (0, '0.6.4'), r.stderr + r.stdout)
        # Stale (its promotion never came): the nightly builds again.
        r = self.run_feed('plan', '--event', 'schedule', '--schedule', self.NIGHTLY, '--nightly', self.NIGHTLY,
                          CANDIDATE_HOURS='0')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn('no longer holding disk builds', r.stdout)
        self.assertIn('version=0.6.4', (self.dir / 'output').read_text())
        # Stable reached the candidate: the 6-hourly train does not build another disk; its promote job switches os/.
        self.put('wizardos-stable', b'0.3.701\n')
        r, v = self.plan('schedule', '17 */6 * * *')
        self.assertEqual((r.returncode, v), (0, ''), r.stderr + r.stdout)
        self.assertIn('already carry WizardOS 0.3.701', r.stdout)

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

    def test_a_disk_is_built_every_night_without_a_person(self):
        # try-wizard#338: the nightly cron, the NIGHTLY the plan job compares it with, and the build following the plan.
        text = WORKFLOW.read_text()
        crons = [l.split(':', 1)[1].strip().strip("'") for l in text.splitlines() if l.strip().startswith('- cron:')]
        nightly = next(l for l in text.splitlines() if l.strip().startswith('NIGHTLY:')).split(':', 1)[1].strip()
        self.assertIn(nightly.strip("'"), crons)
        self.assertIn('17 */6 * * *', crons)
        self.assertIn('os-feed.py plan --event "$EVENT" --schedule "${SCHEDULE:-}" --nightly "$NIGHTLY"', text)
        self.assertIn('SCHEDULE: ${{ github.event.schedule }}', text)
        build = text.split('\n  build:\n', 1)[1].split('\n  publish:\n', 1)[0]
        self.assertIn('needs: plan', build)
        self.assertIn("needs.plan.outputs.version != ''", build)
        self.assertNotIn("github.event_name == 'workflow_dispatch'", build)

    def test_promotion_is_held_by_release_blockers_and_never_for_dry_runs(self):
        text = WORKFLOW.read_text()
        self.assertIn('label:release-blocker state:open', text)
        self.assertIn("!inputs.dry_run", text)
        self.assertIn('os-feed.py promote --public-build', text)


    def test_a_promotion_switches_os_within_minutes_of_stable_moving(self):
        text = WORKFLOW.read_text()
        self.assertIn('types: [wizardos-stable-moved, wizardos-testers-cut]', text)
        # Its own concurrency group: never queued behind an hour-long disk build.
        self.assertIn("github.event_name == 'repository_dispatch' && (github.event.action == 'wizardos-stable-moved' "
                      "&& 'wizardos-mac-disk-promote' || 'wizardos-mac-disk-relay') || 'wizardos-mac-disk'", text)
        self.assertIn('EXPECT_STABLE: ${{ github.event.client_payload.stable }}', text)
        self.assertIn('--expect-stable "$EXPECT_STABLE"', text)
        # The candidate input reaches the plan, the build (os.sh WIZARD_RELEASE), the release check and the publish.
        self.assertIn('--wizardos "${WIZARDOS:-}"', text)
        self.assertIn('--target "${WIZARDOS:-}"', text)
        self.assertIn('WIZARD_RELEASE: ${{ needs.plan.outputs.wizardos }}', text)
        self.assertIn('the promotion candidate disk carries WizardOS', text)
        self.assertIn('${CANDIDATE:+--candidate}', text)
        build = (GUEST / 'build-image.sh').read_text()
        self.assertIn("printf 'export WIZARD_RELEASE=%s\\n' \"$WIZARD_RELEASE\" >> \"$WORK/g/provision.env\"", build)


    def test_every_testers_cut_queues_a_disk_build_with_an_untrusted_payload(self):
        text = WORKFLOW.read_text()
        # Builds share one group and never cancel a running build: only the newest pending run waits.
        conc = text.split('\nconcurrency:\n', 1)[1].split('\n\n', 1)[0]
        self.assertIn("|| 'wizardos-mac-disk'", conc)
        self.assertIn('cancel-in-progress: false', conc)
        plan = text.split('\n  plan:\n', 1)[1].split('\n  build:\n', 1)[0]
        self.assertIn('DISPATCH: ${{ github.event.action }}', plan)
        self.assertIn('RELEASE: ${{ github.event.client_payload.release }}', plan)
        self.assertIn('--dispatch "${DISPATCH:-}" --release "${RELEASE:-}"', plan)
        # The Thales guard refuses repository_dispatch jobs: that run relays to a workflow_dispatch run instead.
        relay = text.split('\n  relay:\n', 1)[1].split('\n  build:\n', 1)[0]
        self.assertIn("if: (github.event_name == 'repository_dispatch' ||", relay)
        self.assertIn('actions: write', relay)
        self.assertIn('runs-on: ubuntu-latest', relay)
        self.assertIn('gh workflow run os-image.yml -R "$GITHUB_REPOSITORY" --ref main -f version=next '
                      '-f wizardos="$WIZARDOS" \\\n            -f testers_cut=true', relay)
        build = text.split('\n  build:\n', 1)[1].split('\n  publish:\n', 1)[0]
        self.assertIn("github.event_name != 'repository_dispatch'", build)
        self.assertIn('--testers-cut "${TESTERS_CUT:-false}"', plan)
        self.assertIn("'wizardos-mac-disk-relay'", conc)
        # The payload reaches the shell only as an environment variable, never interpolated into a script.
        for block in text.split('run: |')[1:]:
            script = block.split('\n      - ', 1)[0].split('\n  ', 1)[0]
            self.assertNotIn('client_payload', script)

    def test_the_six_hourly_train_never_replaces_a_waiting_build(self):
        # 2 Jan 2027: GitHub keeps one pending run per group; the train took the place of the 0.3.1066 build.
        text = WORKFLOW.read_text()
        train = "github.event.schedule == '17 */6 * * *'"
        conc = text.split('\nconcurrency:\n', 1)[1].split('\n\n', 1)[0]
        self.assertIn(f"group: ${{{{ {train} && 'wizardos-mac-disk-train' || ", conc)
        # Outside the builds' queue it must not build: two builds would pick the same disk version.
        build = text.split('\n  build:\n', 1)[1].split('\n  publish:\n', 1)[0]
        self.assertIn("github.event.schedule != '17 */6 * * *'", build)
        relay = text.split('\n  relay:\n', 1)[1].split('\n  build:\n', 1)[0]
        self.assertIn(f"|| {train}) && needs.plan.outputs.version != ''", relay)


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


# A stand-in VM for os-boot-test.sh: serves the front door with 200 and the window's door the way local-proxy.conf
# does: 421 for any Host but the Mac window's, the Wizard shell page for 127.0.0.1:48023 (or 421 for every Host
# when DOOR_SHELL=none: nginx up, nothing behind it).
FAKE_VMRUN = r'''#!/usr/bin/env python3
import http.server, os, sys, threading
args = sys.argv[1:]
bridges = [args[i + 1] for i, a in enumerate(args) if a == '--bridge']
console = args[args.index('--console') + 1]
open(console, 'w').write('[    1.000000] systemd[1]: Started stand-in.\n')
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        guest = self.server.guest
        if guest == '8930' and self.path == '/api/version':   # WizardOS's setup page (wizard-setup), try-wizard#372
            body = b'{"from": "wizardos", "commit": "0000000"}'
            self.send_response(200)
        elif guest == '8930' or (os.environ.get('DOOR_SHELL') != 'none' and self.headers.get('Host') == '127.0.0.1:48023'):
            body = b'<html><head><title>Wizard</title></head></html>'
            self.send_response(200)
        else:
            body = b'misdirected'
            self.send_response(421)
        self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
for b in bridges:
    host, guest = b.split(':')
    s = http.server.ThreadingHTTPServer(('127.0.0.1', int(host)), H)
    s.guest = guest
    threading.Thread(target=s.serve_forever, daemon=True).start()
threading.Event().wait()
'''


class BootTestRun(unittest.TestCase):
    """Runs the real os-boot-test.sh against a stand-in VM (try-wizard#266: the first 0.6.0 disk passed its boot test
    on a 421 from the window's door, which says only that nginx is up, not that the Wizard shell answers)."""

    def run_boot_test(self, door_shell):
        tmp = Path(tempfile.mkdtemp(prefix='boot-test-266-'))
        self.addCleanup(shutil.rmtree, tmp, True)
        src = tmp / 'src'; (src / 'boot').mkdir(parents=True)
        files = {'rootfs.img': b'\0' * 4096, 'boot/vmlinux': b'kernel', 'boot/initrd': b'initrd'}
        for rel, data in files.items():
            (src / rel).write_bytes(data)
        (src / 'manifest.json').write_text(json.dumps({
            'version': '0.6.0', 'stack': 'wizard-os-0.2-runtipi', 'cmdline': 'console=hvc0 root=/dev/vda rw',
            'files': {rel: hashlib.sha256(data).hexdigest() for rel, data in files.items()},
            'provision': {'wizardos_release': '0.3.615'}, 'memoryMiB': 512}))
        archive = tmp / 'wizard-os-0.6.0.tar.xz'
        subprocess.run(f'tar -cf - -C "{src}" . | xz -0 > "{archive}"', shell=True, check=True)
        vmrun = tmp / 'vmrun'; vmrun.write_text(FAKE_VMRUN); vmrun.chmod(0o755)
        ports = []
        for _ in range(2):
            with socket.socket() as s:
                s.bind(('127.0.0.1', 0)); ports.append(s.getsockname()[1])
        env = dict(os.environ, BOOT_VMRUN=str(vmrun), BOOT_SETUP_PORT=str(ports[0]), BOOT_UX_PORT=str(ports[1]),
                   BOOT_WAIT='15', BOOT_WAIT_MAX='15', BOOT_DISK_DIR=str(tmp / 'disk'), DOOR_SHELL=door_shell)
        r = subprocess.run(['bash', str(GUEST / 'os-boot-test.sh'), str(archive), str(tmp / 'work')], env=env,
                           capture_output=True, text=True, timeout=120)
        return r.returncode, r.stdout + r.stderr

    def test_passes_when_the_window_gets_the_wizard_shell(self):
        rc, out = self.run_boot_test('up')
        self.assertEqual(rc, 0, out)
        self.assertIn('Wizard shell HTTP 200', out)
        self.assertIn('title: Wizard', out)
        self.assertIn('BOOT_OK', out)

    def test_fails_when_the_door_only_answers_421(self):
        rc, out = self.run_boot_test('none')
        self.assertNotEqual(rc, 0, out)
        self.assertIn('Wizard shell HTTP 421', out)
        self.assertNotIn('BOOT_OK', out)


if __name__ == '__main__':
    unittest.main()
