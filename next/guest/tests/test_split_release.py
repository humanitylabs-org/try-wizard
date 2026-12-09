import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

GUEST = Path(__file__).resolve().parents[1]
SPLIT = GUEST / 'split-release.sh'
MIB = 1 << 20


def tar_sparse_flags():
    """GNU tar (the image build) or bsdtar (macOS): both write PAX sparse entries for a file with holes."""
    out = subprocess.run(['tar', '--version'], capture_output=True, text=True).stdout
    if 'GNU tar' in out:
        return ['--sparse', '--hole-detection=raw'] if shutil.which('xz') else None
    return ['--format', 'pax'] if 'bsdtar' in out else None


@unittest.skipUnless(tar_sparse_flags() is not None, 'needs GNU tar + xz, or bsdtar')
class SplitReleaseRefusesDenseRootfs(unittest.TestCase):
    """The Mac writes every byte the archive stores for rootfs.img, and shows installBytes as Wizard's size."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        (self.dir / 'boot').mkdir()
        (self.dir / 'boot/vmlinux').write_bytes(b'k' * 4096)
        (self.dir / 'boot/initrd').write_bytes(b'i' * 4096)

    def pack(self, rootfs_written_zeros, install_bytes, **extra):
        img = self.dir / 'rootfs.img'
        with open(img, 'wb') as f:
            f.write(os.urandom(MIB))
            if rootfs_written_zeros:
                f.write(bytes(31 * MIB))            # zerofree's output: zeros that are still allocated
            else:
                f.truncate(32 * MIB)                 # free space as holes
        (self.dir / 'manifest.json').write_text(json.dumps({'rootfs': 'rootfs.img', 'installBytes': install_bytes, **extra}))
        archive = self.dir / 'wizard-os-9.9.9.tar.xz'
        subprocess.run(['tar', '-C', str(self.dir), *tar_sparse_flags(), '-cJf', str(archive),
                        'manifest.json', 'boot', 'rootfs.img'], check=True)
        return archive

    def split(self, archive):
        return subprocess.run(['bash', str(SPLIT), str(archive), str(self.dir / 'out')], capture_output=True, text=True)

    def test_sparse_rootfs_with_its_used_bytes_is_published(self):
        r = self.split(self.pack(rootfs_written_zeros=False, install_bytes=MIB + 8192))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('FEED_OK', r.stdout)
        self.assertEqual(json.loads((self.dir / 'out/latest.json').read_text())['installBytes'], MIB + 8192)

    def test_min_app_build_names_the_first_mac_app_that_accepts_the_disk(self):
        # try-wizard#266: disks above 0.4.0 need Mac app build 354+; os-feed.py promote waits for it.
        archive = self.pack(rootfs_written_zeros=False, install_bytes=MIB + 8192)
        r = self.split(archive)
        self.assertNotIn('minAppBuild', json.loads((self.dir / 'out/latest.json').read_text()))
        r = subprocess.run(['bash', str(SPLIT), str(archive), str(self.dir / 'out'), '240', '9.9.9/'],
                           capture_output=True, text=True, env={**os.environ, 'MIN_APP_BUILD': '354'})
        self.assertEqual(r.returncode, 0, r.stderr)
        feed = json.loads((self.dir / 'out/latest.json').read_text())
        self.assertEqual(feed['minAppBuild'], 354)
        self.assertEqual(feed['url'], '9.9.9/wizard-os-9.9.9.tar.xz')

    def test_the_feed_says_which_wizardos_the_disk_carries(self):
        # try-wizard#338: a disk is rebuilt every night; its feed names the WizardOS release and the commit it came from.
        r = self.split(self.pack(rootfs_written_zeros=False, install_bytes=MIB + 8192, sourceCommit='abc123',
                                 provision={'wizardos_release': '0.3.656'}))
        self.assertEqual(r.returncode, 0, r.stderr)
        feed = json.loads((self.dir / 'out/latest.json').read_text())
        self.assertEqual((feed['wizardosRelease'], feed['sourceCommit']), ('0.3.656', 'abc123'))
        r = self.split(self.pack(rootfs_written_zeros=False, install_bytes=MIB + 8192))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn('wizardosRelease', json.loads((self.dir / 'out/latest.json').read_text()))

    def test_the_feed_says_which_guest_code_the_disk_carries(self):
        # try-wizard#390: the Mac app budgets no upgrade when the disk already has its guest code.
        code = {'opt/wizard/bin/wizard-ctl': 'a' * 64}
        r = self.split(self.pack(rootfs_written_zeros=False, install_bytes=MIB + 8192, guestCode=code, sourceTime=1796786558))
        self.assertEqual(r.returncode, 0, r.stderr)
        feed = json.loads((self.dir / 'out/latest.json').read_text())
        self.assertEqual((feed['guestCode'], feed['sourceTime']), (code, 1796786558))
        r = self.split(self.pack(rootfs_written_zeros=False, install_bytes=MIB + 8192))
        self.assertNotIn('guestCode', json.loads((self.dir / 'out/latest.json').read_text()))

    def test_full_disk_install_bytes_is_refused(self):
        # What the 0.4.0 feed shipped: installBytes = rootfs size + boot files.
        r = self.split(self.pack(rootfs_written_zeros=True, install_bytes=32 * MIB + 8192))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('full rootfs size', r.stderr)
        self.assertFalse((self.dir / 'out/latest.json').exists())


@unittest.skipUnless(shutil.which('xz') and tar_sparse_flags() is not None, 'needs xz + GNU tar or bsdtar')
class SplitReleaseRefusesOneBigXZBlock(unittest.TestCase):
    """try-wizard#339: the Mac app decodes the disk's xz blocks on every core; one big block unpacks on one core."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        (self.dir / 'boot').mkdir()
        (self.dir / 'boot/vmlinux').write_bytes(b'k' * 4096)
        (self.dir / 'boot/initrd').write_bytes(b'i' * 4096)
        with open(self.dir / 'rootfs.img', 'wb') as f:
            f.write(os.urandom(70 * MIB))   # more tar than one 64 MiB block
            f.truncate(80 * MIB)
        (self.dir / 'manifest.json').write_text(json.dumps({'rootfs': 'rootfs.img', 'installBytes': 70 * MIB + 8192}))
        self.tar = self.dir / 'os.tar'
        subprocess.run(['tar', '-C', str(self.dir), *tar_sparse_flags(), '-cf', str(self.tar),
                        'manifest.json', 'boot', 'rootfs.img'], check=True)

    def split(self, *xz):
        archive = self.dir / 'wizard-os-9.9.9.tar.xz'
        with open(self.tar, 'rb') as src, open(archive, 'wb') as dst:
            subprocess.run(['xz', '-0', *xz], stdin=src, stdout=dst, check=True)
        return subprocess.run(['bash', str(SPLIT), str(archive), str(self.dir / 'out')], capture_output=True, text=True)

    def test_one_block_is_refused(self):
        r = self.split('-T1')
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn('unpack it on one core', r.stderr)
        self.assertFalse((self.dir / 'out/latest.json').exists())

    def test_blocks_like_build_image_are_published(self):
        r = self.split('-T2', '--block-size=24MiB')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('xz blocks: 3 for', r.stdout)
        self.assertIn('FEED_OK', r.stdout)


if __name__ == '__main__':
    unittest.main()
