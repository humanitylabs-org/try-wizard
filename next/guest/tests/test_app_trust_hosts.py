"""Apps installed before the Tailscale sign-in trust the Wizard's tailnet name after it (try-wizard#325).

`wizard-apps trust-hosts` runs the App Manager's own rules (keep_trusted_hosts, backfill_owner_login) for every
installed app and restarts only an app whose running copy (Runtipi's app-data app.env) lacks what its user-config now
names. The App Manager is a test double that writes user-config the way the real one does; the env files, the units,
the guest update and the image build are real files.
"""
import importlib.machinery
import importlib.util
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
cli = types.ModuleType('wam.cli')
cli.STORE = 'wizardapps'
runtipi = types.ModuleType('wam.runtipi')


def read_env(path):
    out = {}
    for line in Path(path).read_text().splitlines():
        if '=' in line and not line.lstrip().startswith('#'):
            k, v = line.split('=', 1)
            out[k.strip()] = v.strip()
    return out


runtipi.read_env = read_env
wam = types.ModuleType('wam'); wam.cli = cli; wam.runtipi = runtipi
MODS = {'wam': wam, 'wam.cli': cli, 'wam.runtipi': runtipi}
with patch.dict(sys.modules, MODS):
    loader = importlib.machinery.SourceFileLoader('wizard_apps_trust_test', str(ROOT / 'overlay/opt/wizard/bin/wizard-apps'))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    apps = importlib.util.module_from_spec(spec); loader.exec_module(apps)

HOST = 'box.tail1.ts.net'
SIGNED_IN = {'WIZARD_TRUSTED_HOSTS': f'{HOST}:8796,{HOST}', 'WIZARD_TRUSTED_ORIGINS': f'https://{HOST}:8796'}


def write_env(path, values):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(''.join(f'{k}={v}\n' for k, v in values.items()))


class Box:
    """A Mac guest's Runtipi: recipes, user-config and app-data env per app, the running containers' env, and a Runtipi
    that restarts apps the way the real one does (the new container gets the app-data env plus user-config; the
    app-data app.env itself never shows the user-config values)."""

    def __init__(self, td, apps_env, signed_in=True, owner='miguel@example.com', stopped=()):
        self.root = Path(td); self.signed_in = signed_in; self.owner = owner
        self.recipes = {a: ('WIZARD_TRUSTED_HOSTS' in env) for a, env in apps_env.items()}
        self.restarted = []
        self.containers = {a: dict(env) for a, env in apps_env.items() if a not in stopped}
        for app_id, env in apps_env.items():
            write_env(self.live(app_id), env)
            recipe = self.root / 'apps' / cli.STORE / app_id / 'docker-compose.yml'
            recipe.parent.mkdir(parents=True, exist_ok=True)
            recipe.write_text('    environment:\n' + ''.join(f'      {k}: ${{{k}:-}}\n' for k in env if k != 'APP_PORT'))

    def live(self, app_id):
        return self.root / 'app-data' / cli.STORE / app_id / 'app.env'

    def user(self, app_id):
        return self.root / 'user-config' / cli.STORE / app_id / 'app.env'

    def env(self, path):
        return read_env(path) if path.is_file() else {}

    # The App Manager's rules (wam/cli.py), reduced to what they write: derived hosts are added, never dropped.
    def keep_trusted_hosts(self, c, app_id):
        if not self.recipes[app_id] or not self.signed_in:
            return {}
        user, live = self.env(self.user(app_id)), self.env(self.live(app_id))
        out = {}
        for k, derived in SIGNED_IN.items():
            merged = []
            for v in derived.split(',') + (user[k] if k in user else live.get(k, '')).split(','):
                if v and v not in merged:
                    merged.append(v)
            if ','.join(merged) != user.get(k, ''):
                out[k] = ','.join(merged)
        if out:
            write_env(self.user(app_id), {**user, **out})
        return out

    def backfill_owner_login(self, c, app_id):
        user = self.env(self.user(app_id))
        if not self.recipes[app_id] or not self.signed_in or user.get('WIZARD_OWNER_LOGINS'):
            return False
        write_env(self.user(app_id), {**user, 'WIZARD_OWNER_LOGINS': self.owner})
        return True

    def write_user_env(self, root, app_id, values):
        write_env(self.user(app_id), {**self.env(self.user(app_id)), **values})
        return self.user(app_id)

    def recreate_apps(self, c, rt, ids):
        for app_id in ids:
            if app_id not in self.containers:
                continue
            self.restarted.append(app_id)
            self.containers[app_id] = {**self.env(self.live(app_id)), **self.env(self.user(app_id))}
        return {a: 'recreated' for a in ids}

    def run(self, **gone):
        config = types.SimpleNamespace(runtipi_root=self.root, runtipi=lambda: 'rt')
        rules = {'keep_trusted_hosts': self.keep_trusted_hosts, 'backfill_owner_login': self.backfill_owner_login,
                 'recreate_apps': self.recreate_apps, 'write_user_env': self.write_user_env}
        for name in gone:
            rules.pop(name)
        with patch.dict(sys.modules, MODS), patch.object(cli, 'Config', return_value=config, create=True), \
                patch.object(cli, 'installed_ids', lambda rt: sorted(self.recipes), create=True), \
                patch.object(apps, 'running_env', lambda a: [self.containers[a]] if a in self.containers else []), \
                patch.multiple(cli, create=True, **rules):
            # The double module has none of the rules of its own: one left out is one the App Manager lacks.
            return apps.trust_hosts()


# Calendar from the Store before the sign-in: Runtipi wrote its env with the recipe's empty allow-list.
CALENDAR = {'APP_PORT': '8805', 'WIZARD_TRUSTED_HOSTS': '', 'WIZARD_TRUSTED_ORIGINS': '', 'WIZARD_OWNER_LOGINS': ''}
HERMES = {'APP_PORT': '9119'}


class TrustAfterSignIn(unittest.TestCase):
    def test_an_app_installed_before_the_sign_in_trusts_the_tailnet_name_and_is_restarted_once(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'wizard-calendar': CALENDAR, 'files': dict(CALENDAR, APP_PORT='8794'), 'hermes-agent': HERMES})
            self.assertEqual(box.run(), ['files', 'wizard-calendar'])
            live = box.containers['wizard-calendar']
            self.assertEqual(live['WIZARD_TRUSTED_HOSTS'].split(','), [f'{HOST}:8796', HOST, '127.0.0.1:8805'])
            self.assertEqual(live['WIZARD_TRUSTED_ORIGINS'], f'https://{HOST}:8796,http://127.0.0.1:8805')
            self.assertEqual(live['WIZARD_OWNER_LOGINS'], 'miguel@example.com')
            # The second run (the restart rewrote apps.json, or the next boot) changes nothing and restarts nothing.
            self.assertEqual(box.run(), [])
            self.assertEqual(box.restarted, ['files', 'wizard-calendar'])

    def test_before_the_sign_in_only_the_apps_own_loopback_address_is_added(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'wizard-calendar': CALENDAR, 'hermes-agent': HERMES}, signed_in=False)
            self.assertEqual(box.run(), ['wizard-calendar'])
            self.assertEqual(read_env(box.user('wizard-calendar')),
                             {'WIZARD_TRUSTED_HOSTS': '127.0.0.1:8805', 'WIZARD_TRUSTED_ORIGINS': 'http://127.0.0.1:8805'})
            self.assertFalse(box.user('hermes-agent').exists())   # no host allow-list in its recipe
            self.assertEqual(box.run(), [])
            self.assertEqual(box.restarted, ['wizard-calendar'])

    def test_an_app_that_already_trusts_the_name_is_left_running(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            installed_after = dict(CALENDAR, WIZARD_OWNER_LOGINS='miguel@example.com',
                                   WIZARD_TRUSTED_HOSTS=f'{HOST}:8796,{HOST},127.0.0.1:8805',
                                   WIZARD_TRUSTED_ORIGINS=f'https://{HOST}:8796,http://127.0.0.1:8805')
            box = Box(td, {'wizard-calendar': installed_after})
            write_env(box.user('wizard-calendar'), installed_after)
            self.assertEqual(box.run(), [])
            self.assertEqual(box.restarted, [])

    def test_a_written_host_the_app_does_not_run_with_yet_is_restarted_on_the_next_run(self):
        # A restart that failed (or an app that was stopped) last time: user-config has the hosts, the app doesn't.
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'wizard-calendar': CALENDAR})
            write_env(box.user('wizard-calendar'), dict(SIGNED_IN, WIZARD_OWNER_LOGINS='miguel@example.com'))
            self.assertEqual(box.run(), ['wizard-calendar'])

    def test_hosts_the_owner_added_are_kept(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'wizard-calendar': CALENDAR})
            write_env(box.user('wizard-calendar'), {'WIZARD_TRUSTED_HOSTS': 'cal.example.org'})
            box.run()
            hosts = box.containers['wizard-calendar']['WIZARD_TRUSTED_HOSTS'].split(',')
            self.assertIn('cal.example.org', hosts)
            self.assertEqual(hosts[0], f'{HOST}:8796')

    def test_a_stopped_app_gets_the_hosts_for_its_next_start_and_is_not_started(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'wizard-calendar': CALENDAR}, stopped=('wizard-calendar',))
            self.assertEqual(box.run(), [])
            self.assertIn(f'{HOST}:8796', read_env(box.user('wizard-calendar'))['WIZARD_TRUSTED_HOSTS'])
            self.assertEqual(box.restarted, [])

    def test_running_env_reads_each_container_of_the_apps_compose_project(self):
        calls = []

        def docker(*args, check=False):
            calls.append(args)
            out = 'c1\nc2\n' if args[0] == 'ps' else '["PORT=8799","WIZARD_TRUSTED_HOSTS=a,b"]' if args[-1] == 'c1' else 'null'
            return types.SimpleNamespace(returncode=0, stdout=out)
        with patch.object(apps, 'docker', docker):
            self.assertEqual(apps.running_env('wizard-calendar'), [{'PORT': '8799', 'WIZARD_TRUSTED_HOSTS': 'a,b'}, {}])
        self.assertIn('label=com.docker.compose.project=wizard-calendar_wizardapps', calls[0])

    def test_one_broken_app_never_stops_the_others(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'broken': CALENDAR, 'wizard-calendar': CALENDAR})
            real = box.keep_trusted_hosts
            box.keep_trusted_hosts = lambda c, a: (_ for _ in ()).throw(ValueError('bad recipe')) if a == 'broken' else real(c, a)
            self.assertEqual(box.run(), ['wizard-calendar'])

    def test_an_app_manager_without_the_rules_changes_nothing(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'wizard-calendar': CALENDAR})
            self.assertEqual(box.run(keep_trusted_hosts=True), [])
            self.assertEqual(box.restarted, [])


# An app the agent built (wam builder recipe) and previewed on a Mac before the Tailscale sign-in (try-wizard#409).
BUILT = {'APP_PORT': '8805', 'WIZARD_TRUSTED_HOSTS': '', 'WIZARD_TRUSTED_ORIGINS': ''}


class TrustOwnAddressBeforeSignIn(unittest.TestCase):
    """Before the sign-in the Mac window reaches an app as `Host: 127.0.0.1:<port>` (wizard-local-routes
    app_location). An app that was never told to trust that answered `{"error": "Unknown host."}`."""

    def test_an_agent_built_app_trusts_its_own_loopback_address_and_is_restarted_once(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'galactic-calculator': BUILT}, signed_in=False)
            self.assertEqual(box.run(), ['galactic-calculator'])
            live = box.containers['galactic-calculator']
            self.assertEqual(live['WIZARD_TRUSTED_HOSTS'], '127.0.0.1:8805')
            self.assertEqual(live['WIZARD_TRUSTED_ORIGINS'], 'http://127.0.0.1:8805')
            # The second run (the restart rewrote apps.json, or the next boot) changes nothing and restarts nothing.
            before = box.user('galactic-calculator').read_text()
            self.assertEqual(box.run(), [])
            self.assertEqual(box.user('galactic-calculator').read_text(), before)
            self.assertEqual(box.restarted, ['galactic-calculator'])

    def test_an_owner_set_list_is_kept_and_extended(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'galactic-calculator': BUILT}, signed_in=False)
            write_env(box.user('galactic-calculator'), {'WIZARD_TRUSTED_HOSTS': 'calc.example.org',
                                                        'WIZARD_TRUSTED_ORIGINS': 'https://calc.example.org'})
            box.run()
            env = read_env(box.user('galactic-calculator'))
            self.assertEqual(env['WIZARD_TRUSTED_HOSTS'], 'calc.example.org,127.0.0.1:8805')
            self.assertEqual(env['WIZARD_TRUSTED_ORIGINS'], 'https://calc.example.org,http://127.0.0.1:8805')

    def test_after_the_sign_in_the_tailnet_name_comes_first_and_the_loopback_address_stays(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'galactic-calculator': BUILT}, signed_in=False)
            box.run()
            box.signed_in = True
            self.assertEqual(box.run(), ['galactic-calculator'])
            live = box.containers['galactic-calculator']
            self.assertEqual(live['WIZARD_TRUSTED_HOSTS'].split(','), [f'{HOST}:8796', HOST, '127.0.0.1:8805'])
            self.assertEqual(live['WIZARD_TRUSTED_ORIGINS'].split(','), [f'https://{HOST}:8796', 'http://127.0.0.1:8805'])
            self.assertEqual(box.run(), [])

    def test_an_app_without_a_port_or_a_host_list_is_left_alone(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'no-port': {'WIZARD_TRUSTED_HOSTS': ''}, 'hermes-agent': HERMES}, signed_in=False)
            self.assertEqual(box.run(), [])
            self.assertFalse(box.user('no-port').exists())
            self.assertFalse(box.user('hermes-agent').exists())

    def test_an_app_manager_without_write_user_env_still_runs_the_other_rules(self):
        with tempfile.TemporaryDirectory() as td, patch('sys.stdout'):
            box = Box(td, {'wizard-calendar': CALENDAR})
            self.assertEqual(box.run(write_user_env=True), ['wizard-calendar'])
            self.assertNotIn('127.0.0.1:8805', box.containers['wizard-calendar']['WIZARD_TRUSTED_HOSTS'])


class UnitsUpdateAndImage(unittest.TestCase):
    def test_service_runs_the_command_as_wizard_at_boot_and_retries(self):
        unit = (ROOT / 'overlay/etc/systemd/system/wizard-app-trust.service').read_text()
        for line in ('ConditionKernelCommandLine=!wizard.provision=1', 'ConditionPathExists=/var/lib/wizard/provisioned',
                     'User=wizard', 'ExecStart=/opt/wizard/bin/wizard-apps trust-hosts', 'Type=oneshot',
                     'StartLimitIntervalSec=0', 'Restart=on-failure', 'WantedBy=multi-user.target'):
            self.assertIn(line, unit)

    def test_path_unit_follows_every_app_manager_publish(self):
        unit = (ROOT / 'overlay/etc/systemd/system/wizard-app-trust.path').read_text()
        self.assertIn('PathChanged=/home/wizard/.wizard-os/links.json', unit)
        self.assertIn('PathChanged=/home/wizard/.wizard-os/apps.json', unit)
        self.assertIn('Unit=wizard-app-trust.service', unit)
        self.assertIn('WantedBy=paths.target', unit)

    def test_guest_update_carries_and_enables_both_units_and_the_image_enables_them(self):
        payload = (ROOT / 'build-code-payload.py').read_text()
        for unit in ('wizard-app-trust.service', 'wizard-app-trust.path'):
            self.assertIn(f"'etc/systemd/system/{unit}'", payload)
            self.assertIn(f' {unit}', (ROOT / 'build-image.sh').read_text())
        self.assertIn("'opt/wizard/bin/wizard-apps'", payload)
        self.assertIn("APP_TRUST = ('etc/systemd/system/wizard-app-trust.service', 'etc/systemd/system/wizard-app-trust.path')",
                      (ROOT / 'code-update.py').read_text())


if __name__ == '__main__':
    unittest.main()
