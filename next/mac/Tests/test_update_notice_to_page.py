"""The Mac app's update notice: a small card over the page (try-wizard#482), or the page's own notification while the page
claims it (Jan, 7 Dec 2026; wizard-ux core/notify.js).

Source checks for the wiring, like test_window_titlebar_inset.py; on macOS the card itself runs in a real window over a
real WKWebView (Tests/UpdateCard).
"""
import platform
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]
MAIN = (MAC / "App/main.swift").read_text()
UPD = (MAC / "App/WizardUpdater.swift").read_text()
CARD = (MAC / "App/WizardUpdateCard.swift").read_text()
STATUS = (MAC / "Shared/AppUpdateStatus.swift").read_text()


class NoticeToPage(unittest.TestCase):
    def test_bridge_offers_the_notice_methods(self):
        for m in ("updates.notices", "updates.action", "updates.later", "updates.dismiss"):
            self.assertIn(f'case "{m}"', MAIN)
        self.assertIn('updater.pageNotices = (params["on"] as? Bool) == true', MAIN)

    def test_the_page_keeps_the_whole_window(self):
        layout = MAIN[MAIN.index("for v in [web, overlay] {"):][:700]
        self.assertIn("v.topAnchor.constraint(equalTo: root.topAnchor)", layout)
        # The card goes in after everything it lies over.
        self.assertGreater(MAIN.index("WizardUpdater.shared.attach(to: root)"), MAIN.index("root.addSubview(dragView)"))
        self.assertIn("App/WizardUpdateCard.swift", (MAC / "build.sh").read_text())

    def test_the_apps_own_screens_make_room_for_the_card(self):
        self.assertIn("overlay.onCover = { [weak self] in card.pageCovered = $0;", MAIN)
        self.assertIn("self?.stackTop?.constant = max(24, (bottom > 0 ? bottom : card.bottomEdge) + 12)", MAIN)

    def test_card_shows_only_while_no_page_claims_it(self):
        self.assertIn("isHidden = !noticeOn || grace != nil || (pageNotices && !pageCovered)", CARD)
        # A quiet state (first setup's own progress bar covers it) is no notice: no card and nothing for the page.
        self.assertIn("noticeOn = !quiet\n", UPD)
        self.assertIn("var notice: [String: Any]? {", UPD)
        self.assertIn("guard noticeOn else { return nil }", UPD)
        # Nothing else unhides the card behind the page's back.
        self.assertIsNone(re.search(r"view\.isHidden = false", UPD))

    def test_every_new_document_starts_without_the_claim(self):
        commit = MAIN[MAIN.index("func webView(_ webView: WKWebView, didCommit"):][:600]
        self.assertIn("WizardUpdater.shared.view.pageLoadStarted()", commit)

    def test_page_buttons_keep_the_card_guards(self):
        self.assertIn("guard noticeOn, !action.isHidden, action.isEnabled else { return status }", UPD)
        self.assertIn("guard noticeOn, !later.isHidden, later.isEnabled else { return status }", UPD)

    def test_dismiss_is_later_when_offered_and_closing_tells_the_page(self):
        self.assertIn("if noticeOn, !later.isHidden, later.isEnabled { laterPressed() } else if noticeOn, !preparing { hideNotice() }", UPD)
        self.assertIn("@objc private func hideNotice() { noticeOn = false; publishStatus();", UPD)

    def test_notice_checks_read_the_notice_not_the_view(self):
        # "Is there a notice" must not depend on whether the card is visible: the page may be holding it.
        for line in UPD.splitlines():
            if "view.isHidden" in line and "isHidden =" not in line:
                self.assertIn('"visible": !view.isHidden', line)

    def test_status_carries_the_notice_only_when_there_is_one(self):
        self.assertIn("notice: [String: Any]? = nil", STATUS)
        self.assertIn('if let notice { object["notice"] = notice }', STATUS)
        self.assertIn("notice: notice, urgent: incomingCritical)", UPD)


@unittest.skipUnless(platform.system() == "Darwin" and shutil.which("xcrun"), "a real window needs macOS")
class RealCard(unittest.TestCase):
    def test_card_in_a_window(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "update-card"
            build = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", str(MAC / "App/WizardUpdateCard.swift"),
                                    str(MAC / "Tests/UpdateCard/main.swift"), "-framework", "AppKit", "-framework", "WebKit",
                                    "-o", str(binary)], capture_output=True, text=True, timeout=600)
            self.assertEqual(build.returncode, 0, build.stderr[-3000:])
            run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=120)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr[-2000:])
        self.assertIn("UPDATE_CARD_OK", run.stdout)


if __name__ == "__main__":
    unittest.main()
