#!/usr/bin/env python3
"""A fresh install gets this app's guest code before its first boot (try-wizard#137).

A new Mac downloads the published WizardOS disk (os/latest.json, still the 16 Oct 0.4.0 disk), while the app
bundle carries newer guest code (Contents/Resources/GuestUpdate, try-wizard#133). The bundled update used to run
only after an app update, so a fresh install booted the old setup page. Now the installer marks the new disk and the
first start applies the bundled update once, through the same stopped-disk snapshot and rollback as an app update.
"""
import sys
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]


def block(src, start, end):
    a = src.index(start)
    return src[a:src.index(end, a)]


class FreshInstallGuestUpdateTests(unittest.TestCase):
    def setUp(self):
        self.updater = (MAC / 'App/WizardUpdater.swift').read_text()
        self.main = (MAC / 'App/main.swift').read_text()
        self.fresh = block(self.updater, 'func admitFreshGuestUpdate() -> FreshGuestOutcome', '    @objc func checkForUpdates')

    def test_installer_marks_the_new_disk_and_applies_before_first_start(self):
        done = block(self.main, 'installer.onDone = {', 'installer.install()')
        mark = done.index('WizardUpdater.markFreshInstall(unpackedDisk: self.installer.unpackedDisk)')
        admit = done.index('switch WizardUpdater.shared.admitFreshGuestUpdate() {')
        start = done.index('HostControl.send("start")')
        self.assertLess(mark, admit)
        self.assertLess(admit, start)

    def test_a_later_start_finishes_a_pending_fresh_update(self):
        begin = block(self.main, '    func begin() {', '    // MARK: Wizard UX')
        legacy = begin.index('admitLegacyBootstrap()')
        fresh = begin.index('guard WizardUpdater.shared.admitFreshGuestUpdate() != .activating else { return }')
        self.assertLess(legacy, fresh)
        self.assertLess(fresh, begin.index('connectLocal()'))

    def test_marker_is_bound_to_the_installed_disk_and_used_once(self):
        mark = block(self.updater, 'static func markFreshInstall(', 'func admitFreshGuestUpdate')
        self.assertIn('WizardDiskIdentity.read(WizardShared.osDir.appendingPathComponent("disk.img"))', mark)
        self.assertIn('WizardFreshGuestCode.freshMarker(diskInPlace: identity, unpackedDisk: unpackedDisk)', mark)
        self.assertIn('marker["diskIdentity"] as? String == WizardShared.diskIdentity', self.fresh)
        # Marked attempted before anything runs, so a failed try never loops.
        self.assertLess(self.fresh.index('marker["state"] = "attempted"'), self.fresh.index('WizardGuestActivation.shared.activate()'))

    def test_only_a_stopped_disk_and_a_build_that_carries_guest_code(self):
        self.assertLess(self.fresh.index('!HostControl.isRunning, !HostControl.hasForeignRunner'),
                        self.fresh.index('marker["state"] = "attempted"'))
        self.assertIn('release.guestPatch == "mac-stack-v1"', self.fresh)
        self.assertIn('FileManager.default.fileExists(atPath: Self.bundledGuestBOM.path)', self.fresh)
        self.assertIn('Contents/Resources/GuestUpdate/runtime-bom.json', self.updater)
        self.assertIn('try release.validate(Bundle.main.bundleURL)', self.fresh)

    def test_same_rollback_path_as_an_app_update(self):
        snap = self.fresh.index('try WizardGuestActivation.snapshotStoppedDisk()')
        journal = self.fresh.index('WizardUpdate.journal)')
        self.assertLess(snap, journal)
        self.assertIn('"applyGuest": true', self.fresh)
        self.assertIn('"phase": "installing"', self.fresh)
        # Never the legacy-cold path: that one is for 0.6.1-era disks and asks the owner first.
        self.assertNotIn('legacy-cold', self.fresh)
        self.assertNotIn('NSAlert', self.fresh)

    def test_failure_carries_on_with_the_downloaded_disk(self):
        done = block(self.fresh, 'WizardGuestActivation.shared.onDone', 'WizardGuestActivation.shared.activate()')
        self.assertIn('self.onGuestFinished()', done)
        self.assertNotIn('onActivationStatus(error', done)
        self.assertIn('removeItem(at: WizardGuestActivation.backup)', done)
        self.assertIn('WizardRollbackCleanup.start()', done)


    def test_a_disk_that_already_carries_this_code_skips_it(self):
        # try-wizard#390: no snapshot, lease or maintenance boot when the disk that boots was built from this code (or newer).
        skip = self.fresh.index('if let verdict = Self.diskCarriesBundledGuest(marker: marker) {')
        self.assertLess(self.fresh.index('marker["state"] = "attempted"'), skip)
        self.assertLess(skip, self.fresh.index('leaseFD = open('))
        self.assertLess(skip, self.fresh.index('WizardGuestActivation.snapshotStoppedDisk()'))
        branch = block(self.fresh, 'if let verdict = Self.diskCarriesBundledGuest(marker: marker) {', 'leaseFD = open(')
        # The receipt names this release and disk, so the hand-install check (try-wizard#162) doesn't run it later.
        self.assertIn('"releaseID": release.releaseID, "diskIdentity": WizardShared.diskIdentity', branch)
        self.assertIn('appendingPathComponent("guest-receipt.json")', branch)
        self.assertIn('marker["state"] = "skipped"', branch)
        self.assertIn('ownership.release()', branch)
        self.assertIn('return .skipped(verdict)', branch)
        rule = block(self.updater, 'static func diskCarriesBundledGuest(', 'static func feedPredictsSkip(')
        self.assertIn('WizardShared.osDir.appendingPathComponent("manifest.json")', rule)
        # The manifest speaks only for the disk this install unpacked and put in place (Tests/FreshGuestCode).
        self.assertIn('marker: marker, diskInPlace: WizardDiskIdentity.read(WizardShared.osDir.appendingPathComponent("disk.img"))', rule)
        self.assertIn('Shared/FreshGuestCode.swift', (MAC / 'build.sh').read_text())

    def test_the_installer_ties_the_manifest_to_the_disk_it_unpacked(self):
        # A reinstall on the same stack keeps the existing disk but moves in the new manifest.json: finish() answers
        # nil then, so the marker gets no manifestDisk and the bundled update runs as before.
        finish = block(self.main, '    static func finish(_ staging: URL', '\n// MARK: - Wizard Host')
        self.assertIn('-> String? {', finish)
        self.assertIn('var unpacked = WizardDiskIdentity.read(disk)', finish)
        kept = block(finish, 'if stack(dest) == stack(staging) {', '} else {')
        self.assertIn('unpacked = nil', kept)
        self.assertIn('WizardDiskIdentity.read(dest.appendingPathComponent("disk.img")) == unpacked ? unpacked : nil', finish)
        self.assertIn('if case .success(let unpacked) = r { self.unpackedDisk = unpacked }', self.main)
        self.assertEqual(self.main.count('diskBefore = WizardDiskIdentity.read(Self.diskURL); unpackedDisk = nil'), 2)

    def test_one_decision_drives_the_update_the_bar_and_the_log(self):
        done = block(self.main, 'installer.onDone = {', 'installer.install()')
        decide = block(done, 'switch WizardUpdater.shared.admitFreshGuestUpdate() {', 'HostControl.send("start")')
        self.assertIn('case .activating:\n                    self.firstInstall?.skipUpgrade(false)', decide)
        self.assertIn('self.firstInstall?.enter(.upgrade, now: upgradeAt)', decide)
        self.assertIn('case .skipped: self.firstInstall?.skipUpgrade()', decide)
        self.assertIn('case .notRun: self.firstInstall?.skipUpgrade(note: "not run")', decide)
        self.assertNotIn('diskCarriesBundledGuest', done)
        # Before the download the feed only predicts it, and only on a Mac with no disk yet (that disk is the one that boots).
        feed = block(self.main, 'installer.onFeed = { [weak self] feed in', 'installer.onProgress')
        self.assertIn('guard let self, !self.installer.hadDiskBefore else { return }', feed)
        self.assertIn('self.firstInstall?.skipUpgrade(WizardUpdater.feedPredictsSkip(feed))', feed)
        self.assertIn('self.onFeed?((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])', self.main)
        # The log of a finished install says "skipped" for the upgrade (stageLog, Tests/FirstInstallProgress).
        self.assertIn('let took = p.stageLog()', self.main)

if __name__ == '__main__':
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
