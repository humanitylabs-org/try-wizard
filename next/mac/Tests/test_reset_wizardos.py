#!/usr/bin/env python3
"""try-wizard#249: Reset WizardOS… erases this Mac's WizardOS data safely.

Runs the real eraser script (Shared/ResetPlan.swift `helperScript`) against a fake home with stub `defaults` and
`logger`, and checks the wiring that only macOS CI can compile: the switch, both menus, the two confirmation steps
(Cancel is the default; only RESET enables the red button), the Host's clean stop and the relaunch block.
"""
import os
import re
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]
ROOT = MAC.parents[1]


def helper_script():
    src = (MAC / 'Shared/ResetPlan.swift').read_text()
    body = src.split('static let helperScript = """\n', 1)[1].split('\n    """', 1)[0]
    domains = 'org.humanitylabs.wizard.mvp org.humanitylabs.wizard.mvp.host'
    body = body.replace('\\(domains.joined(separator: " "))', domains)
    assert '\\(' not in body, 'unexpected interpolation in helperScript'
    return '\n'.join(line[4:] if line.startswith('    ') else line for line in body.splitlines()) + '\n'


class EraserScript(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='tw249-')
        self.root = Path(self.tmp.name)
        self.home = self.root / 'home'
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.calls = self.root / 'calls.txt'
        for tool in ('defaults', 'logger'):
            p = self.bin / tool
            p.write_text('#!/bin/sh\necho "%s $*" >> "%s"\n' % (tool, self.calls))
            p.chmod(0o755)
        lib = self.home / 'Library'
        self.support = lib / 'Application Support/Wizard MVP'
        (self.support / 'os').mkdir(parents=True)
        (self.support / 'os/disk.img').write_bytes(b'x' * 1024)
        (self.support / 'files-folder.json').write_text('{"path": "%s"}' % (self.home / 'Wizard'))
        self.targets = [self.support]
        for folder, name in (('Caches', 'org.humanitylabs.wizard.mvp'), ('WebKit', 'org.humanitylabs.wizard.mvp'),
                             ('HTTPStorages', 'org.humanitylabs.wizard.mvp.binarycookies'),
                             ('Saved Application State', 'org.humanitylabs.wizard.mvp.savedState')):
            p = lib / folder / name
            p.parent.mkdir(parents=True, exist_ok=True)
            if name.endswith('binarycookies'):
                p.write_text('c')
            else:
                p.mkdir()
                (p / 'data').write_text('d')
            self.targets.append(p)
        self.other = lib / 'Caches/com.apple.Safari'
        self.other.mkdir()
        self.files = self.home / 'Wizard'
        self.files.mkdir()
        (self.files / 'note.txt').write_text('mine')

    def tearDown(self):
        self.tmp.cleanup()

    def run_eraser(self, pids, timeout=60):
        env = {'PATH': '%s:/usr/bin:/bin' % self.bin, 'HOME': str(self.home)}
        return subprocess.run(['/bin/sh', '-c', helper_script(), 'wizard-reset', ' '.join(map(str, pids)),
                               *map(str, self.targets)], env=env, capture_output=True, text=True, timeout=timeout)

    def test_waits_for_the_app_then_erases_and_keeps_it_erased(self):
        # The "app" keeps writing into its data folder until it exits, like a running Host or WebKit would.
        app = subprocess.Popen(['/bin/sh', '-c', 'i=0; while [ $i -lt 10 ]; do mkdir -p "$1/logs"; echo x >> "$1/logs/host.log"; '
                                'sleep 0.1; i=$((i+1)); done', 'app', str(self.support)])
        # A late writer re-creates the folder 2.5 s after the app is gone; the eraser must catch it.
        late = subprocess.Popen(['/bin/sh', '-c', 'sleep 3.5; mkdir -p "$1"; echo back > "$1/host-icon.json"', 'late', str(self.support)])
        # Reap both at once (a zombie still answers kill -0; the real app is not the eraser's child's child).
        reapers = [threading.Thread(target=p.wait) for p in (app, late)]
        for t in reapers:
            t.start()
        started = time.time()
        r = self.run_eraser([app.pid])
        for t in reapers:
            t.join()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertGreaterEqual(time.time() - started, 1.0, 'erased before the app exited')
        time.sleep(0.5)
        for t in self.targets:
            self.assertFalse(t.exists(), t)
        self.assertTrue(self.other.exists(), 'another app\'s cache was touched')
        self.assertEqual((self.files / 'note.txt').read_text(), 'mine')
        calls = self.calls.read_text()
        for domain in ('org.humanitylabs.wizard.mvp', 'org.humanitylabs.wizard.mvp.host'):
            self.assertIn('defaults delete %s\n' % domain, calls)
            self.assertIn('defaults -currentHost delete %s\n' % domain, calls)
        self.assertIn('logger -t wizard-reset erased', calls)

    def test_a_dead_pid_list_erases_at_once(self):
        r = self.run_eraser([])
        self.assertEqual(r.returncode, 0, r.stderr)
        for t in self.targets:
            self.assertFalse(t.exists(), t)

    def test_never_follows_a_symlink_out(self):
        outside = self.root / 'precious'
        outside.mkdir()
        (outside / 'keep.txt').write_text('keep')
        link = self.home / 'Library/Caches/org.humanitylabs.wizard.mvp.host'
        link.symlink_to(outside)
        self.targets.append(link)
        r = self.run_eraser([])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(os.path.lexists(link))
        self.assertEqual((outside / 'keep.txt').read_text(), 'keep')


class Wiring(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = (MAC / 'App/main.swift').read_text()
        cls.host = (MAC / 'Host/main.swift').read_text()
        cls.flow = (MAC / 'Shared/ResetFlow.swift').read_text()
        cls.build = (MAC / 'build.sh').read_text()

    def test_switch_is_off_by_default_and_read_from_the_app_domain(self):
        self.assertIn('static let key = "ResetAction"', self.flow)
        self.assertIn('UserDefaults(suiteName: WizardShared.appBundleID)', self.flow)
        self.assertIn('return defaults?.bool(forKey: key) == true', self.flow)
        self.assertIn('static func syncMenuItems(_ items: [NSMenuItem]) { for i in items { i.isHidden = !isOn } }', self.flow)

    def test_menu_item_is_last_below_quit_with_no_shortcut(self):
        self.assertIn('NSMenuItem(title: "Reset \\(WizardOSName.text)…", action: action, keyEquivalent: "")', self.flow)
        self.assertIn('menu.addItem(gap); menu.addItem(item)', self.flow)
        quit_app = self.app.index('appMenu.addItem(withTitle: "Quit Wizard"')
        reset_app = self.app.index('WizardReset.addMenuItem(to: appMenu')
        self.assertLess(quit_app, reset_app)
        self.assertLess(reset_app, self.app.index('appItem.submenu = appMenu'))
        quit_host = self.host.index('menu.addItem(withTitle: "Quit Wizard (stops')
        reset_host = self.host.index('WizardReset.addMenuItem(to: menu')
        self.assertLess(quit_host, reset_host)
        self.assertLess(reset_host, self.host.index('item.menu = menu'))
        self.assertIn('appMenu.delegate = resetMenu', self.app)
        self.assertIn('func menuNeedsUpdate(_ menu: NSMenu) { MainActor.assumeIsolated { WizardReset.syncMenuItems(resetItems) } }', self.host)

    def test_cancel_is_the_default_in_both_steps_and_erase_is_red(self):
        self.assertEqual(self.flow.count('let cancel = a.addButton(withTitle: "Cancel")\n        cancel.keyEquivalent = "\\r"'), 2)
        self.assertIn('let go = a.addButton(withTitle: "Continue…")\n        go.hasDestructiveAction = true\n        go.keyEquivalent = ""', self.flow)
        self.assertIn('let go = a.addButton(withTitle: "Erase and reset")\n        go.hasDestructiveAction = true\n        go.keyEquivalent = ""\n        go.isEnabled = false', self.flow)
        self.assertIn('done(r == .alertSecondButtonReturn && WizardResetPlan.confirms(typed) ? .erase(trash: trash) : .cancel)', self.flow)
        self.assertIn('[36, 76, 53].contains(e.keyCode) else { return e }\n            a.buttons.first?.performClick(nil)', self.flow)
        self.assertIn('func sync() { erase?.isEnabled = WizardResetPlan.confirms(field?.stringValue ?? "") }', self.flow)
        self.assertIn('NSButton(checkboxWithTitle: "Also move \\(name) to the Trash", target: nil, action: nil)\n        trash.state = .off', self.flow)
        self.assertIn('if offerBackUp { a.addButton(withTitle: "Back Up First…")', self.flow)

    def test_app_reset_stops_the_host_cleanly_and_blocks_its_relaunch(self):
        ensure = self.app[self.app.index('static func ensureRunning()'):]
        self.assertTrue(ensure.split('\n', 3)[2].strip().startswith('guard !WizardReset.active else'), ensure[:300])
        run = self.app[self.app.index('@MainActor func runReset(trash: Bool)'):self.app.index('@MainActor func stopHostForReset')]
        self.assertLess(run.index('WizardReset.active = true'), run.index('stopHostForReset'))
        self.assertLess(run.index('WizardReset.launchEraser(plan, waitFor: [getpid()])'), run.index('exit(0)'))
        self.assertLess(run.index('launchEraser'), run.index('WizardReset.trashApp(Bundle.main.bundleURL)'))
        self.assertIn('try? login.unregister()', run)
        stop = self.app[self.app.index('@MainActor func stopHostForReset'):]
        self.assertIn('HostControl.send("reset")', stop)
        self.assertIn('case .backUp: self.backup?.backUp()', self.app)

    def test_host_answers_reset_before_its_update_guard(self):
        cmd = self.host[self.host.index('@objc func command(_ n: Notification)'):]
        self.assertLess(cmd.index('"reset" { resetForApp(); return }'), cmd.index('if anyUpdateBusy { return }'))
        reset = self.host[self.host.index('private func resetForApp()'):self.host.index('private func stopForReset')]
        self.assertIn('WizardResetPlan.refusal(.init(hostUpdate: anyUpdateBusy)', reset)
        stop = self.host[self.host.index('private func stopForReset'):self.host.index('@MainActor @objc func resetWizardOS()')]
        self.assertIn('vm.stop(forceOnTimeout: true, budget: 90', stop)

    def test_both_binaries_compile_the_reset_files(self):
        for line in [l for l in self.build.splitlines() if 'SWIFTC[@]' in l and ('Host/main.swift' in l or 'App/main.swift' in l)]:
            self.assertIn('Shared/ResetPlan.swift Shared/ResetFlow.swift', line)

    def test_listed_in_makefile(self):
        self.assertIn('next/mac/Tests/test_reset_wizardos.py', (ROOT / 'Makefile').read_text())


if __name__ == '__main__':
    unittest.main()
