#!/usr/bin/env python3
"""try-wizard#231: a fresh Mac install unpacks WizardOS as sparse files.

The 0.4.0 factory archive stores ~10.6 GiB of zero blocks as data. `/usr/bin/tar -x` without `-S` writes every one of
them, so os/disk.img took ~16 GB on the Mac for ~5.2 GB of real data. With `-S` tar seeks over zero blocks (holes),
and the bytes read back the same, so verifyManifest still passes.

When bsdtar is on PATH (libarchive, the same tar macOS ships), this also unpacks a small archive with a 32 MiB run of
written zeros the way the app does (stdin, xz) and checks the result is sparse and byte-identical.

try-wizard#339: the app now decodes the xz itself on every core (WizardXZ) and gives tar plain tar, still with `-S`;
`-xJSf` stays as the path when the threaded decoder isn't there. Both are checked here.
"""
import hashlib
import lzma
import os
import pathlib
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest

MAC = pathlib.Path(__file__).resolve().parents[1]
MAIN = (MAC / 'App/main.swift').read_text()


def tar_arguments(name='tarArguments'):
    m = re.search(r'static let ' + name + r' = \[([^\]]*)\]', MAIN)
    assert m, f'OSInstaller.{name} not found'
    return re.findall(r'"([^"]*)"', m.group(1))


class SparseOSUnpack(unittest.TestCase):
    def test_installer_unpacks_sparse(self):
        args = tar_arguments()
        self.assertEqual(args, ['-xJSf', '-', '-C'])
        self.assertEqual(tar_arguments('plainTarArguments'), ['-xSf', '-', '-C'])
        start = MAIN.index('    private func startTar(plain: Bool) throws {')
        block = MAIN[start:MAIN.index('\n    }\n', start)]
        self.assertIn('URL(fileURLWithPath: "/usr/bin/tar")', block)
        self.assertIn('p.arguments = (plain ? Self.plainTarArguments : Self.tarArguments) + [staging.path]', block)
        self.assertNotIn('"-xJf"', MAIN)
        self.assertNotIn('"-xf"', MAIN)

    @unittest.skipUnless(shutil.which('bsdtar'), 'bsdtar (libarchive) not installed')
    def test_bsdtar_unpack_is_sparse_and_identical(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = pathlib.Path(tmp)
            src = tmp / 'src'; src.mkdir()
            data = os.urandom(1 << 20) + bytes(32 << 20) + os.urandom(1 << 20)
            (src / 'rootfs.img').write_bytes(data)  # zeros written as data, like the 0.4.0 image
            raw = tmp / 'os.tar'
            with tarfile.open(raw, 'w', format=tarfile.PAX_FORMAT) as t:
                t.add(src / 'rootfs.img', arcname='rootfs.img')
            archive = lzma.compress(raw.read_bytes())
            # xz into tar (no threaded decoder), and plain tar after the app's own decode (WizardXZ).
            for name, stream in (('tarArguments', archive), ('plainTarArguments', lzma.decompress(archive))):
                out = tmp / name; out.mkdir()
                subprocess.run(['bsdtar', *tar_arguments(name), str(out)], input=stream, check=True)
                img = out / 'rootfs.img'
                self.assertEqual(hashlib.sha256(img.read_bytes()).hexdigest(), hashlib.sha256(data).hexdigest())
                allocated = os.stat(img).st_blocks * 512
                self.assertLess(allocated, 8 << 20, f'{name}: {allocated} bytes allocated for 2 MiB of data')


if __name__ == '__main__':
    unittest.main()
