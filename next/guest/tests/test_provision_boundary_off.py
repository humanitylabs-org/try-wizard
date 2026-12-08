#!/usr/bin/env python3
"""wizard-os#133 on the Mac guest.

1. The setup page sends the box's shell token on its owner calls when the box has one, so it keeps working on a guest
   where the browser boundary is on (`wam browser-boundary on`), and sends nothing when there is no token.
2. A new Linux box starts with the browser boundary on (wizard-app-manager#957). The Mac app's own calls into the guest
   (the update lease on /wizard/v1/maintenance) don't carry the token yet, so the guest build installs with
   WIZARD_BROWSER_BOUNDARY=0 until they do. `wam browser-boundary on` in the guest still turns it on.
"""
import asyncio
import importlib.util
import tempfile
from pathlib import Path

GUEST = Path(__file__).resolve().parents[1]
SRC = (GUEST / "overlay/opt/wizard/bin/wizard-provision").read_text()


def test_guest_build_installs_with_the_boundary_off():
    runs = [l for l in SRC.splitlines() if ("bash /tmp/os.sh" in l or "wizard-app-manager/install.sh" in l)
            and not l.lstrip().startswith("#")]
    assert len(runs) == 2, runs
    for line in runs:
        assert "WIZARD_BROWSER_BOUNDARY=0" in line, line


def main() -> None:
    # The setup page's shell-token check moved with the page (humanitylabs-org/wizard-setup tests/test_shell_token.py).
    test_guest_build_installs_with_the_boundary_off()
    print("ok: the Mac guest build installs with the boundary off")


if __name__ == "__main__":
    main()
