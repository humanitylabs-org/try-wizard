#!/usr/bin/env python3
"""The DMG opens as the classic drag-to-install Finder window (tools/dmg-window.sh, Miguel 18 Dec 2026): WizardOS.app
on the left, the Applications shortcut on the right, an arrow and "Drag WizardOS to Applications" on the background,
128 pt icons, the app icon on the disk. Runs on Linux with fake macOS tools: the layout lands in the DMG when Finder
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
    if os.environ.get("DMG_TEST_DROP_ICON"):
        pathlib.Path(args[1], ".VolumeIcon.icns").unlink(missing_ok=True)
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
    elif op == "convert":
        src = args[2]
        state = pathlib.Path(os.environ["DMG_TEST_LOG"] + ".disks")
        if state.exists() and any(d["img"] == src for d in json.loads(state.read_text())):
            sys.exit("hdiutil: convert failed - Resource temporarily unavailable")
        dst = pathlib.Path(args[args.index("-o") + 1]); d = pathlib.Path(str(dst) + ".d")
        shutil.rmtree(d, ignore_errors=True); copy(src + ".d", d)
        meta = json.loads(pathlib.Path(src).read_text()); meta["format"] = args[args.index("-format") + 1]
        meta["custom_icon"] = pathlib.Path(src + ".d", ".custom-icon-flag").exists()
        dst.write_text(json.dumps(meta))
    elif op in ("attach", "detach"):
        # Like macOS: one /dev/diskN per attached image; detach takes the disk, or the folder while it is a mount.
        # DMG_TEST_BUSY="<which attach>:<tries>" lets that detach unmount the volume and then fail to eject it.
        state = pathlib.Path(os.environ["DMG_TEST_LOG"] + ".disks")
        disks = json.loads(state.read_text()) if state.exists() else []
        if op == "attach":
            mnt = pathlib.Path(args[args.index("-mountpoint") + 1]); img = args[-1]
            mnt.mkdir(parents=True, exist_ok=True); copy(img + ".d", mnt)
            dev = f"/dev/disk{len(disks) + 4}"
            which, tries = os.environ.get("DMG_TEST_BUSY", "0:0").split(":")
            disks.append({"dev": dev, "mnt": str(mnt), "img": img, "busy": int(tries) if int(which) == len(disks) + 1 else 0})
            print(f"{dev}          \tGUID_partition_scheme          \t\n{dev}s1        \tApple_HFS                      \t{mnt}")
        else:
            disk = next((d for d in disks if args[1] in (d["dev"], d["mnt"])), None)
            if disk is None:
                sys.exit("hdiutil: detach failed - No such file or directory")
            if disk["mnt"]:
                mnt = pathlib.Path(disk["mnt"]); d = pathlib.Path(disk["img"] + ".d"); shutil.rmtree(d); copy(mnt, d)
                for c in list(mnt.iterdir()):
                    c.unlink() if c.is_symlink() or not c.is_dir() else shutil.rmtree(c)
            if disk["busy"]:
                disk["busy"] -= 1; disk["mnt"] = None
                state.write_text(json.dumps(disks))
                print(f"hdiutil: couldn't eject \"{disk['dev'][5:]}\" - Resource busy", file=sys.stderr); sys.exit(16)
            disk.update(dev=None, mnt=None, img=None)
        state.write_text(json.dumps(disks))
elif tool == "lsof":
    print("COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nmds_stores 311 root 9r BLK 1,9 0t0 700 " + args[0])
elif tool == "SetFile":
    assert args[:2] == ["-a", "C"], args
    pathlib.Path(args[2], ".custom-icon-flag").write_text("C")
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
        m = re.search(r'const W = (\d+), H = (\d+), ICON = (\d+), APP_X = (\d+), APPS_X = (\d+), ROW_Y = (\d+);', js)
        assert m, 'layout line missing from render-dmg-background.cjs'
        w, h, icon, ax, sx, y = map(int, m.groups())
        def num(name):
            found = re.search(r'\b%s=(\d+)' % name, sh)
            assert found, name
            return int(found.group(1))
        self.assertEqual((num('WIN_W'), num('WIN_H'), num('ICON'), num('APP_X'), num('APPS_X'), num('ROW_Y')),
                         (w, h, icon, ax, sx, y))
        self.assertEqual(png_size(ASSETS / 'background.png'), (w, h))
        self.assertEqual(png_size(ASSETS / 'background@2x.png'), (2 * w, 2 * h))
        # The classic window: about 640 x 400, 128 pt icons, mirrored about the centre on one row, labels (about
        # 40 pt below the icon) well inside the window, and room for the arrow between the icons.
        self.assertEqual(icon, 128)
        self.assertTrue(600 <= w <= 700 and 360 <= h <= 440, (w, h))
        self.assertEqual(ax + sx, w)
        self.assertGreater(ax - icon / 2, 60)
        self.assertLess(y + icon / 2 + 40, h - 60)
        self.assertGreater(y - icon / 2, 80)            # below the wordmark
        self.assertGreater(sx - ax - icon, 120)          # the arrow's space
        self.assertIn("'Drag WizardOS to Applications'", js)

    def test_build_makes_the_dmg_with_the_helper(self):
        build = (MAC / 'build.sh').read_text()
        dmg = build[build.index('if [[ "${DMG:-1}" == 1 ]]'):]
        self.assertIn('"$SRC/tools/dmg-window.sh" "$STAGE" "$OUT/Wizard-$VER.dmg"', dmg)
        self.assertNotIn('hdiutil create', dmg)
        self.assertTrue(os.access(HELPER, os.X_OK))

    def test_notarize_rebuild_copies_the_layout(self):
        """The notarize job runs no project code, so it can't call the helper: it copies the mounted DMG whole
        (ditto copies .DS_Store, .background, .VolumeIcon.icns, the Applications link) and rebuilds it the same way
        as the helper's make_dmg: same volume name, read-write image, custom-icon flag, then UDZO."""
        wf = (MAC.parents[1] / '.github/workflows/release.yml').read_text()
        n = wf[wf.index('\n  notarize:'):wf.index('\n  sign:')]
        self.assertIn('ditto "$mnt" "$src/root"', n)
        self.assertIn('hdiutil create -quiet -volname WizardOS -srcfolder "$src/root" -fs HFS+ -format UDRW', n)
        self.assertIn('.DS_Store', n)
        sh = HELPER.read_text()
        cif = re.search(r'CUSTOM_ICON_FINDERINFO=([0-9a-f]{64})', sh).group(1)
        self.assertEqual(bytes.fromhex(cif)[8:10], b'\x04\x00')    # kHasCustomIcon in the Finder flags
        self.assertIn('xattr -wx com.apple.FinderInfo %s "$mnt"' % cif, n)
        # 0.8.87 shipped without .VolumeIcon.icns: the icon is copied into the mounted image, never left to -srcfolder.
        self.assertIn('cp "$inner/Contents/Resources/Wizard.icns" "$mnt/.VolumeIcon.icns"', n)
        self.assertIn('::error::the DMG has no .VolumeIcon.icns', n)
        self.assertIn('custom_icon "$m" "$icon"', sh)
        self.assertIn('VOLNAME=WizardOS', sh)
        self.assertIn('ditto "$mnt" "$final/root"', sh)
        self.assertIn('hdiutil create -quiet -volname "$VOLNAME" -srcfolder "$root" -fs HFS+ -format UDRW', sh)
        self.assertIn('hdiutil convert -quiet "$tmp" -format UDZO -o "$dest"', sh)


class HelperRun(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='dmg-window-test-'); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'; self.bin.mkdir()
        fake = self.bin / 'fake-tool'; fake.write_text(f'#!{sys.executable}\n' + FAKE); fake.chmod(0o755)
        for tool in ('ditto', 'hdiutil', 'osascript', 'tiffutil', 'sync', 'SetFile', 'lsof', 'sleep'):
            (self.bin / tool).symlink_to(fake)
        self.stage = self.root / 'stage'; self.stage.mkdir()
        (self.stage / 'WizardOS.app/Contents').mkdir(parents=True)
        (self.stage / 'Applications').symlink_to('/Applications')
        (self.stage / '.VolumeIcon.icns').write_bytes(b'icns')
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
        self.assertEqual(json.loads(out.read_text()), {'volname': 'WizardOS', 'format': 'UDZO', 'custom_icon': True})
        self.assertEqual(self.contents(out), ['.DS_Store', '.VolumeIcon.icns', '.background', '.custom-icon-flag',
                                              'Applications', 'WizardOS.app'])
        self.assertEqual(os.readlink(Path(str(out) + '.d/Applications')), '/Applications')
        self.assertEqual(sorted(p.name for p in Path(str(out) + '.d/.background').iterdir()), ['background.tiff'])
        tiff = [c for c in map(json.loads, self.log.read_text().splitlines()) if c[0] == 'tiffutil'][0]
        self.assertEqual(tiff[1], '-cathidpicheck')       # 1x + Retina 2x in one TIFF
        script = Path(str(self.log) + '.applescript').read_text()
        for want in ('set position of item "WizardOS.app" of f to {160, 190}',
                     'set position of item "Applications" of f to {480, 190}',
                     'set background picture of o', 'set toolbar visible of w to false',
                     'set statusbar visible of w to false', 'set icon size of o to 128',
                     'set arrangement of o to not arranged', 'set shows item info of o to false',
                     'set label position of o to bottom', 'select {}', '".background", ".VolumeIcon.icns"'):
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
        self.assertEqual(self.contents(out), ['.VolumeIcon.icns', '.custom-icon-flag', 'Applications', 'WizardOS.app'])
        tries = [c for c in map(json.loads, self.log.read_text().splitlines()) if c[0] == 'osascript']
        self.assertEqual(len(tries), 3)

    def test_dmg_window_0_skips_finder(self):
        r, out = self.run_helper(DMG_WINDOW='0')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn('osascript', self.log.read_text())
        self.assertEqual(self.contents(out), ['.VolumeIcon.icns', '.custom-icon-flag', 'Applications', 'WizardOS.app'])

    def test_volume_icon_survives_a_copy_that_drops_it(self):
        """0.8.87: the final image lost .VolumeIcon.icns. Even when the copy of the arranged volume drops it, the
        helper puts the icon into the final image itself."""
        r, out = self.run_helper(DMG_TEST_DROP_ICON='1')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('.VolumeIcon.icns', self.contents(out))
        self.assertEqual(Path(str(out) + '.d/.VolumeIcon.icns').read_bytes(), b'icns')

    PLAIN = ['.VolumeIcon.icns', '.custom-icon-flag', 'Applications', 'WizardOS.app']
    ARRANGED = sorted(PLAIN + ['.DS_Store', '.background'])

    def test_a_disk_busy_for_a_moment_still_gives_the_arranged_dmg(self):
        """try-wizard#496: detach unmounts, then can't eject ("Resource busy"). Asking again by mount folder can never
        work ("No such file or directory"), so the build ended with exit 1 and no message. Any of the 3 images."""
        for which in '123':
            with self.subTest(image=which):
                r, out = self.run_helper(DMG_TEST_BUSY=f'{which}:2')
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(self.contents(out), self.ARRANGED)
                self.assertIn('(attempt 2): hdiutil: couldn\'t eject', r.stderr)
                self.assertIn('Resource busy; held by: mds_stores (pid 311)', r.stderr)
                self.assertNotIn('::warning::', r.stderr)
                Path(str(self.log) + '.disks').unlink()

    def test_a_disk_that_never_lets_go_still_gives_a_dmg(self):
        want = {'1': (self.PLAIN, 'the arranged image stays busy; making a plain DMG'),
                '2': (self.ARRANGED, 'the arranged image stays busy; its copy is complete'),
                '3': (self.ARRANGED, 'the final image stays busy; making the DMG without its own disk icon')}
        for which, (names, warning) in want.items():
            with self.subTest(image=which):
                r, out = self.run_helper(DMG_TEST_BUSY=f'{which}:99')
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(self.contents(out), names)
                self.assertEqual(json.loads(out.read_text())['format'], 'UDZO')
                self.assertIn('::warning::dmg-window: ' + warning, r.stderr)
                Path(str(self.log) + '.disks').unlink()

    def test_refuses_a_stage_without_the_app_or_the_applications_link(self):
        (self.stage / 'Applications').unlink()
        r, out = self.run_helper()
        self.assertEqual(r.returncode, 64)
        self.assertIn('no Applications link', r.stderr)


if __name__ == '__main__':
    unittest.main()
