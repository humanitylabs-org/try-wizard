import Foundation
import XCTest
@testable import WizardOSUpdateVerdict

/// try-wizard#412: the Mac's WizardOS update checks, run against the App Manager's update-status answers in
/// cases.json (the same cases the fresh-guest update-now scenario's verdict is tested with).
final class OSUpdateVerdictTests: XCTestCase {
    func cases() throws -> (grace: Double, cases: [[String: Any]]) {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("cases.json")
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return (try XCTUnwrap(doc["start_grace"] as? Double), try XCTUnwrap(doc["cases"] as? [[String: Any]]))
    }

    func testStartGraceMatchesTheCases() throws {
        XCTAssertEqual(WizardOSUpdateVerdict.startGrace, try cases().grace)
    }

    func testEveryCase() throws {
        let all = try cases().cases
        XCTAssertGreaterThan(all.count, 8)
        for c in all {
            let name = c["name"] as? String ?? "?"
            let st = try XCTUnwrap(c["status"] as? [String: Any], name)
            let target = c["target"] as? String
            let finished = WizardOSUpdateVerdict.finished(st, target: target, sawInstalling: c["saw_installing"] as? Bool ?? false,
                                                          quietFor: c["quiet_for"] as? Double ?? 0)
            XCTAssertEqual(finished, c["finished"] as? Bool, name)
            guard finished else { continue }
            let problem = WizardOSUpdateVerdict.installProblem(st, target: target)
            XCTAssertEqual(problem, c["problem"] as? String, name)
            if let code = c["code"] as? String {
                // The reason host.log gets maps to its own code, so every device names why it rolled back.
                XCTAssertEqual(WizardOSUpdateVerdict.reasonCode(problem), code, name)
            }
        }
    }

    func testRightAfterStartIsNotTheEndButABrokenStartStillRollsBack() {
        // try-wizard#412: the answer right after `update-now` still shows the old release and no install running.
        let old: [String: Any] = ["installed": "0.3.763", "installing": false, "failed": false, "receipt": "pinned"]
        XCTAssertFalse(WizardOSUpdateVerdict.finished(old, target: "0.3.765", sawInstalling: false, quietFor: 1))
        XCTAssertFalse(WizardOSUpdateVerdict.finished(old, target: "0.3.765", sawInstalling: false, quietFor: 179))
        // An installer that never shows up is judged after the grace, and rolls back with its reason.
        XCTAssertTrue(WizardOSUpdateVerdict.finished(old, target: "0.3.765", sawInstalling: false, quietFor: 180))
        XCTAssertEqual(WizardOSUpdateVerdict.installProblem(old, target: "0.3.765"), "WizardOS reports 0.3.763 instead of 0.3.765.")
        // Mid-install needs_owner reads the same: not the end until the grace of quiet; a seen run's failure is.
        XCTAssertFalse(WizardOSUpdateVerdict.finished(old, target: "0.3.765", sawInstalling: true, quietFor: 30))
        var failed = old; failed["failed"] = true
        XCTAssertTrue(WizardOSUpdateVerdict.finished(failed, target: "0.3.765", sawInstalling: true, quietFor: 30))
        XCTAssertFalse(WizardOSUpdateVerdict.finished(failed, target: "0.3.765", sawInstalling: false, quietFor: 30))
    }

    func testDriftIsAGoodUpdateButMismatchIsNot() {
        // try-wizard#412: a good update on a stock Runtipi guest reads back as drift (only informational checks).
        let good: [String: Any] = ["installed": "0.3.848", "installing": false, "failed": false, "receipt": "drift"]
        XCTAssertNil(WizardOSUpdateVerdict.installProblem(good, target: "0.3.848"))
        for receipt in ["mismatch", "install-failed", "unpinned", "unavailable"] {
            var bad = good; bad["receipt"] = receipt
            XCTAssertNotNil(WizardOSUpdateVerdict.installProblem(bad, target: "0.3.848"), receipt)
        }
    }

    // try-wizard#461: only a `failed` answer of the guest's Tailscale step rolls back, under its own code.
    func testTailscaleCases() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("cases.json")
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let all = try XCTUnwrap(doc["tailscale_cases"] as? [[String: Any]])
        XCTAssertGreaterThan(all.count, 5)
        for c in all {
            let name = c["name"] as? String ?? "?"
            let problem = WizardOSUpdateVerdict.tailscaleProblem(c["answer"] as? [String: Any])
            XCTAssertEqual(problem, c["problem"] as? String, name)
            if let code = c["code"] as? String { XCTAssertEqual(WizardOSUpdateVerdict.reasonCode(problem), code, name) }
        }
        XCTAssertEqual(WizardOSUpdateVerdict.reasonCode("The installer said: Tailscale is not signed in"), "installer")
    }

    func testWindowReasonAndNewer() {
        XCTAssertEqual(WizardOSUpdateVerdict.reasonCode(WizardOSUpdateVerdict.windowProblem(installed: "0.3.765")), "window")
        XCTAssertEqual(WizardOSUpdateVerdict.windowWait, 5 * 60)
        XCTAssertTrue(WizardOSUpdateVerdict.newer("0.3.766", than: "0.3.765"))
        XCTAssertTrue(WizardOSUpdateVerdict.newer("0.4.0", than: "0.3.999"))
        XCTAssertFalse(WizardOSUpdateVerdict.newer("0.3.765-mac.1", than: "0.3.765"))
        XCTAssertFalse(WizardOSUpdateVerdict.newer("x", than: "0.3.765"))
        XCTAssertEqual(WizardOSUpdateVerdict.reasonCode(nil), "-")
        XCTAssertEqual(WizardOSUpdateVerdict.reasonCode("something new"), "other")
    }

    // wizard-os#1746: a fresh Mac 0.8.88 (disk WizardOS 0.3.872, its setup page from that same release) on For testers,
    // whose newest was 0.3.873, skipped its first-setup update and offered 0.3.873 on the owner's first screen.
    func testFirstSetupTargetTakesTheNewerOfShownAndChannel() {
        let t = WizardOSUpdateVerdict.firstSetupTarget
        XCTAssertEqual(t("0.3.872", "0.3.873", "0.3.872"), "0.3.873")    // the reported case
        XCTAssertEqual(t("0.3.710", "0.3.707", "0.3.707"), "0.3.710")    // never an older page than it showed (8 Dec)
        XCTAssertEqual(t(nil, "0.3.873", "0.3.872"), "0.3.873")
        XCTAssertEqual(t("0.3.873", nil, "0.3.872"), "0.3.873")
        XCTAssertEqual(t("bad", "0.3.873", "0.3.872"), "0.3.873")
        XCTAssertEqual(t("0.3.873", "0.3.873", ""), "0.3.873")
        XCTAssertNil(t("0.3.872", "0.3.872", "0.3.872"))                 // up to date: nothing to do
        XCTAssertNil(t("0.3.871", "0.3.871", "0.3.872"))                 // never backwards
        XCTAssertNil(t(nil, nil, "0.3.872"))
        XCTAssertNil(t("x", "y", "0.3.872"))
        XCTAssertTrue(WizardOSUpdateVerdict.isVersion("0.3.873"))
        XCTAssertTrue(WizardOSUpdateVerdict.isVersion("0.3.873-mac.1"))
        XCTAssertFalse(WizardOSUpdateVerdict.isVersion("0.3"))
    }
}
