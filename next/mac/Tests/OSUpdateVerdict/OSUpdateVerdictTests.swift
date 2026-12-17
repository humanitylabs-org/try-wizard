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
                                                          sinceStart: c["since_start"] as? Double ?? 0)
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
        XCTAssertFalse(WizardOSUpdateVerdict.finished(old, target: "0.3.765", sawInstalling: false, sinceStart: 1))
        XCTAssertFalse(WizardOSUpdateVerdict.finished(old, target: "0.3.765", sawInstalling: false, sinceStart: 179))
        // An installer that never shows up is judged after the grace, and rolls back with its reason.
        XCTAssertTrue(WizardOSUpdateVerdict.finished(old, target: "0.3.765", sawInstalling: false, sinceStart: 180))
        XCTAssertEqual(WizardOSUpdateVerdict.installProblem(old, target: "0.3.765"), "WizardOS reports 0.3.763 instead of 0.3.765.")
        // Once it was seen running, its end is judged at once.
        XCTAssertTrue(WizardOSUpdateVerdict.finished(old, target: "0.3.765", sawInstalling: true, sinceStart: 30))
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
}
