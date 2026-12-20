#!/usr/bin/env python3
"""Assemble the code-only guest update a Mac release carries (try-wizard#123).

Since the Mac release moved to GitHub Actions (try-wizard#102) a release had no guest update, so fixes in
next/guest/overlay never reached a Mac that updates. The full mac-stack-v1 payload (build-runtime-payload.py:
Service image, managed Hermes image, WAM) can only be built on the owned arm64 build machine. This one is code
only: this repo's guest files for the setup launcher (front door) and the Mac window door, a few hundred KB, no
images and no agent changes. The app's existing guest update installs it (next/mac/UPDATER.md, Bounded guest
activation): stopped-disk copy first, put back on failure.

Layout (GUEST_UPDATE_PAYLOAD for next/mac/build.sh, copied to Contents/Resources/GuestUpdate):
  source/next/guest/{upgrade-mvp-stack.py,code-update.py,stack-preservation.py}  the guest-side installer
  overlay/<absolute path in the guest>                                           the files it installs
  runtime-bom.json  {"kind": "code-only", "files": {relative path: sha256}, ...}

Runs on the macOS release runner (system python3), so it stays Python 3.9 compatible.
"""
import argparse
import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path

GUEST = Path(__file__).resolve().parent
REPO = GUEST.parents[1]
OVERLAY = GUEST / 'overlay'
# The guest-side installer. upgrade-mvp-stack.py is the fixed entry point the Host runs
# (next/mac/Shared/GuestPatchCommand.swift); it hands a code-only payload to code-update.py.
INSTALLER = ('upgrade-mvp-stack.py', 'code-update.py', 'stack-preservation.py')
# What a code-only update installs, relative to the guest's /. Directories are taken whole (minus tests).
# Left out on purpose: the agent side (product-plugin, wizard-product-configure, wizard-runtime-configure,
# wizard-agent-ssh-migrate, agent-runtime) needs configure runs and image changes that only the full payload makes.
CODE = (
    # The setup page's launcher (wizard-setup.service) and the tools it calls. The page itself is WizardOS's
    # (humanitylabs-org/wizard-setup, pinned in the WizardOS release, installed by `wam setup-page`): this payload no
    # longer carries it, so onboarding fixes ship as WizardOS updates. A disk that has no WizardOS copy yet keeps
    # running the copy it carried (/opt/wizard/setup) until WizardOS installs one (wizard-setup-start).
    'opt/wizard/bin/wizard-setup-start',
    'opt/wizard/bin/wizard-env',
    'opt/wizard/bin/wizard-open-url',
    'opt/wizard/bin/wizard-import-hermes',
    'opt/wizard/bin/wizard-apps',
    # The Mac's control channel: a tester install (mac.sh beta) moves the guest to the For testers channel with it.
    'opt/wizard/bin/wizard-ctl',
    # First setup ends on exactly the release whose setup page the Mac showed (wizard-ctl update-to).
    'opt/wizard/bin/wizard-update-to',
    # Tailscale up to the release's minimum inside the Mac's WizardOS update (wizard-ctl tailscale-update, try-wizard#461).
    'opt/wizard/bin/wizard-tailscale-update',
    # Messenger on a new Mac (try-wizard#308): installed once at first launch; a Mac already set up gets nothing.
    'etc/systemd/system/wizard-messenger.service',
    # ...and checked again whenever setup.json changes (a Mac whose setup finishes on this boot gets it too).
    'etc/systemd/system/wizard-messenger.path',
    # Apps installed before the Tailscale sign-in trust the tailnet name after it (try-wizard#325): `wizard-apps
    # trust-hosts` at boot and on every App Manager publish.
    'etc/systemd/system/wizard-app-trust.service',
    'etc/systemd/system/wizard-app-trust.path',
    'opt/wizard/bin/wizard-phone-access',
    'opt/wizard/private-access',
    # The Mac window door (wizard-local-proxy.service) with the route generator and units it needs since #98.
    'opt/wizard/local-proxy.conf',
    'opt/wizard/local-proxy-owner.inc',
    'opt/wizard/bin/wizard-local-routes',
    'opt/wizard/bin/wizard-shell-port',
    'opt/wizard/bin/wizard-ux-bridge',
    'etc/systemd/system/wizard-local-proxy.service',
    'etc/systemd/system/wizard-local-routes.service',
    'etc/systemd/system/wizard-local-routes.timer',
    # Copies the routes the moment the App Manager publishes an app, not up to 30 s later.
    'etc/systemd/system/wizard-local-routes.path',
    # A second DNS route next to the Mac's NAT DNS, so image pulls resolve on every Mac (try-wizard#155).
    'etc/systemd/resolved.conf.d/50-wizard-dns.conf',
    # TCP packets small enough for every path through the Mac's NAT, so TLS to Nous works (try-wizard#208).
    'opt/wizard/net',
    'etc/systemd/system/wizard-net-mss.service',
    # Compressed swap in RAM, so a 4 GiB Wizard with its usual apps has room to start chat turns (try-wizard#265).
    'opt/wizard/bin/wizard-zram',
    'etc/systemd/system/wizard-zram.service',
    # The agent runtime may write new agents (the private Tinfoil agent setup makes) into the store (try-wizard#254).
    # It takes effect when the VM restarts at the end of the update; the runtime holds the update's lease meanwhile.
    'etc/systemd/system/wizard-agent-runtime.service.d',
    # Freed space goes back to the Mac's disk.img (try-wizard#377): hourly fstrim, unmasked and enabled on install.
    'etc/systemd/system/fstrim.timer.d/50-wizard-hourly.conf',
    # The Importer's "On this Mac" door (wizard-importer): Hermes and Claude Code on the Mac, bring-* commands only.
    'opt/wizard/bin/wizard-mac-bridge',
    'etc/systemd/system/wizard-mac-bridge.service',
)
# Files only a Mac app's own guest update installs, never the guest image (build-image.sh copies overlay/ whole, and an
# older Mac app may boot a newer image). host-capabilities.json says what this Mac app does for the guest: its own
# calls to owner routes carry the browser boundary's shell token, so the App Manager may turn the boundary on in this
# Mac guest too (wizard-os#133, wizard-app-manager wam/browser_boundary.py mac_host_sends_token).
HOST_UPDATE = GUEST / 'host-update'
HOST_ONLY = ('opt/wizard/host-capabilities.json',)
SKIP_PARTS = {'__pycache__', 'tests', 'testing', '.DS_Store'}


def sha(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def members(rel):
    src = OVERLAY / rel
    if src.is_symlink():
        raise SystemExit('Symlink in guest overlay refused: ' + rel)
    if src.is_file():
        return [rel]
    if not src.is_dir():
        raise SystemExit('Missing guest overlay file: ' + rel)
    out = []
    for p in sorted(src.rglob('*')):
        parts = set(p.relative_to(OVERLAY).parts)
        if parts & SKIP_PARTS or p.suffix == '.pyc':
            continue
        if p.is_symlink():
            raise SystemExit('Symlink in guest overlay refused: ' + str(p.relative_to(OVERLAY)))
        if p.is_file():
            out.append(str(p.relative_to(OVERLAY)))
    return out


def revision():
    try:
        return subprocess.check_output(['git', '-C', str(REPO), 'rev-parse', 'HEAD'], text=True).strip()
    except (OSError, subprocess.CalledProcessError):
        return 'unknown'


def commit_time(rev):
    """Commit time (Unix seconds) of the source the payload is built from, or None. A Mac compares it with the disk's
    (try-wizard#390): a disk built from later code than the app keeps its own files."""
    try:
        out = subprocess.check_output(['git', '-C', str(REPO), 'log', '-1', '--format=%ct', rev], text=True,
                                      stderr=subprocess.DEVNULL).strip()
        return int(out) if out.isdigit() else None
    except (OSError, subprocess.CalledProcessError):
        return None


def build(out, source_rev=None):
    out = Path(out)
    if out.exists():
        shutil.rmtree(out)
    files = {}
    for name in INSTALLER:
        dst = out / 'source/next/guest' / name
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(GUEST / name, dst)
        files['source/next/guest/' + name] = sha(dst)
    for rel in CODE:
        for member in members(rel):
            dst = out / 'overlay' / member
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(OVERLAY / member, dst)
            files['overlay/' + member] = sha(dst)
    for rel in HOST_ONLY:
        src = HOST_UPDATE / rel
        if src.is_symlink() or not src.is_file():
            raise SystemExit('Missing Mac guest update file: ' + rel)
        dst = out / 'overlay' / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)
        files['overlay/' + rel] = sha(dst)
    source = source_rev or revision()
    sources = {'source': source}
    when = commit_time(source)
    if when is not None:
        sources['sourceTime'] = when
    bom = {'schema': 1, 'kind': 'code-only', 'architecture': 'arm64',
           'sources': sources,
           'recipe': 'try-wizard guest files only (setup launcher and Mac window door); no images, no agent changes',
           'files': dict(sorted(files.items()))}
    (out / 'runtime-bom.json').write_text(json.dumps(bom, indent=2, sort_keys=True) + '\n')
    return bom


def main(argv=None):
    p = argparse.ArgumentParser(description='Assemble the code-only guest update a Mac release carries.')
    p.add_argument('--out', type=Path, required=True)
    p.add_argument('--source-rev', help='commit the payload is built from (default: git HEAD)')
    a = p.parse_args(argv)
    bom = build(a.out, a.source_rev)
    size = sum((a.out / f).stat().st_size for f in bom['files'])
    print('Code-only guest update: %d files, %d bytes, source %s' % (len(bom['files']), size, bom['sources']['source']))
    return 0


if __name__ == '__main__':
    sys.exit(main())
