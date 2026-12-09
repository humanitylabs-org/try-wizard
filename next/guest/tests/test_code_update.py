#!/usr/bin/env python3
"""A Mac release carries a code-only guest update, and the guest installs only that (try-wizard#123).

Builds the payload the release workflow builds (next/guest/build-code-payload.py), then runs the guest-side installer
(next/guest/code-update.py) against a fake guest root with stubbed systemctl/nginx/docker, and checks its receipt with
the Host's own fixed check (next/mac/Shared/GuestPatchCommand.swift).
"""
import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import textwrap
import types
import unittest
from pathlib import Path
from unittest import mock

GUEST = Path(__file__).resolve().parents[1]
ROOT = GUEST.parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


builder = load('build_code_payload', GUEST / 'build-code-payload.py')
installer = load('code_update', GUEST / 'code-update.py')


def host_check():
    source = (ROOT / 'next/mac/Shared/GuestPatchCommand.swift').read_text()
    return textwrap.dedent(source[source.index("    assert d['patch']"):source.index("    print('WIZARD_PATCH_OK")])


class Stub:
    """systemctl, nginx and docker as the guest would answer them."""
    def __init__(self, fail=None):
        self.calls, self.fail = [], fail

    def run(self, args, **kw):
        self.calls.append(list(args))
        if self.fail and self.fail in ' '.join(args):
            raise subprocess.CalledProcessError(1, args)
        return subprocess.CompletedProcess(args, 0)

    def check_output(self, args, **kw):
        self.calls.append(list(args))
        if args[:2] == ['docker', 'ps']:
            return 'c0ffee\n'
        if args[:2] == ['docker', 'inspect']:
            return 'sha256:' + 'a' * 64 + '\n'
        raise AssertionError('unexpected command %r' % (args,))


class CodeOnlyPayload(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.tmpdir = Path(self.tmp.name)
        self.payload = self.tmpdir / 'payload'
        self.bom = builder.build(self.payload, 'f' * 40)

    def test_carries_the_setup_launcher_and_the_window_door_only(self):
        files = set(self.bom['files'])
        self.assertEqual(self.bom['kind'], 'code-only')
        for need in ('source/next/guest/upgrade-mvp-stack.py', 'source/next/guest/code-update.py',
                     'source/next/guest/stack-preservation.py',
                     'overlay/opt/wizard/bin/wizard-setup-start',
                     'overlay/opt/wizard/local-proxy.conf', 'overlay/opt/wizard/local-proxy-owner.inc',
                     'overlay/opt/wizard/bin/wizard-local-routes', 'overlay/opt/wizard/bin/wizard-shell-port',
                     'overlay/etc/systemd/system/wizard-local-proxy.service',
                     'overlay/etc/systemd/system/wizard-local-routes.timer',
                     'overlay/etc/systemd/system/wizard-local-routes.path',
                     'overlay/etc/systemd/resolved.conf.d/50-wizard-dns.conf',
                     'overlay/etc/systemd/system/wizard-agent-runtime.service.d/50-wizard-store-access.conf',
                     'overlay/opt/wizard/host-capabilities.json'):
            self.assertIn(need, files)
        # The setup page itself is WizardOS's (wizard-setup, `wam setup-page`): never in a Mac app update.
        self.assertFalse([p for p in files if p.startswith('overlay/opt/wizard/setup/')])
        for path in files:
            self.assertNotIn('/tests/', path)
            self.assertNotIn('/testing/', path)
            self.assertNotIn('__pycache__', path)
            self.assertNotIn('product-plugin', path)
            self.assertNotIn('wizard-runtime-configure', path)
        # No images, no cold bootstrap (the app refuses a legacy cold upgrade without it, before touching the disk).
        self.assertFalse(any(p.endswith('.tar') for p in files))
        self.assertNotIn('source/next/guest/cold-bootstrap.py', files)
        size = sum((self.payload / f).stat().st_size for f in files)
        self.assertLess(size, 5_000_000)
        installer.verify(self.payload)

    def test_tampered_extra_or_outside_files_are_refused(self):
        target = self.payload / 'overlay/opt/wizard/local-proxy.conf'
        original = target.read_bytes()
        target.write_bytes(original + b'#')
        with self.assertRaisesRegex(SystemExit, 'mismatch'):
            installer.verify(self.payload)
        target.write_bytes(original)
        extra = self.payload / 'overlay/opt/wizard/bin/extra'
        extra.write_text('x')
        with self.assertRaisesRegex(SystemExit, 'not in its BOM'):
            installer.verify(self.payload)
        extra.unlink()
        bom = json.loads((self.payload / 'runtime-bom.json').read_text())
        (self.payload / 'overlay/etc/sudoers.d').mkdir(parents=True)
        (self.payload / 'overlay/etc/sudoers.d/x').write_text('x')
        bom['files']['overlay/etc/sudoers.d/x'] = builder.sha(self.payload / 'overlay/etc/sudoers.d/x')
        (self.payload / 'runtime-bom.json').write_text(json.dumps(bom))
        with self.assertRaisesRegex(SystemExit, 'may not write'):
            installer.verify(self.payload)

    def test_only_the_wizard_dns_drop_in_may_go_to_resolved(self):
        bom = json.loads((self.payload / 'runtime-bom.json').read_text())
        other = self.payload / 'overlay/etc/systemd/resolved.conf.d/99-other.conf'
        other.write_text('[Resolve]\nDNS=203.0.113.1\n')
        bom['files']['overlay/etc/systemd/resolved.conf.d/99-other.conf'] = builder.sha(other)
        (self.payload / 'runtime-bom.json').write_text(json.dumps(bom))
        with self.assertRaisesRegex(SystemExit, 'may not write'):
            installer.verify(self.payload)


class GuestDns(unittest.TestCase):
    """try-wizard#155: a second DNS route next to the Mac's NAT DNS, never one that replaces it."""
    def test_public_servers_added_next_to_the_nat_dns(self):
        import configparser
        conf = configparser.ConfigParser(strict=True)
        conf.optionxform = str
        conf.read_string((GUEST / 'overlay' / installer.DNS).read_text())
        resolve = dict(conf['Resolve'])
        self.assertEqual(resolve['DNS'].split(), ['1.1.1.1', '9.9.9.9'])
        # Domains=~. would send every name to these servers alone: tailnet (*.ts.net) and local names would break.
        self.assertNotIn('Domains', resolve)
        # A global DNSOverTLS also applies to the NAT link; keep plain DNS there.
        self.assertNotIn('DNSOverTLS', resolve)
        self.assertEqual(set(resolve), {'DNS'})

    def test_build_time_dns_override_is_a_different_file(self):
        # wizard-provision deletes its own build-only drop-in; it must never delete the shipped one.
        provision = (GUEST / 'overlay/opt/wizard/bin/wizard-provision').read_text()
        self.assertNotIn('50-wizard-dns.conf', provision)


class CodeOnlyInstall(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        t = Path(self.tmp.name)
        self.payload, self.root = t / 'payload', t / 'guest'
        builder.build(self.payload, 'f' * 40)
        data = self.root / installer.HERMES_DATA
        data.mkdir(parents=True)
        (data / 'SOUL.md').write_text('soul')
        (data / '.env').write_text('OPENROUTER_API_KEY=fixture\n')
        (data / 'auth.json').write_text(json.dumps({'providers': {}}))
        self.data = data
        conf = self.root / 'opt/wizard/local-proxy.conf'
        conf.parent.mkdir(parents=True)
        conf.write_text('# 0.4.0 config\n')

    def receipt(self):
        return json.loads((self.root / 'var/lib/wizard/patches/mac-stack-v1/applied.json').read_text())

    def test_installs_files_restarts_only_window_door_and_setup_and_passes_the_host_check(self):
        stub = Stub()
        self.assertEqual(installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output), 0)
        conf = self.root / 'opt/wizard/local-proxy.conf'
        self.assertEqual(conf.read_bytes(), (GUEST / 'overlay/opt/wizard/local-proxy.conf').read_bytes())
        routes = self.root / 'opt/wizard/bin/wizard-local-routes'
        self.assertEqual(stat.S_IMODE(routes.stat().st_mode), 0o755)
        unit = self.root / 'etc/systemd/system/wizard-local-proxy.service'
        self.assertEqual(stat.S_IMODE(unit.stat().st_mode), 0o644)
        self.assertIn('ExecStartPre=/opt/wizard/bin/wizard-local-routes', unit.read_text())
        # The replaced config is kept in the guest's private patch folder.
        kept = list((self.root / 'var/lib/wizard/patches/mac-stack-v1').glob('code-only-previous-*/opt/wizard/local-proxy.conf'))
        self.assertEqual([k.read_text() for k in kept], ['# 0.4.0 config\n'])
        calls = [' '.join(c) for c in stub.calls]
        self.assertLess(calls.index('systemctl daemon-reload'), calls.index('systemctl restart wizard-local-proxy wizard-setup'))
        # The DNS drop-in is installed and the resolver restarted to read it (try-wizard#155).
        dns = self.root / installer.DNS
        self.assertEqual(dns.read_bytes(), (GUEST / 'overlay' / installer.DNS).read_bytes())
        self.assertEqual(stat.S_IMODE(dns.stat().st_mode), 0o644)
        self.assertIn('systemctl restart systemd-resolved', calls)
        nginx = [i for i, c in enumerate(calls) if c.startswith('/usr/sbin/nginx -t')]
        self.assertEqual(len(nginx), 1)
        self.assertLess(nginx[0], calls.index('systemctl restart wizard-local-proxy wizard-setup'))
        self.assertIn('systemctl enable wizard-local-routes.timer', calls)
        # A just-installed app's route reaches the window when the App Manager publishes it, not up to 30 s later.
        self.assertIn('systemctl enable wizard-local-routes.path', calls)
        self.assertLess(calls.index('systemctl restart wizard-local-proxy wizard-setup'), calls.index('systemctl start wizard-local-routes.path'))
        # Nothing touches images, the agent or the App Manager.
        for c in calls:
            self.assertNotIn('docker load', c)
            self.assertNotIn('docker restart', c)
            self.assertNotIn('wam', c)
            self.assertNotIn('wizard-product-configure', c)
            self.assertNotIn('wizard-app-manager-api', c)
        receipt = self.receipt()
        self.assertEqual(receipt['kind'], 'code-only')
        self.assertIn('systemd-resolved', receipt['restarted'])
        self.assertNotIn('managed_runtime_image', receipt)
        exec(host_check(), {'d': receipt})

    def test_installs_on_todays_wizardos_where_the_shell_is_the_wizard_ux_app(self):
        # try-wizard#295: the 0.6.0 Mac disk (os.sh, today's WizardOS) has no wizard-shell Service; its shell is the
        # wizard-ux app. The update installed fine and then failed its receipt, so every fresh 0.6.0 Mac rolled back.
        class TodayStack(Stub):
            def check_output(self, args, **kw):
                if args[:2] == ['docker', 'ps']:
                    self.calls.append(list(args))
                    return 'beef01\n' if args[-1].endswith('=wizard-ux') else '\n'
                if args[:2] == ['docker', 'inspect']:
                    self.calls.append(list(args))
                    return 'sha256:' + 'b' * 64 + '\n' if args[2] == 'beef01' else 'unknown\n'
                return super().check_output(args, **kw)
        stub = TodayStack()
        self.assertEqual(installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output), 0)
        receipt = self.receipt()
        self.assertEqual(receipt['service_image'], 'sha256:' + 'b' * 64)
        exec(host_check(), {'d': receipt})
        # The October disk's wizard-shell Service is still asked first.
        ps = [c[-1] for c in stub.calls if c[:2] == ['docker', 'ps']]
        self.assertEqual(ps, ['label=com.docker.compose.service=wizard-shell', 'label=com.docker.compose.service=wizard-ux'])

    def test_no_shell_container_at_all_still_gives_no_receipt(self):
        class NoShell(Stub):
            def check_output(self, args, **kw):
                if args[:2] == ['docker', 'ps']:
                    return ''
                return super().check_output(args, **kw)
        with self.assertRaisesRegex(SystemExit, 'Ambiguous WizardOS Service container'):
            installer.apply(self.payload, root=self.root, run=Stub().run, check_output=NoShell().check_output)
        self.assertFalse((self.root / 'var/lib/wizard/patches/mac-stack-v1/applied.json').exists())

    def test_programs_stay_executable_whatever_mode_the_payload_carries(self):
        # try-wizard#208: wizard-ux-bridge is 0644 in git before this fix and the installer copied that mode, so the
        # Mac window's bridge couldn't start after the restart that ends the update ("Connection reset by peer").
        programs = sorted(p for p in (self.payload / 'overlay/opt/wizard/bin').iterdir())
        self.assertIn('wizard-ux-bridge', [p.name for p in programs])
        for p in programs:
            p.chmod(0o644)
        installer.apply(self.payload, root=self.root, run=Stub().run, check_output=Stub().check_output)
        for p in programs:
            installed = self.root / 'opt/wizard/bin' / p.name
            want = 0o644 if p.name == 'wizard-env' else 0o755
            self.assertEqual(stat.S_IMODE(installed.stat().st_mode), want, p.name)
        # Every program a shipped unit starts is one the update installs executable, or one the image already has.
        for unit in (u for u in (self.root / 'etc/systemd/system').glob('wizard-*') if u.is_file()):
            for path in re.findall(r'/opt/wizard/bin/[\w.-]+', unit.read_text()):
                installed = self.root / path.lstrip('/')
                if installed.exists():
                    self.assertTrue(installed.stat().st_mode & 0o111, '%s runs %s' % (unit.name, path))

    def test_installs_enables_and_starts_the_mss_clamp_before_the_setup_page_restarts(self):
        # try-wizard#208: on a path narrower than 1500 bytes whose ICMP never makes it back through the Mac's NAT,
        # the guest's 1.8 KB TLS ClientHello vanished and Start free answered "The Nous service couldn't be reached".
        stub = Stub()
        installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output)
        unit = self.root / installer.NET_MSS
        self.assertEqual(stat.S_IMODE(unit.stat().st_mode), 0o644)
        self.assertIn('ExecStart=/usr/sbin/nft -f /opt/wizard/net/wizard-mss.nft', unit.read_text())
        rules = self.root / 'opt/wizard/net/wizard-mss.nft'
        self.assertEqual(rules.read_bytes(), (GUEST / 'overlay/opt/wizard/net/wizard-mss.nft').read_bytes())
        calls = [' '.join(c) for c in stub.calls]
        self.assertLess(calls.index('systemctl daemon-reload'), calls.index('systemctl enable wizard-net-mss.service'))
        self.assertLess(calls.index('systemctl enable wizard-net-mss.service'), calls.index('systemctl restart wizard-net-mss.service'))
        self.assertLess(calls.index('systemctl restart wizard-net-mss.service'), calls.index('systemctl restart wizard-local-proxy wizard-setup'))
        self.assertIn('wizard-net-mss', self.receipt()['restarted'])

    def test_mss_clamp_covers_both_directions_on_the_nat_link_only(self):
        text = (GUEST / 'overlay/opt/wizard/net/wizard-mss.nft').read_text()
        rules = [l.strip() for l in text.splitlines() if 'maxseg size set' in l]
        self.assertEqual(len(rules), 4)
        for rule in rules:
            self.assertRegex(rule, r'^(iif|oif)name "(en|eth)\*" tcp flags & \(syn \| rst\) == syn ')
            self.assertTrue(rule.endswith('tcp option maxseg size > 1240 tcp option maxseg size set 1240'), rule)
        self.assertIn('hook prerouting', text)
        self.assertIn('hook postrouting', text)
        # Reloading replaces the table instead of adding a second copy of each rule.
        self.assertIn('delete table inet wizard_mss', text)
        image = (GUEST / 'build-image.sh').read_text()
        self.assertRegex(image, r'wizard-voice wizard-net-mss[ a-z-]*; do')

    def test_installs_enables_and_starts_zram_without_restarting_it(self):
        # A 4 GiB Mac guest with its usual apps idles at ~300 MB free, below the Agent Service's 512 MB floor for
        # starting a chat turn: chats sat queued with no reply. zram swap gives the room right after this update.
        stub = Stub()
        installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output)
        unit = self.root / installer.ZRAM
        self.assertEqual(stat.S_IMODE(unit.stat().st_mode), 0o644)
        self.assertIn('ExecStart=/opt/wizard/bin/wizard-zram start', unit.read_text())
        script = self.root / 'opt/wizard/bin/wizard-zram'
        self.assertTrue(script.stat().st_mode & 0o111)
        calls = [' '.join(c) for c in stub.calls]
        self.assertLess(calls.index('systemctl daemon-reload'), calls.index('systemctl enable wizard-zram.service'))
        self.assertLess(calls.index('systemctl enable wizard-zram.service'), calls.index('systemctl start wizard-zram.service'))
        # Never restarted: that would first swap everything already compressed back into a VM short of memory.
        self.assertNotIn('systemctl restart wizard-zram.service', calls)
        self.assertIn('wizard-zram', self.receipt()['restarted'])

    def test_a_guest_that_cannot_start_zram_still_gets_the_update(self):
        # Swap is extra room, never a reason to roll the whole update back (a kernel without a zram device).
        stub = Stub(fail='start wizard-zram.service')
        self.assertEqual(installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output), 0)
        receipt = self.receipt()
        self.assertNotIn('wizard-zram', receipt['restarted'])
        self.assertIn('wizard-setup', receipt['restarted'])
        self.assertIn('systemctl enable wizard-zram.service', [' '.join(c) for c in stub.calls])

    def test_turns_the_hourly_disk_trim_on_for_a_mac_whose_disk_masked_it(self):
        # try-wizard#377: disks built before it mask fstrim.timer, so space freed in the guest never went back to the
        # Mac's disk.img. The update brings the hourly drop-in and unmasks, enables and starts the timer.
        stub = Stub()
        self.assertEqual(installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output), 0)
        drop_in = self.root / installer.TRIM
        self.assertEqual(stat.S_IMODE(drop_in.stat().st_mode), 0o644)
        self.assertIn('OnCalendar=hourly', drop_in.read_text())
        calls = [' '.join(c) for c in stub.calls]
        order = ['systemctl daemon-reload', 'systemctl unmask fstrim.timer', 'systemctl enable fstrim.timer',
                 'systemctl start fstrim.timer']
        self.assertEqual([calls.index(c) for c in order], sorted(calls.index(c) for c in order))
        self.assertIn('fstrim.timer', self.receipt()['restarted'])

    def test_a_guest_that_cannot_turn_the_trim_on_still_gets_the_update(self):
        stub = Stub(fail='unmask fstrim.timer')
        self.assertEqual(installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output), 0)
        receipt = self.receipt()
        self.assertNotIn('fstrim.timer', receipt['restarted'])
        self.assertIn('wizard-setup', receipt['restarted'])

    def test_only_the_wizard_trim_drop_in_may_go_to_fstrim(self):
        payload = self.payload
        bom = json.loads((payload / 'runtime-bom.json').read_text())
        self.assertIn('overlay/' + installer.TRIM, bom['files'])
        other = payload / 'overlay/etc/systemd/system/fstrim.service'
        other.write_text('[Service]\nExecStart=/bin/sh\n')
        bom['files']['overlay/etc/systemd/system/fstrim.service'] = builder.sha(other)
        (payload / 'runtime-bom.json').write_text(json.dumps(bom))
        with self.assertRaisesRegex(SystemExit, 'may not write'):
            installer.verify(payload)

    def test_zram_is_in_ram_only_sized_to_the_vm_and_enabled_in_the_image(self):
        text = (GUEST / 'overlay/opt/wizard/bin/wizard-zram').read_text()
        subprocess.run(['sh', '-n', str(GUEST / 'overlay/opt/wizard/bin/wizard-zram')], check=True)
        self.assertIn('swapon -p 100 "$DEV"', text)
        self.assertIn("/^MemTotal:/", text)       # sized to this VM's RAM, not a fixed number
        self.assertNotIn('swapfile', text.lower().replace('no disk swap', ''))
        self.assertIn('if grep -q "^$DEV " /proc/swaps; then exit 0; fi', text)  # starting twice is a no-op
        self.assertIn('wizard-zram start', (GUEST / 'overlay/etc/systemd/system/wizard-zram.service').read_text())
        self.assertRegex((GUEST / 'build-image.sh').read_text(), r'wizard-net-mss wizard-zram; do')

    def test_overlay_programs_are_executable_in_git(self):
        # The full image build sets these itself (build-image.sh); keep the sources the same so nothing depends on it.
        for p in (GUEST / 'overlay/opt/wizard/bin').iterdir():
            if p.name != 'wizard-env':
                self.assertTrue(p.stat().st_mode & 0o111, p.name)

    def test_keeps_naming_the_managed_runtime_an_earlier_full_update_installed(self):
        (self.root / 'opt/wizard/managed-runtime.json').write_text(json.dumps({'image': 'sha256:managed'}))
        stub = Stub()
        installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output)
        self.assertEqual(self.receipt()['managed_runtime_image'], 'sha256:managed')

    def test_a_bad_window_door_config_fails_before_the_restart_and_leaves_no_receipt(self):
        stub = Stub(fail='nginx')
        with self.assertRaises(subprocess.CalledProcessError):
            installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output)
        self.assertNotIn(['systemctl', 'restart', 'wizard-local-proxy', 'wizard-setup'], stub.calls)
        self.assertFalse((self.root / 'var/lib/wizard/patches/mac-stack-v1/applied.json').exists())

    def test_changed_soul_or_env_leaves_no_receipt(self):
        for name in ('SOUL.md', '.env'):
            stub = Stub()
            def run(args, _name=name, **kw):
                if args[:2] == ['systemctl', 'restart']:
                    (self.data / _name).write_text('changed')
                return stub.run(args, **kw)
            with self.assertRaisesRegex(SystemExit, 'Protected state'):
                installer.apply(self.payload, root=self.root, run=run, check_output=stub.check_output)
            self.assertFalse((self.root / 'var/lib/wizard/patches/mac-stack-v1/applied.json').exists())
            (self.data / 'SOUL.md').write_text('soul')
            (self.data / '.env').write_text('OPENROUTER_API_KEY=fixture\n')

    def test_symlinked_install_folder_is_refused(self):
        outside = Path(self.tmp.name) / 'outside'
        outside.mkdir()
        (self.root / 'etc/systemd').mkdir(parents=True)
        (self.root / 'etc/systemd/system').symlink_to(outside, target_is_directory=True)
        stub = Stub()
        with self.assertRaisesRegex(RuntimeError, 'Symlink'):
            installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output)
        self.assertEqual(list(outside.iterdir()), [])
        self.assertEqual(stub.calls, [])

    def test_legacy_cold_bootstrap_is_refused_before_any_change(self):
        stub = Stub()
        with self.assertRaisesRegex(SystemExit, 'legacy disk'):
            installer.apply(self.payload, cold_bootstrap=True, root=self.root, run=stub.run, check_output=stub.check_output)
        self.assertEqual(stub.calls, [])
        self.assertFalse((self.root / 'var/lib/wizard').exists())

    def test_opens_the_store_to_the_agent_runtime_now_and_on_every_start(self):
        # try-wizard#254: the agent runtime runs as `wizard` and installs a new agent by writing its app into
        # repos/wizardapps/apps, which is root's 755 on every Mac disk: "Permission denied ... agent-qa-wizard.tmp-2709",
        # so the private Tinfoil agent setup makes never started.
        apps = self.root / installer.STORE_APPS
        apps.mkdir(parents=True)
        stub = Stub()
        installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output)
        self.assertIn(['chgrp', 'wizard', str(apps)], stub.calls)
        self.assertIn(['chmod', 'g+w', str(apps)], stub.calls)
        # Not the runtime itself: it holds this update's maintenance lease.
        self.assertFalse(any('wizard-agent-runtime' in ' '.join(c) for c in stub.calls if c[0] == 'systemctl'))
        dropin = self.root / installer.STORE_ACCESS
        self.assertEqual(stat.S_IMODE(dropin.stat().st_mode), 0o644)
        text = dropin.read_text()
        self.assertIn('[Service]', text)
        # `+` runs it as root although the unit is User=wizard; `-` keeps a missing folder from stopping the runtime.
        line = next(l for l in text.splitlines() if l.startswith('ExecStartPre='))
        self.assertTrue(line.startswith('ExecStartPre=-+/bin/sh -c '), line)
        self.assertIn('/home/wizard/runtipi/' + installer.STORE_APPS.split('runtipi/', 1)[1], line)
        self.assertIn('chgrp wizard', line)
        self.assertIn('chmod g+w', line)
        self.assertNotIn('chown', line)

    def test_store_access_script_runs_as_written(self):
        # The drop-in's shell line, run against a temp store folder (and a missing one) with this box's sh.
        line = (GUEST / 'overlay' / installer.STORE_ACCESS).read_text()
        script = re.search(r"/bin/sh -c '(.+)'$", line, re.M).group(1)
        apps = Path(self.tmp.name) / 'repos/wizardapps/apps'
        apps.mkdir(parents=True)
        apps.chmod(0o755)
        group = subprocess.check_output(['id', '-gn'], text=True).strip()
        local = script.replace('/home/wizard/runtipi/repos/wizardapps/apps', str(apps)).replace('chgrp wizard', 'chgrp ' + group)
        subprocess.run(['/bin/sh', '-c', local], check=True)
        self.assertEqual(stat.S_IMODE(apps.stat().st_mode), 0o775)
        subprocess.run(['/bin/sh', '-c', local.replace(str(apps), str(apps) + '-missing')], check=True)

    def test_no_store_folder_no_permission_change(self):
        stub = Stub()
        installer.apply(self.payload, root=self.root, run=stub.run, check_output=stub.check_output)
        self.assertFalse(any(c[0] in ('chgrp', 'chmod') for c in stub.calls))


class FixedEntryPoint(unittest.TestCase):
    """The Host runs upgrade-mvp-stack.py; with a code-only BOM it must not ask for the full payload's images."""
    def test_dispatches_a_code_only_payload_to_the_code_installer(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            payload = tmp / 'payload'
            builder.build(payload, 'f' * 40)
            fake = tmp / 'runtipi'
            (fake / 'app-data/wizardapps/hermes-agent/data').mkdir(parents=True)
            (fake / 'app-data/wizardapps/hermes-agent/data/config.yaml').write_text('model: x\n')
            script = payload / 'source/next/guest/upgrade-mvp-stack.py'
            source = script.read_text().replace("'/home/wizard/runtipi'", repr(str(fake)))
            self.assertLess(source.index("'kind')=='code-only'"), source.index("for required in ("))
            out = tmp / 'out.txt'
            with mock.patch.dict(sys.modules, {'yaml': types.ModuleType('yaml')}), \
                    mock.patch.object(os, 'geteuid', return_value=0), \
                    mock.patch.object(sys, 'argv', [str(script), str(payload)]), \
                    open(out, 'w') as stdout, mock.patch.object(sys, 'stdout', stdout):
                with self.assertRaises(SystemExit) as done:
                    exec(compile(source, str(script), 'exec'), {'__name__': '__main__', '__file__': str(script)})
            self.assertEqual(done.exception.code, 0)
            self.assertIn('Preflight passed: code-only guest update', out.read_text())


if __name__ == '__main__':
    unittest.main()
