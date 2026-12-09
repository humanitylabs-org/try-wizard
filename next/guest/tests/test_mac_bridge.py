"""wizard-mac-bridge: the Importer's door to the Mac's vsock bridge, against a stub Mac (no vsock, no VM)."""
import importlib.machinery
import importlib.util
import json
import os
import socket
import tempfile
import threading
import time
import unittest
from pathlib import Path

GUEST = Path(__file__).resolve().parents[1]
loader = importlib.machinery.SourceFileLoader('wizard_mac_bridge', str(GUEST / 'overlay/opt/wizard/bin/wizard-mac-bridge'))
spec = importlib.util.spec_from_loader('wizard_mac_bridge', loader)
bridge = importlib.util.module_from_spec(spec)
loader.exec_module(bridge)


class StubMac:
    """Answers like Host/main.swift's 9101 listener: one line in, one reply, close."""

    def __init__(self, folder):
        self.path = os.path.join(folder, 'mac.sock')
        self.seen = []
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(self.path)
        self.sock.listen(8)
        threading.Thread(target=self.loop, daemon=True).start()

    def loop(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            with conn:
                line = conn.recv(4096).decode().strip()
                self.seen.append(line)
                if line == 'bring-scan':
                    reply = {'ok': True, 'shared': True, 'found': [{'id': 'hermes', 'label': 'Hermes', 'chats': 12}]}
                elif line.startswith('bring-pack '):
                    reply = {'ok': True, 'state': 'packing'}
                elif line.startswith('bring-'):
                    reply = {'state': 'idle'}
                else:
                    conn.sendall(b'unavailable\n')
                    continue
                conn.sendall(json.dumps(reply).encode() + b'\n')

    def connect(self, timeout):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(timeout)
        s.connect(self.path)
        return s


def ask(path, line):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5)
        s.connect(path)
        s.sendall(line)
        data = b''
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
    return json.loads(data)


class MacBridgeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.app_data = root / 'app-data'
        self.data = self.app_data / 'wizardapps' / 'importer' / 'data'
        self.data.mkdir(parents=True)
        bridge.APP_DATA = str(self.app_data)
        self.mac = StubMac(self.tmp.name)
        self.doors = {}

    def tearDown(self):
        for d in self.doors.values():
            d.close()
        self.mac.sock.close()
        self.tmp.cleanup()

    def sweep(self):
        return bridge.sweep(self.doors, self.mac.connect, os.getuid(), os.getgid())

    def test_only_the_four_bring_commands_pass(self):
        self.assertEqual(bridge.allowed('bring-scan'), 'bring-scan')
        self.assertEqual(bridge.allowed('bring-status\n'), 'bring-status')
        self.assertEqual(bridge.allowed('bring-clean'), 'bring-clean')
        self.assertEqual(bridge.allowed('bring-pack hermes,claude-code'), 'bring-pack hermes,claude-code')
        for bad in ('open-url https://evil.example', 'bring-pack ', 'bring-pack hermes,hermes', 'bring-pack ../x',
                    'bring-pack hermes;rm', 'bring-scan extra', 'bring-pack chatgpt', 'BRING-SCAN', ''):
            self.assertIsNone(bridge.allowed(bad), bad)

    def test_the_importer_reaches_the_mac_through_its_data_folder(self):
        self.sweep()
        sock = self.data / 'mac-bridge.sock'
        self.assertTrue(sock.is_socket())
        self.assertEqual(oct(sock.stat().st_mode & 0o777), '0o600')
        scan = ask(str(sock), b'bring-scan\n')
        self.assertEqual(scan['found'][0]['chats'], 12)
        self.assertEqual(ask(str(sock), b'bring-pack hermes\n'), {'ok': True, 'state': 'packing'})
        self.assertEqual(ask(str(sock), b'open-url https://example.com\n'), {'ok': False, 'error': 'refused'})
        self.assertEqual(ask(str(sock), b'bring-pack x' * 100 + b'\n'), {'ok': False, 'error': 'refused'})
        self.assertEqual(self.mac.seen, ['bring-scan', 'bring-pack hermes'])   # refused lines never reach the Mac

    def test_an_old_mac_app_or_no_bridge_is_a_plain_answer(self):
        self.assertEqual(bridge.ask_mac('bring-scan', lambda t: (_ for _ in ()).throw(OSError('no vsock'))),
                         {'ok': False, 'error': 'no_bridge'})

        def old(timeout):
            a, b = socket.socketpair()
            b.sendall(b'unavailable\n')
            b.shutdown(socket.SHUT_WR)
            kept.append(b)
            return a
        kept = []
        self.assertEqual(bridge.ask_mac('bring-scan', old), {'ok': False, 'error': 'mac_app_old'})

    def test_door_follows_installs_and_never_touches_other_files(self):
        self.sweep()
        (self.data / 'mac-bridge.sock').unlink()          # app reinstalled: the folder was emptied
        self.sweep()
        self.assertTrue((self.data / 'mac-bridge.sock').is_socket())
        # A symlinked Importer folder elsewhere is never used.
        outside = Path(self.tmp.name) / 'elsewhere'
        outside.mkdir()
        (self.app_data / 'evil' / 'importer').mkdir(parents=True)
        os.symlink(outside, self.app_data / 'evil' / 'importer' / 'data')
        # A regular file where the socket would go stays as it is.
        other = self.app_data / 'other' / 'importer' / 'data'
        other.mkdir(parents=True)
        (other / 'mac-bridge.sock').write_text('mine')
        self.sweep()
        self.assertFalse((outside / 'mac-bridge.sock').exists())
        self.assertEqual((other / 'mac-bridge.sock').read_text(), 'mine')
        self.assertEqual(list(self.doors), [str(self.data)])
        import shutil
        shutil.rmtree(self.app_data / 'wizardapps')         # uninstalled
        self.sweep()
        self.assertEqual(self.doors, {})


if __name__ == '__main__':
    unittest.main()
