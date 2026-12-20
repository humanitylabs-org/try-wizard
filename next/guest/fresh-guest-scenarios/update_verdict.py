#!/usr/bin/env python3
"""The Mac's WizardOS update verdict (next/mac/Shared/OSUpdateVerdict.swift) for the update-now scenario.

Both are tested against the same update-status answers (next/mac/Tests/OSUpdateVerdict/cases.json:
next/mac/Tests/test_os_update_verdict.py here, Tests/OSUpdateVerdict in Swift), so this reproduces what a Mac decides.

    update_verdict.py finished <update-status.json> <target> <saw_installing 0|1> <quiet seconds>   exit 0 = done
      (quiet seconds: since the last answer that said installing, or since the start before any did)
    update_verdict.py judge <update-status.json> <target> <window /wizard/health code> [<tailscale-update.json>]
      UPDATE_NOW_OK / UPDATE_NOW_FAIL (the last file: wizard-ctl tailscale-update's answer, try-wizard#461)
"""
from __future__ import annotations

import json
import sys

START_GRACE = 180   # OSUpdateVerdict.startGrace: how long "not installing" must hold before it ends the wait (try-wizard#412)
GOOD_RECEIPTS = ("pinned", "drift")   # OSUpdateVerdict.goodReceipts: drift = only informational checks differ


def newer(a: str | None, b: str | None) -> bool:
    def parts(v):
        core = str(v or "").split("-", 1)[0].split(".")
        return tuple(int(x) for x in core) if len(core) == 3 and all(x.isdigit() for x in core) else None
    x, y = parts(a), parts(b)
    return bool(x and y and x > y)


def landed(st: dict, target: str | None) -> bool:
    inst = st.get("installed")
    return isinstance(inst, str) and (inst == target or newer(inst, target or ""))


def finished(st: dict, target: str | None, saw_installing: bool, quiet_for: float) -> bool:
    if st.get("installing") is True:
        return False
    if landed(st, target):
        return True
    if saw_installing and (st.get("failed") is True or st.get("interrupted") is True):
        return True
    return quiet_for >= START_GRACE


def install_problem(st: dict, target: str | None, os_name: str = "WizardOS") -> str | None:
    inst = st.get("installed") if isinstance(st.get("installed"), str) else None
    if st.get("failed") is True or st.get("interrupted") is True or not landed(st, target):
        if isinstance(st.get("failure_reason"), str):
            return f"The installer said: {st['failure_reason']}"
        if st.get("interrupted") is True:
            return "The installer stopped before it finished."
        return f"{os_name} reports {inst or 'no installed release'} instead of {target or 'the new release'}."
    receipt = st.get("receipt")
    if isinstance(receipt, str) and receipt not in GOOD_RECEIPTS:
        return f"Part of the update didn't install (the install read back as {receipt})."
    return None


def tailscale_problem(res) -> str | None:
    """OSUpdateVerdict.tailscaleProblem: only a `failed` answer of the guest's Tailscale step rolls back (try-wizard#461)."""
    if not isinstance(res, dict) or res.get("state") != "failed":
        return None
    why = res.get("reason") if isinstance(res.get("reason"), str) else "no reason given"
    return f"Tailscale didn't come back right after its update: {why[:200]}."


def _load(path: str) -> dict:
    try:
        d = json.load(open(path))
    except (OSError, ValueError):
        return {}
    return d if isinstance(d, dict) else {}


def main(argv: list[str]) -> int:
    if len(argv) == 6 and argv[1] == "finished":
        return 0 if finished(_load(argv[2]), argv[3], argv[4] == "1", float(argv[5])) else 1
    if len(argv) in (5, 6) and argv[1] == "judge":
        st, target, health = _load(argv[2]), argv[3], argv[4]
        tailscale = _load(argv[5]) if len(argv) == 6 else None
        if not st:
            why = "no update-status answer"
        elif st.get("installing"):
            why = "still installing after 45 minutes"
        else:
            why = install_problem(st, target) or tailscale_problem(tailscale)
            if not why and health != "200":
                why = f"installed, but the Wizard window didn't answer ({health})"
        print(f"UPDATE_NOW_{'FAIL: ' + why if why else 'OK'}: installed {st.get('installed')} receipt {st.get('receipt')} "
              f"target {target} health {health}")
        return 1 if why else 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
