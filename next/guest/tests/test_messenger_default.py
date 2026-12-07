"""Messenger on every new Mac Wizard (try-wizard#308). WAM is a test double; the unit, build and payload are real files."""
import importlib.machinery
import importlib.util
import json
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
cli = types.ModuleType('wam.cli')
cli.STORE = 'wizardapps'
wam = types.ModuleType('wam'); wam.cli = cli
with patch.dict(sys.modules, {'wam': wam, 'wam.cli': cli}):
    loader = importlib.machinery.SourceFileLoader('wizard_apps_messenger_test', str(ROOT / 'overlay/opt/wizard/bin/wizard-apps'))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    apps = importlib.util.module_from_spec(spec); loader.exec_module(apps)


class FreshApps:
    """Stand-in for wam.fresh_apps' record (fresh-install-apps.json in the App Manager's home)."""
    def __init__(self, doc): self.doc = doc
    def _read(self, home): return None if self.doc is None else json.loads(json.dumps(self.doc))
    def _write(self, home, doc): self.doc = doc


class Box:
    def __init__(self, td, installed=(), fail=0, setup_done=False, record=None):
        self.td = Path(td); self.have = set(installed); self.fail = fail; self.calls = []
        (self.td / 'setup.json').write_text(json.dumps({'done': True}) if setup_done else '{}')
        self.fresh = FreshApps(record)

    def install(self, ref):
        self.calls.append(ref)
        if self.fail:
            self.fail -= 1
            raise RuntimeError('App Index not reachable')
        self.have.add('messenger')

    def run(self):
        config = types.SimpleNamespace(home=self.td / 'wam-home')
        mods = {'wam': wam, 'wam.cli': cli, 'wam.fresh_apps': self.fresh}
        with patch.dict(sys.modules, mods), patch.object(wam, 'fresh_apps', self.fresh, create=True), \
                patch.object(apps, 'MESSENGER_STATUS', self.td / 'messenger.json'), \
                patch.object(apps, 'SETUP_STATE', self.td / 'setup.json'), \
                patch.object(apps, 'MESSENGER_IMAGES', self.td / 'messenger-images.json'), \
                patch.object(cli, 'Config', return_value=config, create=True), \
                patch.object(apps, 'wam_install', side_effect=self.install), \
                patch.object(apps, 'installed', side_effect=lambda c: set(self.have)), \
                patch.object(apps.time, 'sleep'):
            return apps.fetch_messenger()

    def status(self):
        return json.loads((self.td / 'messenger.json').read_text())


class MessengerOnANewMac(unittest.TestCase):
    def test_a_new_mac_installs_messenger_once_from_its_repo(self):
        with tempfile.TemporaryDirectory() as td:
            box = Box(td, record={'new_box': True, 'due': ['wizard-tinfoil'], 'done': ['wizard-tinfoil']})
            self.assertEqual(box.run()['state'], 'done')
            self.assertEqual(box.calls, ['humanitylabs-org/wizard-messenger'])
            self.assertTrue(box.status()['new_box'])
            # The App Manager's fresh-install record names it: it gets the Wizard's address at sign-in, never put back.
            self.assertEqual(box.fresh.doc['done'], ['wizard-tinfoil', 'messenger'])
            # Every later boot: nothing, even after the owner uninstalled it.
            box.have.clear()
            self.assertEqual(box.run()['state'], 'done')
            self.assertEqual(box.calls, ['humanitylabs-org/wizard-messenger'])

    def test_retries_until_the_app_index_answers(self):
        with tempfile.TemporaryDirectory() as td:
            box = Box(td, fail=2)
            self.assertEqual(box.run()['state'], 'done')
            self.assertEqual(len(box.calls), 3)
            self.assertIn('messenger', box.have)

    def test_a_mac_already_set_up_gets_nothing(self):
        # An existing Mac that receives this in a guest update is not a new Wizard (no 4 GB surprise install).
        with tempfile.TemporaryDirectory() as td:
            box = Box(td, setup_done=True)
            self.assertEqual(box.run()['state'], 'skipped')
            self.assertEqual(box.calls, [])
            # Decided once: finishing setup later doesn't change it, and a skipped Mac stays skipped.
            self.assertEqual(box.run()['state'], 'skipped')

    def test_already_installed_is_not_installed_again(self):
        with tempfile.TemporaryDirectory() as td:
            box = Box(td, installed={'messenger'})
            self.assertEqual(box.run()['state'], 'done')
            self.assertEqual(box.calls, [])

    def test_no_fresh_install_record_is_not_invented(self):
        # Without the App Manager's record, writing one would make a later installer run skip its new-box decision.
        with tempfile.TemporaryDirectory() as td:
            box = Box(td, record=None)
            self.assertEqual(box.run()['state'], 'done')
            self.assertIsNone(box.fresh.doc)


class WamInstall(unittest.TestCase):
    def test_runs_the_owners_wam_install_and_raises_on_failure(self):
        seen = []
        ok = types.SimpleNamespace(returncode=0, stdout='{}', stderr='')
        with patch.object(apps.subprocess, 'run', side_effect=lambda a, **k: seen.append(a) or ok):
            apps.wam_install('humanitylabs-org/wizard-messenger')
        self.assertEqual(seen, [[str(apps.WAM), 'install', 'humanitylabs-org/wizard-messenger']])
        bad = types.SimpleNamespace(returncode=1, stdout='', stderr='index unreachable')
        with patch.object(apps.subprocess, 'run', return_value=bad), self.assertRaisesRegex(RuntimeError, 'index unreachable'):
            apps.wam_install('humanitylabs-org/wizard-messenger')


COMPOSE = b"""
services:
  messenger:
    image: ${MESSENGER_IMAGE:-ghcr.io/humanitylabs-org/wizard-messenger:sha-1@sha256:aa}
  unified-init:
    image: ${MESSENGER_IMAGE:-ghcr.io/humanitylabs-org/wizard-messenger:sha-1@sha256:aa}
  postgres:
    image: postgres:17-alpine@sha256:bb
  matrix:
    image: ghcr.io/element-hq/synapse:v1.166.0@sha256:cc
"""


class Docker:
    """Stand-in for the build VM's Docker: `image inspect` and `pull` on a set of local images."""
    def __init__(self, have=(), fail=()):
        self.have, self.fail, self.calls = set(have), dict.fromkeys(fail, 99), []

    def __call__(self, *args, check=False):
        self.calls.append(args)
        image = args[-1]
        if args[:2] == ('image', 'inspect'):
            return types.SimpleNamespace(returncode=0 if image in self.have else 1, stdout='', stderr='')
        if args[0] == 'pull':
            if self.fail.get(image):
                self.fail[image] -= 1
                return types.SimpleNamespace(returncode=1, stdout='', stderr='toomanyrequests')
            self.have.add(image)
            return types.SimpleNamespace(returncode=0, stdout=image, stderr='')
        raise AssertionError(args)


class MessengerImagesInTheDisk(unittest.TestCase):
    """try-wizard#340: the disk carries Messenger's images; Messenger itself still installs per Mac."""
    def run_cache(self, td, docker, fetched):
        index = types.SimpleNamespace(resolve=lambda base, ref: {
            'id': 'messenger', 'repo': ref, 'install': {'commit': 'c' * 40},
            'manifest': {'runtime': {'compose': 'runtipi/docker-compose.yml'}}})
        selection = types.SimpleNamespace(resolve=lambda c, app, body: {**body, 'entry': index.resolve('', body['repo'])})
        mods = {'wam': wam, 'wam.cli': cli, 'wam.index': index, 'wam.store_selection': selection}
        c = types.SimpleNamespace(index='https://apps.example')
        with patch.dict(sys.modules, mods), patch.object(wam, 'index', index, create=True), \
                patch.object(wam, 'store_selection', selection, create=True), \
                patch.object(apps, 'MESSENGER_IMAGES', Path(td) / 'messenger-images.json'), \
                patch.object(apps, 'docker', docker), patch.object(apps.time, 'sleep'):
            return apps.cache_messenger_images(c, fetch=lambda url: fetched.append(url) or COMPOSE)

    def test_pulls_every_image_of_the_current_release_once_and_records_it(self):
        with tempfile.TemporaryDirectory() as td:
            docker, fetched = Docker(have={'postgres:17-alpine@sha256:bb'}), []
            doc = self.run_cache(td, docker, fetched)
            self.assertEqual(fetched, ['https://raw.githubusercontent.com/humanitylabs-org/wizard-messenger/'
                                       + 'c' * 40 + '/runtipi/docker-compose.yml'])
            want = ['ghcr.io/humanitylabs-org/wizard-messenger:sha-1@sha256:aa', 'postgres:17-alpine@sha256:bb',
                    'ghcr.io/element-hq/synapse:v1.166.0@sha256:cc']
            self.assertEqual(doc['images'], want)   # Docker Hub names too, each once, ${VAR:-default} resolved
            self.assertEqual(docker.have, set(want))
            pulls = [a[-1] for a in docker.calls if a[0] == 'pull']
            self.assertEqual(sorted(pulls), sorted(set(want) - {'postgres:17-alpine@sha256:bb'}))
            self.assertEqual(json.loads((Path(td) / 'messenger-images.json').read_text())['commit'], 'c' * 40)
            # Never an install: no wam, no compose, no container (keys stay per Mac).
            self.assertFalse([a for a in docker.calls if a[0] not in ('pull', 'image')])

    def test_retries_a_failed_pull_then_fails_the_build(self):
        with tempfile.TemporaryDirectory() as td:
            flaky = 'ghcr.io/element-hq/synapse:v1.166.0@sha256:cc'
            docker = Docker()
            docker.fail = {flaky: 1}   # one failed pull, then it works
            self.assertIn(flaky, self.run_cache(td, docker, [])['images'])
            docker = Docker()
            docker.fail = {flaky: 99}
            with self.assertRaisesRegex(SystemExit, 'could not be pulled into the disk'):
                self.run_cache(td, docker, [])

    def test_images_on_disk_counts_what_the_factory_left(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / 'messenger-images.json'
            p.write_text(json.dumps({'images': ['a/b:1', 'c/d:2']}))
            with patch.object(apps, 'MESSENGER_IMAGES', p), patch.object(apps, 'docker', Docker(have={'a/b:1'})):
                self.assertEqual(apps.images_on_disk(), '1/2')
            with patch.object(apps, 'MESSENGER_IMAGES', Path(td) / 'none.json'):
                self.assertEqual(apps.images_on_disk(), '')

    def test_factory_caches_them_after_its_prune(self):
        text = (ROOT / 'overlay/opt/wizard/bin/wizard-apps').read_text()
        body = text[text.index('def factory('):text.index('def engine_container(')]
        self.assertLess(body.index('"image", "prune", "-af"'), body.index('cache_messenger_images(c)'))


class FactoryAndImage(unittest.TestCase):
    def test_factory_never_ships_messenger_in_the_disk(self):
        text = (ROOT / 'overlay/opt/wizard/bin/wizard-apps').read_text()
        self.assertEqual(apps.PER_MAC, ['messenger'])
        self.assertIn('for app in PER_MAC:', text)
        self.assertIn('+ PER_MAC:', text)   # its data (keys) is removed too

    def test_disk_build_asks_the_app_manager_to_leave_messenger_off(self):
        src = (ROOT / 'overlay/opt/wizard/bin/wizard-provision').read_text()
        runs = [l for l in src.splitlines() if ('bash /tmp/os.sh' in l or 'wizard-app-manager/install.sh' in l)
                and not l.lstrip().startswith('#')]
        self.assertEqual(len(runs), 2)
        for line in runs:
            self.assertIn('WIZARD_MESSENGER_DEFAULT=0', line)

    def test_unit_runs_after_first_launch_only_and_is_enabled_in_the_image(self):
        unit = (ROOT / 'overlay/etc/systemd/system/wizard-messenger.service').read_text()
        self.assertIn('ConditionKernelCommandLine=!wizard.provision=1', unit)
        self.assertIn('ConditionPathExists=/var/lib/wizard/provisioned', unit)
        self.assertIn('User=wizard', unit)
        self.assertIn('ExecStart=/opt/wizard/bin/wizard-apps fetch-messenger', unit)
        self.assertIn('WantedBy=multi-user.target', unit)
        self.assertRegex((ROOT / 'build-image.sh').read_text(), r'wizard-provision wizard-messenger wizard-voice ')

    def test_guest_update_carries_and_enables_the_unit(self):
        self.assertIn("'etc/systemd/system/wizard-messenger.service'", (ROOT / 'build-code-payload.py').read_text())
        code = (ROOT / 'code-update.py').read_text()
        self.assertIn("MESSENGER = 'etc/systemd/system/wizard-messenger.service'", code)
        self.assertIn("run(['systemctl', 'enable', 'wizard-messenger.service']", code)
        self.assertNotIn("'start', 'wizard-messenger", code)


if __name__ == '__main__':
    unittest.main()
