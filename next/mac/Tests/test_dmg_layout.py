#!/usr/bin/env python3
"""The DMG opens as a designed Finder window (tools/dmg-window.sh): branded background with an arrow to Install
WizardOS, sized window, icons placed. Runs on Linux with fake macOS tools: the layout lands in the DMG when Finder
arranges it, and a Finder failure still yields the plain DMG (a warning, never a failed release)."""
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import unittest

MAC = Path(__file__).resolve().parents[1]
HELPER = MAC / 'tools/dmg-window.sh'
RENDER = MAC / 'assets/render-dmg-background.cjs'
ASSETS = MAC / 'assets/dmg'

FAKE = r'''
import json, os, pathlib, shutil, sys
tool = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ["DMG_TEST_LOG"], "a") as log:
    log.write(json.dumps([tool, *args]) + "\n")
def copy(src, dst):
    shutil.copytree(src, dst, dirs_exist_ok=True, symlinks=True)
if tool == "ditto":
    copy(args[0], args[1])
elif tool == "tiffutil":
    if os.environ.get("DMG_TEST_NO_TIFF"):
        sys.exit(1)
    pathlib.Path(args[args.index("-out") + 1]).write_bytes(b"tiff")
elif tool == "hdiutil":
    op = args[0]
    if op == "create":
        img = pathlib.Path(args[-1]); d = pathlib.Path(str(img) + ".d")
        shutil.rmtree(d, ignore_errors=True); copy(args[args.index("-srcfolder") + 1], d)
        img.write_text(json.dumps({"volname": args[args.index("-volname") + 1], "format": args[args.index("-format") + 1]}))
    elif op == "attach":
        mnt = pathlib.Path(args[args.index("-mountpoint") + 1]); img = args[-1]
        mnt.mkdir(parents=True, exist_ok=True); copy(img + ".d", mnt)
        pathlib.Path(os.environ["DMG_TEST_LOG"] + ".mounts").open("a").write(f"{mnt}\t{img}\n")
    elif op == "detach":
        mnt = pathlib.Path(args[1])
        for line in pathlib.Path(os.environ["DMG_TEST_LOG"] + ".mounts").read_text().splitlines():
            m, img = line.split("\t")
            if m == str(mnt):
                d = pathlib.Path(img + ".d"); shutil.rmtree(d); copy(mnt, d)
        for c in list(mnt.iterdir()):
            shutil.rmtree(c) if c.is_dir() else c.unlink()
elif tool == "osascript":
    script = sys.stdin.read()
    pathlib.Path(os.environ["DMG_TEST_LOG"] + ".applescript").write_text(script)
    if os.environ.get("DMG_TEST_FAIL_LAYOUT"):
        sys.exit(1)
    pathlib.Path(args[1], ".DS_Store").write_bytes(b"Bud1 fake finder layout")
'''


def png_size(path):
    data = path.read_bytes()[:24]
    assert data[:8] == b'\x89PNG\r\n\x1a\n', path
    return struct.unpack('>II', data[16:24])


class LayoutNumbers(unittest.TestCase):
    def test_background_and_helper_share_one_layout(self):
        js = RENDER.read_text(); sh = HELPER.read_text()
        m = re.search(r'const W = (\d+), H = (\d+), ICON = (\d+), PKG_X = (\d+), PKG_Y = (\d+);', js)
        assert m, 'layout line missing from render-dmg-background.cjs'
        w, h, icon, px, py = map(int, m.groups())
        def num(name):
            found = re.search(r'\b%s=(\d+)' % name, sh)
            assert found, name
            return int(found.group(1))
        self.assertEqual((num('WIN_W'), num('WIN_H'), num('ICON'), num('PKG_X'), num('PKG_Y')), (w, h, icon, px, py))
        self.assertEqual(png_size(ASSETS / 'background.png'), (w, h))
        self.assertEqual(png_size(ASSETS / 'background@2x.png'), (2 * w, 2 * h))
        # The help file sits inside the window, label included, and clear of the install icon.
        hx, hy = num('HELP_X'), num('HELP_Y')
        self.assertLess(hx + 70, w); self.assertLess(hy + icon / 2 + 34, h)
        self.assertGreater(hx - px, 2 * icon)

    def test_build_makes_the_dmg_with_the_helper(self):
        build = (MAC / 'build.sh').read_text()
        dmg = build[build.index('if [[ "${DMG:-1}" == 1 ]]'):]
        self.assertIn('"$SRC/tools/dmg-window.sh" "$STAGE" "$OUT/Wizard-$VER.dmg"', dmg)
        self.assertNotIn('hdiutil create', dmg)
        self.assertTrue(os.access(HELPER, os.X_OK))

    def test_notarize_rebuild_copies_the_layout(self):
        """The notarize job runs no project code, so it can't call the helper: it copies the mounted DMG whole
        (ditto copies .DS_Store and .background) and rebuilds with the same volume name, like the helper's last step."""
        wf = (MAC.parents[1] / '.github/workflows/release.yml').read_text()
        n = wf[wf.index('\n  notarize:'):wf.index('\n  sign:')]
        self.assertIn('ditto "$mnt" "$src/root"', n)
        self.assertIn('hdiutil create -quiet -volname WizardOS -srcfolder "$src/root"', n)
        self.assertIn('.DS_Store', n)
        sh = HELPER.read_text()
        self.assertIn('VOLNAME=WizardOS', sh)
        self.assertIn('ditto "$mnt" "$final/root"', sh)
        self.assertIn('hdiutil create -quiet -volname "$VOLNAME" -srcfolder "$final/root" -fs HFS+ -format UDZO', sh)


class HelperRun(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='dmg-window-test-'); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'; self.bin.mkdir()
        fake = self.bin / 'fake-tool'; fake.write_text(f'#!{sys.executable}\n' + FAKE); fake.chmod(0o755)
        for tool in ('ditto', 'hdiutil', 'osascript', 'tiffutil', 'sync'):
            (self.bin / tool).symlink_to(fake)
        self.stage = self.root / 'stage'; self.stage.mkdir()
        (self.stage / 'Install WizardOS.pkg').write_text('pkg')
        (self.stage / 'How to install WizardOS.txt').write_text('help')
        (self.stage / '.WizardOS.app').mkdir()
        self.log = self.root / 'log.jsonl'

    def run_helper(self, **env):
        e = dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}', DMG_TEST_LOG=str(self.log), TMPDIR=str(self.root))
        e.update(env)
        out = self.root / 'Wizard-1.2.3.dmg'
        r = subprocess.run(['bash', str(HELPER), str(self.stage), str(out)], env=e, capture_output=True, text=True,
                           timeout=120)
        return r, out

    def contents(self, out):
        return sorted(p.name for p in Path(str(out) + '.d').iterdir())

    def test_arranged_window_lands_in_the_compressed_dmg(self):
        r, out = self.run_helper()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('Finder window arranged', r.stdout)
        self.assertEqual(json.loads(out.read_text()), {'volname': 'WizardOS', 'format': 'UDZO'})
        self.assertEqual(self.contents(out), ['.DS_Store', '.WizardOS.app', '.background',
                                              'How to install WizardOS.txt', 'Install WizardOS.pkg'])
        self.assertEqual(sorted(p.name for p in Path(str(out) + '.d/.background').iterdir()), ['background.tiff'])
        script = Path(str(self.log) + '.applescript').read_text()
        for want in ('set position of item "Install WizardOS.pkg" of f to {170, 220}',
                     'set position of item "How to install WizardOS.txt" of f',
                     'set background picture of o', 'set toolbar visible of w to false',
                     'set icon size of o to 96', 'set arrangement of o to not arranged'):
            self.assertIn(want, script)
        self.assertFalse((self.stage / '.background').exists())   # the stage is left as it was

    def test_png_background_when_tiffutil_fails(self):
        r, out = self.run_helper(DMG_TEST_NO_TIFF='1')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sorted(p.name for p in Path(str(out) + '.d/.background').iterdir()), ['background.png'])

    def test_finder_failure_still_makes_the_plain_dmg(self):
        r, out = self.run_helper(DMG_TEST_FAIL_LAYOUT='1')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('::warning::dmg-window: the DMG opens as a plain Finder window', r.stderr)
        self.assertEqual(self.contents(out), ['.WizardOS.app', 'How to install WizardOS.txt', 'Install WizardOS.pkg'])
        tries = [c for c in map(json.loads, self.log.read_text().splitlines()) if c[0] == 'osascript']
        self.assertEqual(len(tries), 3)

    def test_dmg_window_0_skips_finder(self):
        r, out = self.run_helper(DMG_WINDOW='0')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn('osascript', self.log.read_text())
        self.assertEqual(self.contents(out), ['.WizardOS.app', 'How to install WizardOS.txt', 'Install WizardOS.pkg'])


if __name__ == '__main__':
    unittest.main()
