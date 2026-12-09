"""The Mac app's update bar can be shown by the page as a notification (Jan, 7 Dec 2026; wizard-ux core/notify.js).

Source checks, like test_window_titlebar_inset.py: the bridge methods exist, the bar steps aside only while the page
claims the notice, every new document starts without that claim, and the status object carries the bar's notice.
"""
import re
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]
MAIN = (MAC / "App/main.swift").read_text()
UPD = (MAC / "App/WizardUpdater.swift").read_text()
STATUS = (MAC / "Shared/AppUpdateStatus.swift").read_text()


class NoticeToPage(unittest.TestCase):
    def test_bridge_offers_the_notice_methods(self):
        for m in ("updates.notices", "updates.action", "updates.later", "updates.dismiss"):
            self.assertIn(f'case "{m}"', MAIN)
        self.assertIn('updater.pageNotices = (params["on"] as? Bool) == true', MAIN)

    def test_bar_shows_only_while_no_page_claims_it(self):
        self.assertIn("let shown = noticeOn && !pageNotices", UPD)
        # A quiet state (first setup's own progress bar covers it) is no notice: no bar and nothing for the page.
        self.assertIn("noticeOn = !quiet; applyNotice()", UPD)
        self.assertIn("var notice: [String: Any]? {", UPD)
        self.assertIn("guard noticeOn else { return nil }", UPD)
        # Nothing else unhides the bar behind the page's back.
        self.assertIsNone(re.search(r"view\.isHidden = false", UPD))

    def test_every_new_document_starts_with_the_bar(self):
        commit = MAIN[MAIN.index("func webView(_ webView: WKWebView, didCommit"):][:600]
        self.assertIn("WizardUpdater.shared.pageLoadStarted()", commit)
        self.assertIn("func pageLoadStarted() { pageNotices = false }", UPD)

    def test_page_buttons_keep_the_bar_guards(self):
        self.assertIn("guard noticeOn, !action.isHidden, action.isEnabled else { return status }", UPD)
        self.assertIn("guard noticeOn, !later.isHidden, later.isEnabled else { return status }", UPD)

    def test_dismiss_is_later_when_offered_and_closing_tells_the_page(self):
        self.assertIn("if noticeOn, !later.isHidden, later.isEnabled { laterPressed() } else if noticeOn, !preparing { hideNotice() }", UPD)
        self.assertIn("@objc private func hideNotice() { noticeOn = false; applyNotice(); publishStatus();", UPD)

    def test_notice_checks_read_the_notice_not_the_view(self):
        # "Is there a notice" must not depend on whether the bar is visible: the page may be holding it.
        for line in UPD.splitlines():
            if "view.isHidden" in line and "isHidden =" not in line:
                self.assertIn('"visible": !view.isHidden', line)

    def test_status_carries_the_notice_only_when_there_is_one(self):
        self.assertIn("notice: [String: Any]? = nil", STATUS)
        self.assertIn('if let notice { object["notice"] = notice }', STATUS)
        self.assertIn("notice: notice, urgent: incomingCritical)", UPD)


if __name__ == "__main__":
    unittest.main()
