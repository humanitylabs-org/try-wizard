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
        XCTAssertEqual(WizardFirstInstall.timeLeft(10), "Less than a minute left")
        XCTAssertEqual(WizardFirstInstall.timeLeft(70), "About a minute left")
        XCTAssertEqual(WizardFirstInstall.timeLeft(7 * 60 + 10), "About 7 min left")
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
        XCTAssertEqual(p.timeLeftText(now: at(30)), "About 11 min left")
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
        XCTAssertEqual(p.timeLeftText(now: at(s)), "Less than a minute left")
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
}
