#!/usr/bin/env python3
"""Source contract for wizard-os#1672 in Host/OSUpdates.swift: WizardOS updates install overnight on every channel.

CI never compiles next/mac/Host, so these pin the shape:
  a. For testers no longer installs at any hour: no tester cadence, no "Not now" 3-hour postpone, the same night,
     power and idle rules as everyone (Mac time is the owner's own clock);
  b. outside the night (01:00-05:00) nothing asks the App Manager at all;
  c. Ask me installs only the night its owner said Tonight: the App Manager's `update-check` answers `tonight: true`
     (wizard-app-manager updates.apply_if_auto), and both the check and the heads-up accept it beside Automatic.
"""
import re
import unittest
from pathlib import Path

SRC = (Path(__file__).resolve().parents[1] / "Host" / "OSUpdates.swift").read_text()
CTL = (Path(__file__).resolve().parents[2] / "guest" / "overlay" / "opt" / "wizard" / "bin" / "wizard-ctl").read_text()


def body(name: str) -> str:
    """The text of `func <name>(` up to the next func at the same indentation."""
    m = re.search(r"\n    (?:private |static )*func " + re.escape(name) + r"\(", SRC)
    assert m, name
    nxt = re.search(r"\n    (?:private |static |@\w+ )*(?:func|var|let) ", SRC[m.end():])
    return SRC[m.start(): m.end() + (nxt.start() if nxt else len(SRC))]


class TestersAtNight(unittest.TestCase):
    def test_no_any_hour_path_for_testers(self):
        for gone in ("testerEvery", "testerPostpone", "postponedUntil", "private var tester", "tester: Bool"):
            self.assertNotIn(gone, SRC)
        self.assertNotIn("Not now", CTL)

    def test_everyone_waits_for_the_night_power_and_idle(self):
        tick = body("autoTick")
        self.assertIn("guard Self.atNight(now) else { return }", tick)   # nothing is asked outside the night
        self.assertIn("guard self.mayCheck(Date()) else { return }", tick)
        self.assertIn('if let why = Self.notNow() { self.skipLog("not now (\\(why))"); return }', tick)
        may = body("mayCheck")
        self.assertIn("Self.atNight(now) && Self.atNight(now.addingTimeInterval(Self.headsUpLead + 60))", may)
        self.assertIn("postponedNight != Self.nightKey(now)", may)
        self.assertIn("|| Self.appRecording || !Self.onACPower", body("headsUpTick"))

    def test_not_tonight_is_the_only_postpone(self):
        self.assertIn("self.postponedNight = Self.nightKey(Date())", SRC)


class AskMeTonight(unittest.TestCase):
    def test_tonight_counts_like_automatic(self):
        self.assertIn('st["mode"] as? String == "auto" || st["tonight"] as? Bool == true', body("allowed"))
        self.assertIn('guard Self.allowed(st), st["due"] as? Bool == true', body("autoTick"))
        self.assertIn('guard self.blocked == nil, Self.allowed(st), st["due"] as? Bool == true', body("headsUpTick"))
        self.assertNotIn('st["mode"] as? String == "auto", st["due"]', SRC)

    def test_the_guest_check_and_install_are_the_app_managers_tonight_aware_ones(self):
        self.assertIn("update-check) owner_wam --apply-if-auto --check ;;", CTL)
        self.assertIn("update-auto) owner_wam --apply-if-auto $(anyway) ;;", CTL)


if __name__ == "__main__":
    unittest.main()
