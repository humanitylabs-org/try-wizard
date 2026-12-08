#!/usr/bin/env python3
"""Every Mac setup page is a title, one short line and its buttons (try-wizard#327, Miguel 7 Dec: "onboarding has far
too many words"). Longer words sit under a small More (`<details class="more">`), and the phone step is Get the app +
Connect, nothing else. The browser proof (word counts per page and per Tailscale state) is in the PR; these checks keep
the page from growing its paragraphs back."""

from pathlib import Path
import re
import unittest

REPOSITORY = Path(__file__).resolve().parents[3]
PAGE = (REPOSITORY / "next/guest/overlay/opt/wizard/setup/static/index.html").read_text()
MAC = (REPOSITORY / "next/mac/App/main.swift").read_text()


def words(html: str) -> int:
    return len(re.sub(r"<[^>]+>", " ", html).split())


def section(step: str) -> str:
    match = re.search(r'<section data-step="%s"[^>]*>(.*?)</section>' % re.escape(step), PAGE, re.S)
    assert match, step
    return match.group(1)


def outside_more(html: str) -> str:
    return re.sub(r'<details class="more">.*?</details>', "", html, flags=re.S)


class ShortSetupPages(unittest.TestCase):
    def test_every_lead_is_one_short_line(self) -> None:
        leads = re.findall(r'<p class="lead[^"]*"[^>]*>(.*?)</p>', PAGE, re.S)
        self.assertTrue(leads)
        for lead in leads:
            self.assertLessEqual(words(lead), 12, lead)
        for line in re.findall(r"\$\('#lead2'\)\.textContent = on\s*\? '([^']*)'\s*: '([^']*)'", PAGE)[0]:
            self.assertLessEqual(len(line.split()), 12, line)

    def test_notes_outside_more_stay_short(self) -> None:
        for step in ("1", "2", "3", "bring", "4", "5"):
            for note in re.findall(r'<p class="note[^"]*"[^>]*>(.*?)</p>', outside_more(section(step)), re.S):
                self.assertLessEqual(words(note), 12, f"step {step}: {note}")

    def test_phone_step_is_get_the_app_and_connect(self) -> None:
        phone = section("4")
        self.assertNotIn('class="lead"', phone, "the phone step has no explanation paragraph")
        self.assertEqual(re.findall(r'<p class="stepno">(.*?)</p>', phone), ["1 · Get the app", "2 · Connect"])
        # The Android install help is under More; the QR stays in view.
        self.assertRegex(phone, r'id="apkQr".*?<details class="more"><summary>More</summary><p>Scan with your Android')
        self.assertIn("brief: true", PAGE, "the shared phone-connect component shows one short line per state")

    def test_longer_words_are_kept_under_more(self) -> None:
        self.assertRegex(section("2"), r'<details class="more"><summary>More</summary><p>Make one under API Keys')
        # The first message is always in view and editable, never under More (Miguel, 8 Dec).
        self.assertNotIn('<details', section("5"))
        self.assertIn('<label class="firstlabel" for="firstTask">Your first message:</label>', section("5"))
        self.assertRegex(section("5"), r'<textarea class="bubble firsttask" id="firstTask"')

    def test_mac_window_screens_are_short(self) -> None:
        for text in ("Run it on this Mac, or connect to a Wizard on another computer.",
                     "Downloading \\(WizardOSName.text). This happens once.",
                     "Starting \\(WizardOSName.text). If macOS asks about a folder, click Allow."):
            self.assertIn(text, MAC)
        for gone in ("a small Linux computer just for your Wizard", "Open this shared folder in Finder",
                     "Wizard is your own AI with its own computer"):
            self.assertNotIn(gone, MAC)


if __name__ == "__main__":
    unittest.main(verbosity=2)
