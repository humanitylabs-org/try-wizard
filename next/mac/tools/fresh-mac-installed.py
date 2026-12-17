#!/usr/bin/env python3
"""Which apps the window shows as installed (Fresh Mac check, try-wizard#419 and #425).

Reads the answer of the window's GET /wizard-os-home/store-data/wizard/v1/installed-apps on stdin and prints the
installed app ids on one line, separated by spaces. Wizard UX answers {"architecture", "wam": [...], "shell": [...],
"complete", "unavailable"}: "shell" is what the window shows, "wam" is what the App Manager reports. Older answers were
a bare list or a list under apps/items/installed/data. An answer in no shape this reads exits 3 (a test fault, never
"nothing is installed").
"""
import json
import sys

LIST_KEYS = ('shell', 'wam', 'apps', 'items', 'installed', 'data')
NOT_INSTALLED = ('installing', 'failed', 'error', 'removing')   # listed, but not (or no longer) installed


def installed_ids(answer):
    """The installed app ids in the answer, or None when it has no list this reads."""
    items = answer if isinstance(answer, list) else None
    if isinstance(answer, dict):
        items = next((answer[k] for k in LIST_KEYS if isinstance(answer.get(k), list)), None)
    if items is None:
        return None
    ids = []
    for a in items:
        if isinstance(a, dict) and str(a.get('status') or '').lower() in NOT_INSTALLED:
            continue
        i = (a.get('id') or a.get('app_id') or a.get('appId') or '') if isinstance(a, dict) else a
        if i and str(i) not in ids:
            ids.append(str(i))
    return ids


def main():
    try:
        ids = installed_ids(json.load(sys.stdin))
    except ValueError:
        ids = None
    if ids is None:
        print('shape')
        return 3
    print(' '.join(ids))
    return 0


if __name__ == '__main__':
    sys.exit(main())
