#!/usr/bin/env python3
"""The Mac window names the owner to Messenger before the Tailscale sign-in (wizard-messenger#793, try-wizard#420).

Messenger knows its owner by Tailscale's name (wizard-messenger front_door.py: a host-side request is the owner only
with exactly one `Tailscale-User-Login`). Before the sign-in Serve has no row for it, so `wizard-local-routes`
app_location() routes its page and used to clear that header: the window got Messages once (the fresh-box first open)
and "Open Messages from your Wizard" ever after. Its route now names the owner from owner.conf, exactly once, in place
of any copy a client sent; every other app is still asked with no name. Real nginx with disposable upstreams.
"""
import http.client
import json
import pathlib
import re
import socket
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from test_local_ingress import CONFIG, NGINX, OWNER_INC, load_routes, serve  # noqa: E402

LOGIN = 'Tailscale-User-Login'


def apps_doc(messenger_port, other_port):
    return {'apps': [{'id': 'messenger', 'name': 'Messenger', 'view': {'url': f'http://127.0.0.1:{messenger_port}/'}},
                     {'id': 'wizard-tinfoil', 'view': {'url': f'http://127.0.0.1:{other_port}/'}}]}


def signed_in(login):
    """`tailscale status --json` of a node signed in as `login` (Serve still empty), or {} before the sign-in."""
    return {'Self': {'UserID': 7}, 'User': {'7': {'LoginName': login}}} if login else {}


def block(routes, path):
    """One generated `location ~ <path>(.*)$ { ... }` block."""
    start = routes.index(f'location ~ ^{re.escape(path)}(.*)$ {{')
    return routes[start:routes.index('\n}\n', start)]


class WindowOwnerName(unittest.TestCase):
    def generate(self, root, login, messenger_port=9245, other_port=18804):
        m = load_routes()
        apps = root / 'apps.json'
        apps.write_text(json.dumps(apps_doc(messenger_port, other_port)))
        m.OUT = root / 'run'; m.SHELL_COMPOSE = []; m.shell_port = lambda: 8796; m.APPS_JSON = apps
        m.tailscale_json = lambda *a: signed_in(login) if a == ('status',) else {}
        m.copy_once()
        return m, (root / 'run/routes.conf').read_text(), (root / 'run/owner.conf').read_text()

    def test_messenger_route_names_the_owner_once_other_apps_none(self):
        for login, owner in ((None, 'owner@wizard.local'), ('jan@example.com', 'jan@example.com')):
            with self.subTest(login=login), tempfile.TemporaryDirectory() as td:
                _, routes, owner_conf = self.generate(pathlib.Path(td), login)
                self.assertIn(f'proxy_set_header {LOGIN} "{owner}";', owner_conf)
                messenger = block(routes, '/messenger/')
                # Exactly one: the owner.conf include, never also a cleared copy (Messenger refuses two names).
                self.assertEqual(messenger.count(LOGIN), 0, messenger)
                self.assertEqual(messenger.count('include /run/wizard-local-proxy/owner.conf;'), 1, messenger)
                for header in ('Tailscale-User-Name', 'X-Forwarded-For', 'X-Wizard-Owner-Proof', 'Authorization'):
                    self.assertIn(f'proxy_set_header {header} "";', messenger)
                other = block(routes, '/wizard-tinfoil/')
                self.assertIn(f'proxy_set_header {LOGIN} "";', other)
                self.assertNotIn('owner.conf', other)

    @unittest.skipUnless(pathlib.Path(NGINX).exists(), 'nginx not installed')
    def test_window_sends_messenger_the_owner_and_never_a_clients_name(self):
        for login, owner in ((None, 'owner@wizard.local'), ('jan@example.com', 'jan@example.com')):
            with self.subTest(login=login):
                self.run_door(login, owner)

    def run_door(self, login, owner):
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td); run = root / 'run'
            shell, store, messenger, other = serve(), serve(), serve(), serve()
            with socket.socket() as s:
                s.bind(('127.0.0.1', 0)); port = s.getsockname()[1]
            m, _, _ = self.generate(root, login, messenger.server_port, other.server_port)
            m.shell_port = lambda: shell.server_port
            m.copy_once()
            for name in ('routes.conf', 'owner.conf', 'shell-owner.conf', 'shell.conf'):
                p = run / name
                p.write_text(p.read_text().replace('/opt/wizard/local-proxy-owner.inc', str(root / 'owner.inc'))
                             .replace('/run/wizard-local-proxy/', f'{run}/')
                             .replace('http://127.0.0.1:7791', f'http://127.0.0.1:{store.server_port}'))
            (root / 'owner.inc').write_text(OWNER_INC.read_text().replace('/run/wizard-local-proxy/', f'{run}/'))
            (root / 'nginx.conf').write_text(
                CONFIG.read_text().replace('/run/wizard-local-proxy.pid', str(root / 'nginx.pid')).replace('user root root;', '')
                .replace('/run/wizard-local-proxy/', f'{run}/').replace('/opt/wizard/local-proxy-owner.inc', str(root / 'owner.inc'))
                .replace('127.0.0.1:8924', f'127.0.0.1:{port}').replace('127.0.0.1:8798', f'127.0.0.1:{shell.server_port}'))
            process = subprocess.Popen([NGINX, '-p', td, '-c', str(root / 'nginx.conf'), '-g', 'daemon off;'],
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                for _ in range(80):
                    if (run / 'window.sock').exists():
                        break
                    time.sleep(.05)

                class UnixHTTP(http.client.HTTPConnection):
                    def connect(self):
                        self.sock = socket.socket(socket.AF_UNIX); self.sock.connect(str(run / 'window.sock'))

                def window(path, headers=None):
                    c = UnixHTTP('localhost', timeout=2)
                    c.putrequest('GET', path, skip_host=True); c.putheader('Host', '127.0.0.1:48023')
                    for k, v in headers or []:
                        c.putheader(k, v)
                    c.endheaders(); r = c.getresponse(); body = json.loads(r.read()); c.close()
                    return body

                forged = [(LOGIN, 'attacker@example.com'), (LOGIN, 'second@example.com')]
                self.assertEqual(window('/messenger/api/view/session')['login'], owner)
                body = window('/messenger/api/view/session', forged)
                self.assertEqual((body['port'], body['path'], body['login']), (messenger.server_port, '/api/view/session', owner))
                self.assertEqual(body['logins'], [owner])   # exactly one name, never a client's
                body = window('/wizard-tinfoil/', forged)
                self.assertEqual((body['port'], body['logins']), (other.server_port, []))   # other apps: no name, as before
            finally:
                process.terminate(); process.communicate(timeout=5)
                for s in (shell, store, messenger, other):
                    s.shutdown(); s.server_close()

if __name__ == '__main__':
    unittest.main()
