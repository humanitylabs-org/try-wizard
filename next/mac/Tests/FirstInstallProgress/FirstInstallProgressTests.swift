import XCTest
@testable import WizardFirstInstallProgress

/// try-wizard#328: one bar from Install to the first setup page, with an honest time left, that never stands still.
final class FirstInstallProgressTests: XCTestCase {
    let gb: Int64 = 1_000_000_000
    let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
    func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    /// The 0.6.0 feed: 3.34 GB in 250 MiB parts that unpack into 12.26 GB.
    func feed() -> WizardFirstInstall {
        let p = WizardFirstInstall(now: t0)
        p.sizes(archive: 3_342_088_464, install: 12_260_479_360, part: 251_658_240)
        return p
    }

    func testTimeLeftWords() {
        // Miguel, 9 Dec: above 5 minutes a few minutes; 5 or less about N min; under a minute almost done.
        XCTAssertEqual(WizardFirstInstall.timeLeft(10), "Almost done")
        XCTAssertEqual(WizardFirstInstall.timeLeft(59), "Almost done")
        XCTAssertEqual(WizardFirstInstall.timeLeft(60), "About 1 min left")
        XCTAssertEqual(WizardFirstInstall.timeLeft(70), "About 1 min left")
        XCTAssertEqual(WizardFirstInstall.timeLeft(3 * 60), "About 3 min left")
        XCTAssertEqual(WizardFirstInstall.timeLeft(5 * 60), "About 5 min left")
        XCTAssertEqual(WizardFirstInstall.timeLeft(5 * 60 + 1), "A few minutes left")
        XCTAssertEqual(WizardFirstInstall.timeLeft(7 * 60 + 10), "A few minutes left")
        XCTAssertEqual(WizardFirstInstall.timeLeft(3600), "A few minutes left")
    }

    func testTheEstimateFollowsTheMeasuredDownloadSpeed() {
        let p = feed()
        // 10 MB/s for 30 s.
        for s in stride(from: 0.0, through: 30, by: 1) { p.download(Int64(s * 10e6), now: at(s)) }
        let left = p.remaining(now: at(30))
        // ~304 s download left + one part unpacked + the check + typical upgrade and start.
        let download: Double = (3_342_088_464 - 300e6) / 10e6
        let lastPart: Double = 251_658_240 / 25e6
        let check: Double = 12_260_479_360 / 1.5e9
        let expect: Double = download + lastPart + check + 240 + 90
        XCTAssertEqual(left, expect, accuracy: 5)
        XCTAssertEqual(p.timeLeftText(now: at(30)), "A few minutes left")   // ~11 min: no number above 5
    }

    func testUnpackRunsAlongsideTheDownloadSoNothingWaitsAfterIt() {
        let p = feed()
        var busy = 0.0
        for s in stride(from: 0.0, through: 300, by: 1) {
            p.download(min(Int64(s * 11e6), 3_342_088_464), now: at(s))
            // Unpack keeps one part behind and is busy a third of the time.
            let behind = max(0, min(Int64(s * 11e6), 3_342_088_464) - 251_658_240)
            busy += 0.33
            p.unpack(behind, busySeconds: busy, now: at(s))
        }
        p.downloadFinished(now: at(304))
        XCTAssertEqual(p.stage, .unpack)
        // What is left is one part's unpack (at the measured busy speed, ~33 MB/s), not the whole archive's.
        let after: Double = 12_260_479_360 / 1.5e9 + 330
        let unpackLeft = p.remaining(now: at(304)) - after
        XCTAssertLessThan(unpackLeft, 15)
        XCTAssertGreaterThan(unpackLeft, 5)
    }

    func testTheBarNeverGoesBackAndKeepsMovingThroughEveryStage() {
        let p = feed()
        var last = -1.0
        var stillSince = 0.0
        var moved = 0.0
        var longestStill = 0.0, stillAt = 0.0
        func look(_ s: Double) {
            let f = p.fraction(now: at(s))
            XCTAssertGreaterThanOrEqual(f, last, "went back at \(s) s")
            // One pixel of a 300 pt bar on a Retina screen.
            if f >= moved + 1.0 / 600 { stillSince = s; moved = f } else if s - stillSince > longestStill { longestStill = s - stillSince; stillAt = s }
            last = f
        }
        var s = 0.0, busy = 0.0
        // Download at 8 MB/s with a 10 s stall in the middle, unpack trailing.
        while s < 428 {
            let got = s < 200 ? s * 8e6 : s < 210 ? 200 * 8e6 : (s - 10) * 8e6
            p.download(min(Int64(got), 3_342_088_464), now: at(s))
            busy += 0.3; p.unpack(max(0, min(Int64(got), 3_342_088_464) - 251_658_240), busySeconds: busy, now: at(s))
            // A network stall holds the bar honestly (no bytes, no progress); it must move again soon after.
            if s == 210 { stillSince = s }
            look(s); s += 1
        }
        p.downloadFinished(now: at(s))
        // The last part unpacks at 25 MB/s.
        var k: Int64 = 0
        let tail0 = s
        while s < tail0 + 11 {
            busy += 1; k += 1
            let fed: Int64 = min(3_342_088_464, 3_342_088_464 - 251_658_240 + k * 25_000_000)
            p.unpack(fed, busySeconds: busy, now: at(s)); look(s); s += 1
        }
        // Check of a 16.5 GB image on a slow disk, 0.12 GB/s (as measured on a real 0.6.0 unpack): far slower than
        // the typical speed, so the estimate grows while it runs, and the bar must still move.
        let check0 = s
        while s < check0 + 138 { p.check(Int64((s - check0) * 0.12e9), total: 16_500_000_000, now: at(s)); look(s); s += 1 }
        // The upgrade runs 40 s past its typical 240 s, then the start 20 s past its 90 s.
        p.enter(.upgrade, now: at(s))
        let up0 = s
        while s < up0 + 280 { look(s); s += 1 }
        p.enter(.start, now: at(s))
        let st0 = s
        while s < st0 + 110 { look(s); s += 1 }
        XCTAssertLessThan(longestStill, 15, "the bar stood still for \(longestStill) s up to \(stillAt) s")
        XCTAssertLessThan(last, 1)
        XCTAssertEqual(p.timeLeftText(now: at(s)), "Almost done")
        let d = p.durations(now: at(s))
        XCTAssertEqual(d["upgrade"], 280)
        XCTAssertEqual(d["start"], 110)
        XCTAssertEqual(d["total"], Int(s))
    }

    func testAPickedFileSkipsTheDownload() {
        let p = feed()
        p.skipDownload(now: at(1))
        XCTAssertEqual(p.stage, .unpack)
        XCTAssertEqual(p.downloaded, 3_342_088_464)
        let unpack: Double = 3_342_088_464 / 25e6
        let check: Double = 12_260_479_360 / 1.5e9
        XCTAssertEqual(p.remaining(now: at(1)), unpack + check + 330, accuracy: 1)
    }

    func testStagesOnlyMoveForward() {
        let p = feed()
        p.enter(.upgrade, now: at(10))
        p.downloadFinished(now: at(11))
        p.check(5, total: 10, now: at(12))
        XCTAssertEqual(p.stage, .upgrade)
    }

    // A first-setup WizardOS update (the Host's os-updates journal) holds setup after the first start: the bar must
    // keep an honest slope and the time left must come from the update's phases, not sit at the end for 10 minutes.
    func testAFirstSetupWizardOSUpdateCountsByItsPhases() {
        let now = at(1000)
        let epoch = now.timeIntervalSince1970
        XCTAssertNil(WizardFirstInstall.osUpdateLeft(journal: [:], now: now))
        XCTAssertNil(WizardFirstInstall.osUpdateLeft(journal: ["phase": "done"], now: now))
        XCTAssertNil(WizardFirstInstall.osUpdateLeft(journal: ["phase": "restoring", "phaseAt": epoch], now: now))
        // Just started updating: the whole updating phase, the verify and the restart are still ahead.
        let fresh = WizardFirstInstall.osUpdateLeft(journal: ["phase": "updating", "phaseAt": epoch], now: now)!
        XCTAssertEqual(fresh, 600 + 60 + 90, accuracy: 0.5)
        // Four minutes in: four minutes fewer. A quick release (no new images) is much shorter.
        let later = WizardFirstInstall.osUpdateLeft(journal: ["phase": "updating", "phaseAt": epoch - 240], now: now)!
        XCTAssertEqual(later, 360 + 60 + 90, accuracy: 0.5)
        let quick = WizardFirstInstall.osUpdateLeft(journal: ["phase": "updating", "phaseAt": epoch, "quick": true], now: now)!
        XCTAssertEqual(quick, 180 + 60 + 90, accuracy: 0.5)
        // Past its typical time the phase fades out but never claims done.
        let late = WizardFirstInstall.osUpdateLeft(journal: ["phase": "updating", "phaseAt": epoch - 900], now: now)!
        XCTAssertGreaterThan(late, 150)
        XCTAssertLessThan(late, 160)
        // The copy at the start counts every later phase too; an older Host without phaseAt uses updatedAt.
        let copying = WizardFirstInstall.osUpdateLeft(journal: ["phase": "copying", "updatedAt": epoch], now: now)!
        XCTAssertEqual(copying, 30 + 90 + 600 + 60 + 90, accuracy: 0.5)
        // On the bar: the held seconds add to the start stage, so the fraction has room to move and the text says so.
        let p = feed()
        p.skipDownload(now: at(1))
        p.enter(.start, now: at(500))
        _ = p.fraction(now: at(700))
        let before = p.fraction(now: at(701))
        XCTAssertGreaterThan(before, 0.9)
        p.heldSeconds = 600
        XCTAssertEqual(p.remaining(now: at(701)), 600 + p.timed(90, 201), accuracy: 0.5)
        var f = before
        for s in stride(from: 702.0, to: 1300.0, by: 1) {
            let next = p.fraction(now: at(s))
            XCTAssertGreaterThanOrEqual(next, f)
            f = next
        }
        XCTAssertLessThan(f, 0.999)
        XCTAssertTrue(["A few minutes left", "About"].contains { p.timeLeftText(now: at(1300)).hasPrefix($0) }, p.timeLeftText(now: at(1300)))
    }

    /// try-wizard#390: a disk that already carries the app's guest code skips the upgrade: no 240 s budget, and the
    /// log says "skipped" instead of a time.
    func testASkippedUpgradeIsNotBudgetedAndIsLoggedAsSkipped() {
        let full = feed(), skip = feed()
        skip.skipUpgrade()
        XCTAssertEqual(full.remaining(now: at(0)) - skip.remaining(now: at(0)), full.typical.upgradeSeconds, accuracy: 0.5)
        for p in [full, skip] {
            p.download(3_342_088_464, now: at(400)); p.downloadFinished(now: at(400))
            p.unpack(3_342_088_464, busySeconds: 300, now: at(410)); p.check(12_260_479_360, total: 12_260_479_360, now: at(420))
        }
        skip.enter(.start, now: at(430))
        let log = skip.stageLog(now: at(500))
        XCTAssertEqual(log["upgrade"] as? String, "skipped")
        XCTAssertEqual(log["start"] as? Int, 70)
        XCTAssertEqual(log["total"] as? Int, 500)
        full.enter(.upgrade, now: at(430)); full.enter(.start, now: at(600))
        XCTAssertEqual(full.stageLog(now: at(700))["upgrade"] as? Int, 170)
        // The unpacked disk has the last word: a feed that promised a skip can take it back before the upgrade starts.
        let back = feed(); back.skipUpgrade(); back.skipUpgrade(false)
        XCTAssertFalse(back.upgradeSkipped)
        // Once the upgrade runs it is never called skipped.
        let running = feed(); running.enter(.upgrade, now: at(10)); running.skipUpgrade()
        XCTAssertFalse(running.upgradeSkipped)
        // No bundled update to apply (or it couldn't start): not budgeted, logged as "not run", never as a time.
        let none = feed(); none.skipUpgrade(note: "not run"); none.enter(.start, now: at(30))
        XCTAssertEqual(none.stageLog(now: at(40))["upgrade"] as? String, "not run")
    }
}
