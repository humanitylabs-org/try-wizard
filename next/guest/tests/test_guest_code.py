#!/usr/bin/env python3
"""try-wizard#390: the Mac disk says which guest code it carries, so a fresh Mac with the same code skips its update.

The disk build reads every file the app's code-only update would install back from the finished rootfs
(guest-code.py), writes them as `guestCode` (and the source's commit time as `sourceTime`) into manifest.json, and
split-release.sh copies both into the feed. The rule the app applies is tested in next/mac/Tests/FreshGuestCode.
"""
import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

GUEST = Path(__file__).resolve().parents[1]


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, GUEST / file)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


payload = load('build_code_payload', 'build-code-payload.py')
guest_code = load('guest_code', 'guest-code.py')

# Stands in for debugfs: `debugfs -R "dump /<path> <dst>" <image dir>` copies <image dir>/<path> when it is a file.
FAKE_DEBUGFS = '''#!/usr/bin/env python3
import os, shutil, sys
cmd, image = sys.argv[2], sys.argv[3]
verb, path, *rest = cmd.split(' ')
src = os.path.join(image, path.lstrip('/'))
if verb == 'stat':
    if os.path.islink(src):
        print('Inode: 12   Type: symlink\\nFast link dest: "%s"' % os.readlink(src))
    elif os.path.exists(src):
        print('Inode: 12   Type: regular')
    else:
        sys.stderr.write('File not found by ext2_lookup\\n')
elif os.path.isfile(src) and not os.path.islink(src):
    shutil.copyfile(src, rest[0])
else:
    sys.stderr.write('File not found by ext2_lookup\\n')
'''


def switch_on(root):
    """What the full build's `systemctl enable` leaves: each unit with [Install] linked into its target's .wants."""
    units = root / 'etc/systemd/system'
    for unit in units.glob('*.*'):
        if unit.is_file() and unit.suffix in ('.service', '.path', '.timer'):
            for target, kind in guest_code._wanted_by(unit.read_text()):
                (units / ('%s.%s' % (target, kind))).mkdir(exist_ok=True)
                (units / ('%s.%s' % (target, kind)) / unit.name).symlink_to('/etc/systemd/system/' + unit.name)
    (units / 'timers.target.wants').mkdir(exist_ok=True)
    (units / 'timers.target.wants/fstrim.timer').symlink_to('/usr/lib/systemd/system/fstrim.timer')


class GuestCode(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bom = payload.build(self.tmp / 'payload', 'HEAD')

    def test_the_payload_names_its_source_time(self):
        when = self.bom['sources'].get('sourceTime')
        self.assertIsInstance(when, int)
        head = subprocess.check_output(['git', '-C', str(GUEST), 'log', '-1', '--format=%ct', 'HEAD'], text=True).strip()
        self.assertEqual(when, int(head))
        # A source git can't name (e.g. not fetched) leaves the time out rather than failing the release.
        self.assertNotIn('sourceTime', payload.build(self.tmp / 'p2', 'f' * 40)['sources'])

    def test_reads_every_file_back_from_the_disk(self):
        disk = self.tmp / 'disk'
        for rel in self.bom['files']:
            if rel.startswith('overlay/'):
                dst = disk / rel[len('overlay/'):]
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(self.tmp / 'payload' / rel, dst)
        (disk / 'opt/wizard/bin/wizard-ctl').write_text('older wizard-ctl\n')
        (disk / 'opt/wizard/host-capabilities.json').unlink()
        fake = self.tmp / 'debugfs'
        fake.write_text(FAKE_DEBUGFS)
        fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
        paths = guest_code.guest_paths(self.bom)
        self.assertIn('opt/wizard/bin/wizard-ctl', paths)
        self.assertFalse([p for p in paths if p.startswith(('overlay/', 'source/'))])
        code = guest_code.read_back(str(disk), paths, debugfs=str(fake))
        want = {rel[len('overlay/'):]: h for rel, h in self.bom['files'].items() if rel.startswith('overlay/')}
        self.assertNotIn('opt/wizard/host-capabilities.json', code)      # missing on the disk: left out
        self.assertNotEqual(code['opt/wizard/bin/wizard-ctl'], want['opt/wizard/bin/wizard-ctl'])
        same = {p for p in want if code.get(p) == want[p]}
        self.assertEqual(same, set(want) - {'opt/wizard/host-capabilities.json', 'opt/wizard/bin/wizard-ctl'})

    def disk_with_the_code(self):
        disk = self.tmp / 'disk'
        for rel in self.bom['files']:
            if rel.startswith('overlay/'):
                dst = disk / rel[len('overlay/'):]
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(self.tmp / 'payload' / rel, dst)
        return disk

    def off_on(self, disk, debugfs):
        paths = guest_code.guest_paths(self.bom)
        code = guest_code.read_back(str(disk), paths, debugfs=debugfs)
        texts = guest_code.read_back(str(disk), [p for p in paths if p.startswith('etc/')], debugfs=debugfs,
                                     keep_text=True)
        return guest_code.not_switched_on(str(disk), code, lambda p: texts.get(p, ''), debugfs=debugfs)

    def test_a_unit_the_disk_has_off_is_not_carried(self):
        # Review of try-wizard#390: the update also switches units on; a disk with the files but the unit off (an
        # incremental build from an older disk) must not make the Mac skip it.
        disk = self.disk_with_the_code()
        fake = self.tmp / 'debugfs'
        fake.write_text(FAKE_DEBUGFS)
        fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
        # Nothing linked yet: every unit with an [Install] section and the trim drop-in count as off.
        off = self.off_on(disk, str(fake))
        self.assertIn('etc/systemd/system/wizard-zram.service', off)
        self.assertIn('etc/systemd/system/wizard-messenger.path', off)
        self.assertIn(guest_code.TRIM_DROPIN, off)
        self.assertNotIn('etc/systemd/system/wizard-local-routes.service', off)   # no [Install]: nothing to switch on
        switch_on(disk)
        self.assertEqual(self.off_on(disk, str(fake)), [])
        # One unit switched off again, and the timer masked (disks before try-wizard#377).
        units = disk / 'etc/systemd/system'
        for link in units.glob('*.wants/wizard-zram.service'):
            link.unlink()
        (units / 'fstrim.timer').symlink_to('/dev/null')
        self.assertEqual(self.off_on(disk, str(fake)),
                         [guest_code.TRIM_DROPIN, 'etc/systemd/system/wizard-zram.service'])

    def test_the_incremental_build_switches_them_on(self):
        s = (GUEST / 'provision-update.sh').read_text()
        self.assertIn('systemctl reenable "$u" >/dev/null 2>&1 || fail', s)
        self.assertNotIn('systemctl is-enabled -q "$u" 2>/dev/null && systemctl reenable', s)
        self.assertIn('systemctl unmask fstrim.timer && systemctl enable fstrim.timer', s)
        build = (GUEST / 'build-image.sh').read_text()
        self.assertIn('put /w/g/host-update/opt/wizard/host-capabilities.json opt/wizard/host-capabilities.json', build)

    @unittest.skipUnless(shutil.which('mkfs.ext4') and shutil.which('debugfs'), 'needs e2fsprogs')
    def test_a_real_ext4_disk(self):
        root = self.tmp / 'root'
        for rel in self.bom['files']:
            if rel.startswith('overlay/'):
                dst = root / rel[len('overlay/'):]
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(self.tmp / 'payload' / rel, dst)
        switch_on(root)
        img = self.tmp / 'rootfs.img'
        with open(img, 'wb') as f:
            f.truncate(64 << 20)
        subprocess.run(['mkfs.ext4', '-q', '-F', '-d', str(root), str(img)], check=True)
        out = subprocess.run([sys.executable, str(GUEST / 'guest-code.py'), str(img),
                              str(self.tmp / 'payload/runtime-bom.json')], capture_output=True, text=True, check=True)
        want = {rel[len('overlay/'):]: h for rel, h in self.bom['files'].items() if rel.startswith('overlay/')}
        self.assertEqual(json.loads(out.stdout), want)
        # Switched off on the real disk: left out, and the log says why.
        for link in root.glob('etc/systemd/system/*.wants/wizard-net-mss.service'):
            link.unlink()
        subprocess.run(['mkfs.ext4', '-q', '-F', '-d', str(root), str(img)], check=True)
        out = subprocess.run([sys.executable, str(GUEST / 'guest-code.py'), str(img),
                              str(self.tmp / 'payload/runtime-bom.json')], capture_output=True, text=True, check=True)
        want.pop('etc/systemd/system/wizard-net-mss.service')
        self.assertEqual(json.loads(out.stdout), want)
        self.assertIn('switched off on the disk: etc/systemd/system/wizard-net-mss.service', out.stderr)

    def test_the_disk_build_records_it(self):
        build = (GUEST / 'build-image.sh').read_text()
        # Read back from the finished rootfs, after the provision boot and the shrink.
        self.assertLess(build.index('punch-zero-holes.sh /w/rootfs.img'), build.index('guest-code.py /w/rootfs.img'))
        self.assertIn('build-code-payload.py" --out "$WORK/g/guest-code-payload" --source-rev "$BUILD_SOURCE_SHA"', build)
        self.assertIn('m["guestCode"] = json.load(open("guest-code.json"))', build)
        self.assertIn('m["sourceTime"] = when', build)
        # The Mac-only host-capabilities.json is on the disk, so a skipped update loses nothing.
        self.assertIn('cp -a /w/g/host-update/. $R/', build)
        split = (GUEST / 'split-release.sh').read_text()
        self.assertIn('for key in ("guestCode", "sourceTime"):', split)


if __name__ == '__main__':
    unittest.main()
