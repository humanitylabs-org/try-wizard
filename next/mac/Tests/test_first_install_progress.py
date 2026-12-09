#!/usr/bin/env python3
"""try-wizard#328: a fresh Mac install shows one bar, with the time left, from Install to the first setup page.

The bar's arithmetic (stages, measured speeds, never going back, never standing still) is tested by the XCTest in
Tests/FirstInstallProgress and the part hand-over by Tests/OSDownload; this checks the app is wired to them.
"""
import pathlib
import unittest

MAC = pathlib.Path(__file__).resolve().parents[1]
MAIN = (MAC / 'App/main.swift').read_text()


def body(signature):
    start = MAIN.index(signature)
    left = MAIN.index('{', start)
    depth, i = 1, left + 1
    while depth:
        depth += (MAIN[i] == '{') - (MAIN[i] == '}')
        i += 1
    return MAIN[start:i]


class FirstInstallProgress(unittest.TestCase):
    def test_unpack_starts_with_the_first_part(self):
        install = body('    func install() {')
        # tar starts before the download, and each checked part is queued for it.
        self.assertLess(install.index('self.unpack(parts, total: archiveBytes, picked: nil)'), install.index('dl.start()'))
        self.assertIn('parts.close(error)', install)
        self.assertIn('parts.close(nil)', install)
        unpack = body('    private func unpack(_ parts: PartQueue, total: Int64, picked first: URL?) -> Bool')
        self.assertIn('switch parts.wait(index)', unpack)
        self.assertIn('self.progress?.unpack(fed, busySeconds: busy)', unpack)
        # A failed unpack stops the rest of the download.
        self.assertIn('self.download?.cancel()', body('    private func completeTar(error: Error?)'))

    def test_check_shows_how_far_it_is(self):
        complete = body('    private func completeTar(error: Error?)')
        self.assertIn('self.progress?.check(done, total: total)', complete)
        self.assertNotIn('"Setting up \\(WizardOSName.text) on this Mac…"', complete)
        self.assertIn('progress: progress', body('    static func finish(_ staging: URL'))

    def test_one_bar_through_upgrade_and_start(self):
        flow = body('    func installOnThisMac()')
        self.assertIn('beginFirstInstall()', flow)
        self.assertIn('self.firstInstall?.enter(.upgrade, now: upgradeAt)', flow)
        self.assertIn('self.firstInstall?.enter(.start)', flow)
        self.assertIn('p.enter(.upgrade); controller.showFirstInstall(text)', MAIN)
        connect = body('    func connectLocal()')
        self.assertIn('p.enter(.start); self.showFirstInstall(line)', connect)
        self.assertEqual(connect.count('self.endFirstInstall(reachedSetup: false)'), 2)
        self.assertIn('endFirstInstall(reachedSetup: true)', body('    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!)'))
        picked = body('    @objc func chooseOSFile()')
        self.assertIn('self.beginFirstInstall()', picked)

    def test_only_the_bar_no_minutes_left(self):
        # Miguel, 8 Dec: 'About 7 min left' for a 2 min install; the native bar alone. The setup page (try-wizard#376)
        # says what happens and estimates the time left from the bar's real pace.
        show = body('    func showFirstInstall(_ line: String? = nil)')
        self.assertNotIn('timeLeftText', show)
        self.assertNotIn('timeLeftText', body('    private func tickFirstInstall()'))
        push = body('    func pushEarlyInstall()')
        self.assertIn('early.install = (p.fraction(), held ? Self.firstSetupUpdateLine(p) : Self.stageWords(p.stage))', push)
        # Except while the Host's first-setup WizardOS update holds setup (Miguel, 8 Dec: 10+ min on "Updating WizardOS"
        # with no estimate): the Host's journal phase gives an honest time left, and the bar counts it (heldSeconds).
        line = body('    static func firstSetupUpdateLine(_ p: WizardFirstInstall')
        self.assertIn('WizardFirstInstall.osUpdateLeft(journal: journal ?? WizardUpdate.json(osUpdateJournalURL), now: now)', line)
        self.assertIn('p.heldSeconds = left', line)
        self.assertIn('WizardFirstInstall.timeLeft(left)', line)
        self.assertIn('"Checking for a \\(name) update"', line)
        self.assertIn('if !held { p.heldSeconds = 0 }', push)
        wait = body('    private func waitForTesterUpdate(_ generation: UUID)')
        self.assertIn('self.firstInstallLine = Self.firstSetupUpdateLine(p)', wait)
        host = (MAC / 'Host/OSUpdates.swift').read_text()
        self.assertIn('save(["phase": p, "phaseAt": Date().timeIntervalSince1970])', host)
        self.assertIn('progress: p.fraction()', show)
        self.assertIn('Timer.scheduledTimer(withTimeInterval: 1, repeats: true)', show)
        tick = body('    private func tickFirstInstall()')
        self.assertIn('title.stringValue == Self.firstInstallTitle', tick)

    def test_stage_times_are_logged(self):
        end = body('    func endFirstInstall(reachedSetup: Bool)')
        self.assertIn('first-install.json', end)

    def test_shared_file_is_built_and_tested(self):
        build = (MAC / 'build.sh').read_text()
        app_line = next(l for l in build.splitlines() if 'App/main.swift' in l and 'SWIFTC' in l)
        self.assertIn('Shared/FirstInstallProgress.swift', app_line)
        pkg = (MAC / 'Package.swift').read_text()
        self.assertIn('sources: ["FirstInstallProgress.swift"]', pkg)
        self.assertIn('path: "Tests/FirstInstallProgress"', pkg)


if __name__ == '__main__':
    unittest.main()
