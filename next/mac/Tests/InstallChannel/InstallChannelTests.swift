import XCTest
@testable import WizardInstallChannel

/// A DMG install follows the same WizardOS disk feed and channel as `curl -fsSL https://aiwizards.com/mac | bash`
/// (Miguel, 17 Dec 2026), and explicit defaults (mac.sh `stable`, QA) always win.
final class InstallChannelTests: XCTestCase {
    typealias C = WizardInstallChannel

    func testTheCurlDefaultIsTheTesterPath() {
        XCTAssertTrue(C.testersByDefault)
        XCTAssertEqual(C.testersFeed, "https://downloads.aiwizards.com/os-beta/latest.json")
        XCTAssertEqual(C.everyoneFeed, "https://downloads.aiwizards.com/os/latest.json")
        XCTAssertEqual(C.appBundleID, "org.humanitylabs.wizard.mvp")
    }

    func testAFreshDMGInstallGetsWhatMacShWrites() {
        let s = C.seed(fresh: true, hasFeed: false, hasTesters: false)
        XCTAssertEqual(s[C.feedKey] as? String, C.testersFeed)
        XCTAssertEqual(s[C.testersKey] as? Bool, true)
        XCTAssertEqual(s.count, 2)
    }

    func testExplicitDefaultsWin() {
        // mac.sh (tester or `stable`) and QA write the keys before opening the app: nothing is overwritten.
        XCTAssertTrue(C.seed(fresh: true, hasFeed: true, hasTesters: false).isEmpty)
        XCTAssertTrue(C.seed(fresh: true, hasFeed: false, hasTesters: true).isEmpty)
        XCTAssertTrue(C.seed(fresh: true, hasFeed: true, hasTesters: true).isEmpty)
        XCTAssertEqual(C.feed(override: "https://downloads.aiwizards.com/os/latest.json"), C.everyoneFeed)
        XCTAssertEqual(C.feed(override: "http://127.0.0.1:9/none.json"), "http://127.0.0.1:9/none.json")
    }

    func testAnExistingWizardIsNeverMoved() {
        XCTAssertTrue(C.seed(fresh: false, hasFeed: false, hasTesters: false).isEmpty)
    }

    func testFlippingTheSwitchBackMeansForEveryone() {
        XCTAssertTrue(C.seed(fresh: true, hasFeed: false, hasTesters: false, testersDefault: false).isEmpty)
        XCTAssertEqual(C.feed(override: nil), C.everyoneFeed)
        XCTAssertEqual(C.feed(override: "  "), C.everyoneFeed)
    }
}
