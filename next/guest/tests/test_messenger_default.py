"""Messenger on every new Mac Wizard (try-wizard#308). WAM is a test double; the unit, build and payload are real files."""
import importlib.machinery
import importlib.util
import json
import os
import sys
import time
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
    def __init__(self, td, installed=(), fail=0, setup_done=False, record=None, setup=None, unit_at=None):
        self.td = Path(td); self.have = set(installed); self.fail = fail; self.calls = []
        self.setup(setup if setup is not None else ({'done': True} if setup_done else {}))
        unit = self.td / 'wizard-messenger.service'; unit.write_text('[Unit]\n')
        if unit_at is not None:
            os.utime(unit, (unit_at, unit_at))
        self.fresh = FreshApps(record)
        self.ups = []

    def setup(self, doc):
        (self.td / 'setup.json').write_text(json.dumps(doc))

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
                patch.object(apps, 'MESSENGER_UNIT', self.td / 'wizard-messenger.service'), \
                patch.object(apps, 'MESSENGER_IMAGES', self.td / 'messenger-images.json'), \
                patch.object(cli, 'Config', return_value=config, create=True), \
                patch.object(apps, 'wam_install', side_effect=self.install), \
                patch.object(apps, 'installed', side_effect=lambda c: set(self.have)), \
                patch.object(apps, 'ensure_messenger_up', side_effect=lambda c: self.ups.append(1)), \
                patch.object(apps.time, 'sleep'):
            return apps.fetch_messenger()

    def status(self):
        return json.loads((self.td / 'messenger.json').read_text())


class MessengerRunsAndIsOnTheRail(unittest.TestCase):
    """Miguel's 0.8.58 Mac (8 Dec): setup ended with only Wizard in the app rail. Listed as installed is not enough:
    Messenger must run and be in apps.json (wam links) before it is marked done."""
    def up(self, statuses, start_ok=True, containers_up=False):
        seq = list(statuses); calls = []
        rt = types.SimpleNamespace(
            wait_status=lambda urn, want, t: seq.pop(0) if len(seq) > 1 else seq[0],
            start=lambda urn: calls.append(('start', urn)) if start_ok else (_ for _ in ()).throw(RuntimeError('x')))
        c = types.SimpleNamespace(runtipi=lambda: rt)
        def run(cmd, **kw):
            calls.append(tuple(cmd[1:])); return types.SimpleNamespace(returncode=0, stdout='', stderr='')
        with patch.object(cli, 'STORE', 'wizardapps', create=True), patch.object(apps.subprocess, 'run', side_effect=run), \
                patch.object(apps, 'messenger_containers_up', return_value=containers_up), \
                patch.object(apps, 'wam_install', side_effect=lambda ref: calls.append(('install', ref))):
            apps.ensure_messenger_up(c)
        return calls

    def test_running_messenger_is_linked(self):
        self.assertEqual(self.up(['running']), [('links',)])

    def test_stopped_messenger_is_started_then_linked(self):
        self.assertEqual(self.up(['stopped', 'running']), [('start', 'messenger:wizardapps'), ('links',)])

    def test_messenger_that_will_not_start_is_installed_again(self):
        calls = self.up(['stopped', 'stopped', 'running'])
        self.assertIn(('uninstall', 'messenger', '--force'), calls)
        self.assertIn(('install', 'humanitylabs-org/wizard-messenger'), calls)
        self.assertEqual(calls[-1], ('links',))

    def test_serving_messenger_that_stock_runtipi_reads_stopped_is_never_reinstalled(self):
        # WizardOS 0.3.711 (stock Runtipi, For testers): a finished one-shot job reads the app as stopped.
        self.assertEqual(self.up(['stopped'], containers_up=True), [('links',)])

    def test_a_new_mac_is_marked_done_only_after_messenger_is_up(self):
        with tempfile.TemporaryDirectory() as td:
            box = Box(td)
            self.assertEqual(box.run()['state'], 'done')
            self.assertEqual(box.ups, [1])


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


class FreshMacAfterTheSetupMove(unittest.TestCase):
    """8 Dec, Try Wizard 0.8.71 / WizardOS 0.3.707 -> 0.3.711: a fresh Mac had no Messenger. Since try-wizard#369/#374/
    #376 setup runs on WizardOS's setup page after a first-setup WizardOS update, so the owner can finish setup before
    fetch-messenger first decides; the old rule (setup.json done = an existing Mac) then skipped it for good."""
    def test_fresh_disk_early_handoff_first_setup_update_then_setup_done(self):
        with tempfile.TemporaryDirectory() as td:
            factory = time.time() - 3600
            # Fresh disk: unit from the factory; the Mac window hands over name and brain (done: false).
            box = Box(td, unit_at=factory, setup={'name': 'Bob', 'verified': False, 'done': False}, fail=10 ** 6)
            box.fail = 0
            # First-setup WizardOS update + `wam setup-page` happen; fetch-messenger's first runs are cut short (App
            # Manager swapped under it) before it decides, and the owner finishes setup on WizardOS's page meanwhile.
            box.setup({'name': 'Bob', 'verified': True, 'done': True, 'finishedAt': time.time() - 60})
            self.assertEqual(box.run()['state'], 'done')
            self.assertEqual(box.calls, ['humanitylabs-org/wizard-messenger'])
            self.assertTrue(box.status()['new_box'])

    def test_a_skipped_fresh_mac_is_decided_again(self):
        # The Mac Miguel set up tonight: messenger.json 'skipped' by the old rule, setup finished after the unit came.
        with tempfile.TemporaryDirectory() as td:
            box = Box(td, unit_at=time.time() - 7200, setup={'done': True, 'finishedAt': time.time() - 1200})
            (Path(td) / 'messenger.json').write_text(json.dumps(
                {'app': 'messenger', 'new_box': False, 'decided': int(time.time() - 1100), 'state': 'skipped'}))
            doc = box.run()
            self.assertEqual(doc['state'], 'done')
            self.assertEqual(box.status()['was'], 'skipped')
            self.assertEqual(box.calls, ['humanitylabs-org/wizard-messenger'])

    def test_an_existing_mac_updated_after_its_setup_still_gets_nothing(self):
        # Set up in November, the unit arrived with a guest update today: not a new Wizard, skipped and stays so.
        with tempfile.TemporaryDirectory() as td:
            box = Box(td, unit_at=time.time() - 600, setup={'done': True, 'finishedAt': time.time() - 30 * 86400})
            self.assertEqual(box.run()['state'], 'skipped')
            self.assertEqual(box.run()['state'], 'skipped')
            self.assertEqual(box.calls, [])
            # An old 'skipped' (no rule) on such a Mac is kept, not decided again.
            (Path(td) / 'messenger.json').write_text(json.dumps({'state': 'skipped', 'new_box': False}))
            self.assertEqual(box.run()['state'], 'skipped')
            self.assertEqual(box.calls, [])

    def test_setup_done_on_this_boot_before_the_first_run(self):
        with tempfile.TemporaryDirectory() as td:
            box = Box(td, unit_at=time.time() - 300, setup={'done': True, 'finishedAt': time.time() - 5})
            self.assertEqual(box.run()['state'], 'done')

    def test_path_unit_starts_it_again_when_setup_changes(self):
        unit = (ROOT / 'overlay/etc/systemd/system/wizard-messenger.path').read_text()
        self.assertIn('PathChanged=/var/lib/wizard/setup.json', unit)
        self.assertIn('Unit=wizard-messenger.service', unit)
        self.assertIn("'etc/systemd/system/wizard-messenger.path'", (ROOT / 'build-code-payload.py').read_text())
        self.assertIn("run(['systemctl', 'enable', 'wizard-messenger.path']", (ROOT / 'code-update.py').read_text())
        self.assertIn('wizard-messenger wizard-messenger.path ', (ROOT / 'build-image.sh').read_text())


class PhoneBannerDoor(unittest.TestCase):
    """wizard-ux phone-banner.js on a fresh Mac: the window's door relays the setup page's phone status and start."""
    def test_window_door_relays_setup_phone_as_loopback_caller(self):
        conf = (ROOT / 'overlay/opt/wizard/local-proxy.conf').read_text()
        window = conf[conf.index('listen unix:/run/wizard-local-proxy/window.sock;'):conf.index('listen 127.0.0.1:8924;')]
        self.assertIn('location = /wizard/mac-setup/phone {', window)
        self.assertIn('proxy_pass http://127.0.0.1:8930/api/phone;', window)
        self.assertIn('location = /wizard/mac-setup/phone/start {', window)
        self.assertIn('proxy_pass http://127.0.0.1:8930/api/phone/start;', window)
        self.assertIn('proxy_set_header Origin http://127.0.0.1:8930;', window)
        self.assertIn('proxy_set_header X-Forwarded-For "";', window)
        # Never on the guest-loopback listener any VM program can reach.
        self.assertEqual(conf.count('/wizard/mac-setup/phone'), 2 + conf[:conf.index('location = /wizard/mac-setup')].count('/wizard/mac-setup/phone'))
        self.assertIn('opt/wizard/local-proxy.conf', (ROOT / 'code-update.py').read_text())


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


C1, C2, C3 = 'a' * 40, 'b' * 40, 'e' * 40
CACHED = [{'id': 'connected-accounts', 'repo': 'humanitylabs-org/connected-accounts', 'commit': C1, 'images': [],
           'source': 'store'},
          {'id': 'notifications', 'repo': 'humanitylabs-org/notifications', 'commit': C2, 'images': [],
           'source': 'release'},
          {'id': 'messenger', 'repo': 'humanitylabs-org/wizard-messenger', 'commit': C3, 'images': [],
           'source': 'store'}]


class MessengerInstallsTheReleaseOnTheDisk(unittest.TestCase):
    """try-wizard#388: setup installs exactly the Messenger (and dependency) releases whose images the disk carries,
    never the App Store's newer one, which would download about 0.3 GB right after setup."""
    def run_box(self, td, cached=CACHED, have=(), exact_fails=0, wrapper=None):
        Path(td, 'messenger-images.json').write_text(json.dumps({'apps': cached, 'images': []}))
        box = types.SimpleNamespace(have=set(have), exact=[], store=[], fails=exact_fails, envs=[])
        def exact(c, app):
            box.envs.append(os.environ.get('WIZARD_RELEASE_PINS'))
            if box.fails:
                box.fails -= 1
                raise ValueError('GitHub did not answer')
            box.exact.append((app['id'], app['commit'])); box.have.add(app['id'])
        def store(ref):
            box.store.append(ref); box.have.add('messenger' if '/' in ref else ref)
        wam_file = Path(td, 'wam'); wam_file.write_text(wrapper or '#!/usr/bin/env bash\n')
        env = {k: v for k, v in os.environ.items() if k != 'WIZARD_RELEASE_PINS'}
        with patch.dict(os.environ, env, clear=True), \
                patch.object(apps, 'MESSENGER_IMAGES', Path(td) / 'messenger-images.json'), \
                patch.object(apps, 'WAM', wam_file), \
                patch.object(apps, 'install_exact', side_effect=exact), \
                patch.object(apps, 'wam_install', side_effect=store), \
                patch.object(apps, 'installed', side_effect=lambda c: set(box.have)), patch.object(apps, 'say'):
            used = []
            for tries in range(5):
                try:
                    used.append(apps.install_messenger(object(), tries)); break
                except ValueError:
                    continue
        return box, used

    def test_installs_the_cached_releases_dependencies_first(self):
        with tempfile.TemporaryDirectory() as td:
            box, used = self.run_box(td)
            self.assertEqual(used, ['cached'])
            self.assertEqual(box.exact, [('connected-accounts', C1), ('messenger', C3)])
            # An app the WizardOS release pins installs as the release says; never the Store's Messenger.
            self.assertEqual(box.store, ['notifications'])

    def test_apps_already_installed_are_left_alone(self):
        with tempfile.TemporaryDirectory() as td:
            box, _ = self.run_box(td, have={'connected-accounts', 'notifications'})
            self.assertEqual(box.exact, [('messenger', C3)])
            self.assertEqual(box.store, [])

    def test_sees_the_release_pins_the_wam_wrapper_exports(self):
        with tempfile.TemporaryDirectory() as td:
            wrapper = ('#!/usr/bin/env bash\nexport WIZARD_RELEASE_PINS="${WIZARD_RELEASE_PINS-/home/wizard/.wizard-os/'
                       'release-pins.json}"\ncd "/x" && exec "/x/py" -m wam "$@"\n')
            box, _ = self.run_box(td, wrapper=wrapper)
            self.assertEqual(set(box.envs), {'/home/wizard/.wizard-os/release-pins.json'})

    def test_falls_back_to_the_stores_release_after_three_failed_rounds(self):
        with tempfile.TemporaryDirectory() as td:
            box, used = self.run_box(td, exact_fails=99)
            self.assertEqual(used, ['store'])
            self.assertEqual(box.store, ['humanitylabs-org/wizard-messenger'])

    def test_a_disk_without_a_usable_record_installs_the_stores_release(self):
        bad = [dict(CACHED[2], commit='main')]
        other = [dict(CACHED[0])]   # no Messenger last
        for cached in ([], bad, other):
            with tempfile.TemporaryDirectory() as td:
                box, used = self.run_box(td, cached=cached)
                self.assertEqual((used, box.exact, box.store), (['store'], [], ['humanitylabs-org/wizard-messenger']))

    def test_fetch_messenger_records_which_release_it_installed(self):
        with tempfile.TemporaryDirectory() as td:
            box = Box(td)
            Path(td, 'messenger-images.json').write_text(json.dumps({'apps': CACHED[2:], 'images': []}))
            def exact(c, app):
                box.calls.append((app['id'], app['commit'])); box.have.add(app['id'])
            with patch.object(apps, 'install_exact', side_effect=exact), patch.object(apps, 'wam_env'):
                doc = box.run()
            self.assertEqual((doc['state'], doc['release']), ('done', 'cached'))
            self.assertEqual(box.calls, [('messenger', C3)])

    def test_the_exact_install_is_the_stores_standard_selection(self):
        seen = []
        sel = types.SimpleNamespace(execute=lambda c, app_id, s: seen.append((app_id, s)))
        with patch.dict(sys.modules, {'wam': wam, 'wam.store_selection': sel}), \
                patch.object(wam, 'store_selection', sel, create=True):
            apps.install_exact('C', CACHED[2])
        self.assertEqual(seen, [('messenger', {
            'source': 'standard', 'repo': 'humanitylabs-org/wizard-messenger', 'commit': C3, 'operation': 'install',
            'entry': {'id': 'messenger', 'repo': 'humanitylabs-org/wizard-messenger', 'commit': C3}})])


def compose(*services):
    """A compose recipe; each service is (name, image) or (name, image, is_main)."""
    out = {'services': {}}
    for name, image, *main in services:
        out['services'][name] = {'image': image, **({'x-runtipi': {'is_main': True}} if main else {})}
    return json.dumps(out).encode()   # JSON is YAML


MSG = 'ghcr.io/humanitylabs-org/wizard-messenger:sha-1@sha256:aa'
# What the App Store and the WizardOS release say (shapes of the real index records and release pins).
INDEX = {
    'humanitylabs-org/wizard-messenger': {'id': 'messenger', 'uses': ['contacts', 'tinfoil-api-key', 'notifications']},
    'contacts': {'id': 'contacts', 'repo': 'humanitylabs-org/contacts', 'uses': ['wizard-calendar']},
    'wizard-calendar': {'id': 'wizard-calendar', 'repo': 'humanitylabs-org/wizard-calendar',
                        'uses': ['connected-accounts']},
    'humanitylabs-org/wizard-calendar': {'id': 'wizard-calendar', 'uses': ['connected-accounts']},
    'notifications': {'id': 'notifications', 'repo': 'humanitylabs-org/notifications', 'uses': []},
}
RECIPES = {
    'humanitylabs-org/wizard-messenger': compose(('messenger', '${MESSENGER_IMAGE:-%s}' % MSG),
                                                 ('unified-init', '${MESSENGER_IMAGE:-%s}' % MSG),
                                                 ('postgres', 'postgres:17-alpine@sha256:bb'),
                                                 ('matrix', 'ghcr.io/element-hq/synapse:v1.166.0@sha256:cc')),
    'humanitylabs-org/contacts': compose(('contacts', 'ghcr.io/humanitylabs-org/contacts:1@sha256:dd')),
    'humanitylabs-org/wizard-calendar': compose(('calendar', 'ghcr.io/humanitylabs-org/wizard-calendar:old', True),
                                                ('radicale', 'tomsquest/docker-radicale:3@sha256:ee')),
    'humanitylabs-org/notifications': compose(('notifications', 'ghcr.io/humanitylabs-org/notifications:1')),
}


class Docker:
    """Stand-in for the build VM's Docker: `image inspect` and `pull` on a set of local images."""
    def __init__(self, have=(), fail=None):
        self.have, self.fail, self.calls = set(have), dict(fail or {}), []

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
    """try-wizard#340: the disk carries the images of Messenger and of the apps its install pulls in; none of those
    apps is installed (their keys are made on each Mac)."""
    def run_cache(self, td, docker, installed=('hermes-agent', 'wizard-files'), providers=None):
        fetched = []
        def resolve(base, ref):
            rec = dict(INDEX[ref])
            rec.setdefault('repo', ref)
            return {**rec, 'install': {'commit': 'c' * 40}, 'manifest': {'runtime': {'compose': 'runtipi/docker-compose.yml'}}}
        index = types.SimpleNamespace(resolve=resolve)
        selection = types.SimpleNamespace(resolve=lambda c, app, body: {**body})
        # The WizardOS release pins Calendar (commit and image), as release-pins.json does for its default apps.
        pins = types.SimpleNamespace(resolve=lambda ref: {
            'id': 'wizard-calendar', 'repo': 'humanitylabs-org/wizard-calendar', 'commit': 'p' * 40,
            'image': 'ghcr.io/humanitylabs-org/wizard-calendar:pinned@sha256:ff'} if ref == 'wizard-calendar' else None)
        slots = types.SimpleNamespace(
            load_defaults=lambda: {'notifications': {'app': 'notifications'}, 'agent': {'app': 'hermes-agent'}},
            providers=lambda reg: dict(providers or {}))
        rt = object()
        mods = {'wam': wam, 'wam.cli': cli, 'wam.index': index, 'wam.store_selection': selection,
                'wam.release_pins': pins, 'wam.slots': slots}
        c = types.SimpleNamespace(index='https://apps.example', runtipi=lambda: rt)
        # 'tinfoil-api-key' is a capability (provided by apps the owner picks): never installed as a dependency.
        caps = lambda c, name: ['wizard-tinfoil'] if name == 'tinfoil-api-key' else None
        def fetch(url):
            fetched.append(url)
            repo = url.split('githubusercontent.com/')[1].rsplit('/', 3)[0]
            return RECIPES[repo]
        with patch.dict(sys.modules, mods), patch.object(wam, 'index', index, create=True), \
                patch.object(wam, 'store_selection', selection, create=True), \
                patch.object(wam, 'release_pins', pins, create=True), patch.object(wam, 'slots', slots, create=True), \
                patch.object(cli, 'installed_ids', lambda r: list(installed), create=True), \
                patch.object(cli, 'write_registry', lambda c, r: {}, create=True), \
                patch.object(cli, 'capability_providers', caps, create=True), \
                patch.object(apps, 'MESSENGER_IMAGES', Path(td) / 'messenger-images.json'), \
                patch.object(apps, 'docker', docker), patch.object(apps.time, 'sleep'), patch.object(apps, 'say'):
            return apps.cache_messenger_images(c, fetch=fetch), fetched

    def test_caches_messenger_and_the_apps_its_install_pulls_in(self):
        with tempfile.TemporaryDirectory() as td:
            docker = Docker(have={'postgres:17-alpine@sha256:bb'})
            doc, fetched = self.run_cache(td, docker)
            # Dependencies first, as `wam install` installs them; the capability is skipped.
            self.assertEqual([a['id'] for a in doc['apps']], ['wizard-calendar', 'contacts', 'notifications', 'messenger'])
            # A release pin's commit and image win over the index (what the App Manager installs).
            self.assertIn('https://raw.githubusercontent.com/humanitylabs-org/wizard-calendar/' + 'p' * 40
                          + '/runtipi/docker-compose.yml', fetched)
            want = {MSG, 'postgres:17-alpine@sha256:bb', 'ghcr.io/element-hq/synapse:v1.166.0@sha256:cc',
                    'ghcr.io/humanitylabs-org/contacts:1@sha256:dd', 'ghcr.io/humanitylabs-org/wizard-calendar:pinned@sha256:ff',
                    'tomsquest/docker-radicale:3@sha256:ee', 'ghcr.io/humanitylabs-org/notifications:1'}
            self.assertEqual(set(doc['images']), want)   # Docker Hub names too, ${VAR:-default} resolved, each once
            self.assertEqual(len(doc['images']), len(want))
            self.assertEqual(docker.have, want)
            pulls = [a[-1] for a in docker.calls if a[0] == 'pull']
            self.assertEqual(sorted(pulls), sorted(want - {'postgres:17-alpine@sha256:bb'}))
            saved = json.loads((Path(td) / 'messenger-images.json').read_text())
            self.assertEqual(saved['images'], doc['images'])
            # Never an install: no wam, no compose, no container (keys stay per Mac).
            self.assertFalse([a for a in docker.calls if a[0] not in ('pull', 'image')])

    def test_apps_already_on_the_disk_or_spots_already_filled_are_not_cached(self):
        with tempfile.TemporaryDirectory() as td:
            doc, _ = self.run_cache(td, Docker(), installed=('contacts',), providers={'notifications': ['other-app']})
            self.assertEqual([a['id'] for a in doc['apps']], ['messenger'])

    def test_retries_a_failed_pull_then_fails_the_build(self):
        with tempfile.TemporaryDirectory() as td:
            flaky = 'ghcr.io/element-hq/synapse:v1.166.0@sha256:cc'
            doc, _ = self.run_cache(td, Docker(fail={flaky: 1}))   # one failed pull, then it works
            self.assertIn(flaky, doc['images'])
            with self.assertRaisesRegex(SystemExit, 'could not be pulled into the disk'):
                self.run_cache(td, Docker(fail={flaky: 99}))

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
        self.assertLess(body.index('prune_keeping(keep)'), body.index('cache_messenger_images(c)'))

    def test_the_prune_keeps_the_cached_images_the_factory_caches_again(self):
        # An incremental disk starts with them: pruning and pulling them again cost 5 minutes.
        calls = []
        def docker(*a, **kw):
            calls.append(a)
            out = 'c-' + a[-1] if a[0] == 'create' else 'Total reclaimed space: 0B'
            return types.SimpleNamespace(returncode=0, stdout=out, stderr='')
        have = lambda i: i != 'gone:1'
        with patch.object(apps, 'docker', docker), patch.object(apps, 'have_image', have), patch.object(apps, 'say'):
            apps.prune_keeping(['a:1', 'gone:1', 'b:2'])
        self.assertEqual(calls[0][:3], ('create', '--entrypoint', '/wizard-factory-hold'))
        names = [c[0] for c in calls]
        self.assertEqual(names, ['create', 'create', 'image', 'rm'])
        self.assertEqual(calls[2], ('image', 'prune', '-af'))
        self.assertEqual(calls[3], ('rm', '-f', 'c-a:1', 'c-b:2'))


class FactoryAndImage(unittest.TestCase):
    def test_factory_never_ships_messenger_in_the_disk(self):
        text = (ROOT / 'overlay/opt/wizard/bin/wizard-apps').read_text()
        self.assertEqual(apps.PER_MAC, ['messenger'])
        self.assertIn('for app in PER_MAC:', text)
        self.assertIn('+ PER_MAC:', text)   # its data (keys) is removed too

    def test_factory_puts_the_importer_on_the_disk_before_its_prune(self):
        text = (ROOT / 'overlay/opt/wizard/bin/wizard-apps').read_text()
        body = text[text.index('def factory('):text.index('def engine_container(')]
        self.assertEqual(apps.ON_DISK, ['importer'])
        self.assertLess(body.index('for app in ON_DISK:'), body.index('prune_keeping(keep)'))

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
        self.assertRegex((ROOT / 'build-image.sh').read_text(), r'wizard-provision wizard-messenger wizard-messenger.path wizard-voice ')

    def test_guest_update_carries_and_enables_the_unit(self):
        self.assertIn("'etc/systemd/system/wizard-messenger.service'", (ROOT / 'build-code-payload.py').read_text())
        code = (ROOT / 'code-update.py').read_text()
        self.assertIn("MESSENGER = 'etc/systemd/system/wizard-messenger.service'", code)
        self.assertIn("run(['systemctl', 'enable', 'wizard-messenger.service']", code)
        self.assertNotIn("'start', 'wizard-messenger", code)


if __name__ == '__main__':
    unittest.main()
