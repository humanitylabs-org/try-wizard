#!/usr/bin/env python3
"""try-wizard#266: the Mac disk built from today's WizardOS failed in its build VM.

wizard-net-mss.service (try-wizard#208) runs /usr/sbin/nft, but the image's Dockerfile never installed nftables, so
the MSS clamp never loaded. Behind the Mac's NAT the build VM's TLS to raw.githubusercontent.com then hung (curl
exit 35, five tries over six minutes) and os.sh failed. A shipped disk would have had the same black hole.
"""
import re
import subprocess
import unittest
from pathlib import Path

GUEST = Path(__file__).resolve().parents[1]
UNITS = GUEST / "overlay/etc/systemd/system"
# Binaries the overlay's units run that a Debian package (not the overlay itself) provides.
PACKAGE_OF = {"/usr/sbin/nft": "nftables", "/usr/sbin/iptables": "iptables", "/usr/bin/socat": "socat",
              "/usr/bin/bindfs": "bindfs", "/usr/bin/python3": "python3", "/usr/sbin/ip": "iproute2",
              "/sbin/ip": "iproute2", "/usr/sbin/nginx": "nginx"}


def dockerfile_packages():
    text = (GUEST / "Dockerfile").read_text()
    m = re.search(r"apt-get install -y --no-install-recommends(.*?)&&", text, re.S)
    assert m, "Dockerfile apt-get install line"
    return set(m.group(1).replace("\\", " ").split())


class ImagePackages(unittest.TestCase):
    def test_dockerfile_installs_nftables_for_the_mss_clamp(self):
        self.assertIn("ExecStart=/usr/sbin/nft", (UNITS / "wizard-net-mss.service").read_text())
        self.assertIn("nftables", dockerfile_packages())

    def test_every_packaged_binary_a_unit_runs_is_installed(self):
        packages = dockerfile_packages()
        for unit in sorted(UNITS.glob("*.service")):
            for line in unit.read_text().splitlines():
                m = re.match(r"Exec(?:Start|StartPre|StartPost|Stop|Reload)=[-@+!:]*(\S+)", line)
                if m and m.group(1) in PACKAGE_OF:
                    self.assertIn(PACKAGE_OF[m.group(1)], packages, "%s runs %s" % (unit.name, m.group(1)))

    def test_provision_stops_at_once_when_the_clamp_is_not_running(self):
        src = (GUEST / "overlay/opt/wizard/bin/wizard-provision").read_text()
        check = src.index("systemctl is-active -q wizard-net-mss.service || fail")
        self.assertLess(check, src.index('curl -fsSL "$OS_SH_URL"'))


    def test_the_mac_window_door_is_installed_and_on(self):
        # The 0.6.0 disk booted with its front door up but nothing behind vsock 8923: no nginx, and
        # wizard-local-proxy (window.sock) was never enabled; the October disks got both from their Mac stack.
        self.assertIn("nginx", dockerfile_packages())
        build = (GUEST / "build-image.sh").read_text()
        enabled = build[build.index("for u in systemd-networkd"):build.index("systemctl enable $u")]
        for unit in ("wizard-ux-bridge", "wizard-local-proxy", "wizard-local-routes.path", "wizard-local-routes.timer"):
            self.assertIn(unit, enabled.replace(";", " ").split())
        masked = build[build.index("for u in apt-daily.timer"):build.index("systemctl mask $u")]
        self.assertIn("nginx.service", masked.replace(";", " ").split(), "Debian's own nginx site would take port 80 from Runtipi")
        for unit in ("wizard-local-proxy.service", "wizard-local-routes.service"):
            self.assertIn("ConditionKernelCommandLine=!wizard.provision=1", (UNITS / unit).read_text())

    def test_freed_space_goes_back_to_the_mac_every_hour(self):
        # try-wizard#377: the image masked fstrim.timer and / has no `discard`, so nothing ever sent TRIM and the
        # Mac's sparse disk.img only grew. The timer is enabled, never masked, and runs hourly instead of weekly.
        build = (GUEST / "build-image.sh").read_text()
        enabled = build[build.index("for u in systemd-networkd"):build.index("systemctl enable $u")]
        self.assertIn("fstrim.timer", enabled.replace(";", " ").split())
        masked = build[build.index("for u in apt-daily.timer"):build.index("systemctl mask $u")]
        self.assertNotIn("fstrim.timer", masked.replace(";", " ").split())
        drop_in = (UNITS / "fstrim.timer.d/50-wizard-hourly.conf").read_text().splitlines()
        timer = [l for l in drop_in if l and not l.startswith("#")]
        self.assertEqual(timer[0], "[Timer]")
        # An empty OnCalendar= first clears Debian's weekly schedule; without it the timer would run on both.
        self.assertEqual(timer[1:3], ["OnCalendar=", "OnCalendar=hourly"])
        self.assertIn("Persistent=true", timer)
        self.assertNotIn("discard", (GUEST / "overlay/etc/fstab").read_text())

    def test_the_build_scripts_parse(self):
        # build-image.sh runs its chroot steps inside one single-quoted `sh -c '...'`: an apostrophe in a comment
        # there ("Debian's") ended the quote and the disk build died at once with a syntax error (run 47549894373).
        for script in sorted(GUEST.glob("*.sh")):
            with self.subTest(script=script.name):
                run = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
                self.assertEqual(run.returncode, 0, run.stderr)


if __name__ == "__main__":
    unittest.main()
