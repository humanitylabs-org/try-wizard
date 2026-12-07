"""try-wizard#266: the Mac disk is built from today's WizardOS (os.sh on today's App Manager, which has no
`wam.fresh_agent`). The factory must run on it, keep every app the release installed except voice, and first-launch
voice must report ready from the release's own Transcriber instead of waiting forever for a Mac Hermes image.
try-wizard#339: voice (the Transcriber: speaches image + Whisper model, ~2.7 GB of the disk) is left out of the disk;
first-launch fetch-voice installs it again.
Run: python3 -m unittest discover -s next/tests -p 'test_today_stack_factory.py'
No Docker/VM needed: the real wizard-apps script runs with its App Manager and Docker calls replaced.
"""
import importlib.machinery
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).parents[1] / 'guest/overlay/opt/wizard/bin/wizard-apps'


def load(events, installed=('hermes-agent', 'wizard-agent-service', 'transcriber', 'browser'), root=None):
    rt = types.SimpleNamespace(req=lambda *a, **kw: events.append(('req',) + a[:2]),
                               wait_status=lambda *a, **kw: 'running')
    cfg = types.SimpleNamespace(runtipi_root=root or Path('/nonexistent'), runtipi=lambda: rt)
    cli = types.SimpleNamespace(
        Config=lambda: cfg, STORE='wizardapps', installed_ids=lambda _: list(installed),
        uninstall=lambda c, app, force=False: events.append(('uninstall', app)) or {},
        install=lambda c, app, *a, **kw: events.append(('install', app)),
        write_registry=lambda *a: events.append('registry'),
        relink_fresh_agent=lambda c, r: events.append('relink') or {'linked': True})
    wam = types.ModuleType('wam')   # today's App Manager: no fresh_agent module
    wam.cli = cli
    wam.builder_bundle = types.SimpleNamespace(main=lambda args: events.append('builder') or 0)
    loader = importlib.machinery.SourceFileLoader('today_factory_under_test', str(SCRIPT))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, {'wam': wam}), patch.object(sys, 'path', list(sys.path)):
        loader.exec_module(mod)
    mod.wam = wam
    return mod


class TodayStackFactory(unittest.TestCase):
    def test_factory_runs_without_fresh_agent_and_keeps_release_apps_but_voice(self):
        events = []
        mod = load(events)
        self.assertTrue(mod.stock_stack())
        docker = lambda *a, **kw: events.append(('docker',) + a) or types.SimpleNamespace(returncode=0, stdout='', stderr='')
        cache = lambda c: events.append('cache-messenger') or {}
        with patch.dict(sys.modules, {'wam': mod.wam}), patch.object(mod, 'docker', docker), \
             patch.object(mod, 'cache_messenger_images', cache), \
             patch.object(mod.subprocess, 'run') as run, patch.object(mod, 'say'):
            mod.factory(None)
        # Only voice leaves the disk (it comes back after first launch); Browser and the rest stay as released.
        self.assertEqual([e for e in events if e[0:1] == ('uninstall',)], [('uninstall', 'transcriber')], events)
        # try-wizard#340: Messenger's images go into the disk after the factory's image prune (which would drop them).
        self.assertLess(events.index(('docker', 'image', 'prune', '-af')), events.index('cache-messenger'))
        self.assertIn('relink', events)
        self.assertLess(events.index('builder'), events.index('registry'))
        cmds = [c.args[0] for c in run.call_args_list]
        self.assertIn(['sudo', '/opt/wizard/bin/wizard-product-configure'], cmds)
        self.assertFalse([c for c in cmds if 'rm' in c], cmds)

    def test_factory_removes_voice_data_from_the_disk(self):
        events = []
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / 'app-data/wizardapps/transcriber/data/huggingface').mkdir(parents=True)
            (root / 'app-data/wizardapps/browser').mkdir(parents=True)
            mod = load(events, root=root)
            docker = lambda *a, **kw: types.SimpleNamespace(returncode=0, stdout='', stderr='')
            with patch.dict(sys.modules, {'wam': mod.wam}), patch.object(mod, 'docker', docker), \
                 patch.object(mod, 'cache_messenger_images', lambda c: {}), \
                 patch.object(mod.subprocess, 'run') as run, patch.object(mod, 'say'):
                mod.factory(None)
            rms = [c.args[0] for c in run.call_args_list if c.args[0][:3] == ['sudo', 'rm', '-rf']]
            self.assertEqual(rms, [['sudo', 'rm', '-rf', str(root / 'app-data/wizardapps/transcriber')]])

    def test_voice_ready_from_release_transcriber_without_hermes_image(self):
        events = []
        mod = load(events)
        with tempfile.TemporaryDirectory() as td:
            status = Path(td) / 'voice.json'

            class Reply:
                status = 200
                def __enter__(self): return self
                def __exit__(self, *a): return False

            docker = lambda *a, **kw: types.SimpleNamespace(returncode=0, stdout='engine-1' if a[0] == 'ps' else '10.0.0.5', stderr='')
            with patch.object(mod, 'STATUS', status), patch.object(mod, 'HERMES_IMAGE_FILE', Path(td) / 'missing'), \
                 patch.object(mod, 'docker', docker), patch.object(mod, 'say'), \
                 patch.object(mod.urllib.request, 'urlopen', return_value=Reply()) as get:
                mod.fetch_voice()
            self.assertEqual(json.loads(status.read_text())['state'], 'ready')
            self.assertEqual(get.call_args.args[0], 'http://10.0.0.5:8000/health')
            self.assertFalse((Path('/nonexistent') / 'user-config').exists())
        self.assertNotIn(('install', 'transcriber'), events)

    def test_voice_installs_release_transcriber_when_missing(self):
        events = []
        mod = load(events, installed=('hermes-agent',))
        with tempfile.TemporaryDirectory() as td:
            status = Path(td) / 'voice.json'

            class Reply:
                status = 200
                def __enter__(self): return self
                def __exit__(self, *a): return False

            docker = lambda *a, **kw: types.SimpleNamespace(returncode=0, stdout='engine-1' if a[0] == 'ps' else '10.0.0.5', stderr='')
            with patch.object(mod, 'STATUS', status), patch.object(mod, 'HERMES_IMAGE_FILE', Path(td) / 'missing'), \
                 patch.object(mod, 'docker', docker), patch.object(mod, 'say'), \
                 patch.object(mod.urllib.request, 'urlopen', return_value=Reply()):
                mod.fetch_voice()
            self.assertEqual(json.loads(status.read_text())['state'], 'ready')
        self.assertIn(('install', 'transcriber'), events)


if __name__ == '__main__':
    unittest.main()
