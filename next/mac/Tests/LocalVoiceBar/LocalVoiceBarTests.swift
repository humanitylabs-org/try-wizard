import XCTest
@testable import WizardLocalVoiceBar

/// try-wizard#267: right after setup the Mac showed "Preparing local voice · Installing local voice · Model: Zero KB /
/// 661.2 MB" with a full-width Retry, and kept Retry at 643.8 MB of 661.2 MB. These are the states the guest's
/// installer (`wizard-apps fetch-voice`) writes, as the setup server passes them on.
final class LocalVoiceBarTests: XCTestCase {
    let total: Int64 = 661_191_781

    func status(_ state: String, _ stage: String, _ downloaded: Int64 = 0, _ total: Int64 = 0) -> LocalVoiceStatus {
        try! JSONDecoder().decode(LocalVoiceStatus.self, from: Data(
            #"{"state":"\#(state)","stage":"\#(stage)","downloaded":\#(downloaded),"total":\#(total)}"#.utf8))
    }

    func testInstallingShowsNoBytesAndNoRetry() {
        let v = WizardLocalVoiceBar.view(status("preparing", "Installing local voice", 0, total))
        XCTAssertTrue(v.visible)
        XCTAssertEqual(v.text, "Installing local voice")
        XCTAssertFalse(v.text.contains("KB"))
        XCTAssertNil(v.progress)
        XCTAssertFalse(v.showsRetry)
        XCTAssertEqual(v.height, WizardLocalVoiceBar.quietHeight)
        XCTAssertLessThan(v.height, 64)
    }

    func testEngineStartingIsNotADownload() {
        let v = WizardLocalVoiceBar.view(status("preparing", "Starting voice engine", 0, total))
        XCTAssertEqual(v.text, "Starting voice engine")
        XCTAssertNil(v.progress)
        XCTAssertFalse(v.showsRetry)
    }

    func testDownloadShowsRealProgressWithoutRetry() {
        let v = WizardLocalVoiceBar.view(status("preparing", "Downloading voice model", 643_800_000, total))
        XCTAssertTrue(v.text.hasPrefix("Downloading voice model · "))
        XCTAssertTrue(v.text.contains(" of "))
        XCTAssertEqual(v.progress!, 643_800_000.0 / Double(total), accuracy: 1e-9)
        XCTAssertFalse(v.showsRetry)
    }

    func testDownloadNotStartedHasNoZeroBytes() {
        let v = WizardLocalVoiceBar.view(status("preparing", "Downloading voice model", 0, total))
        XCTAssertEqual(v.text, "Downloading voice model")
        XCTAssertNil(v.progress)
        XCTAssertFalse(v.showsRetry)
    }

    func testLoadingAfterTheDownloadIsNotStuckAtFullBytes() {
        let v = WizardLocalVoiceBar.view(status("preparing", "Loading voice model", total, total))
        XCTAssertEqual(v.text, "Loading voice model")
        XCTAssertNil(v.progress)
        XCTAssertFalse(v.showsRetry)
    }

    func testRetryOnlyAfterAFailure() {
        let retrying = WizardLocalVoiceBar.view(status("retrying", "Local voice will retry"))
        XCTAssertTrue(retrying.visible && retrying.showsRetry)
        XCTAssertEqual(retrying.height, WizardLocalVoiceBar.failedHeight)
        XCTAssertLessThan(retrying.height, 64)
        let failed = WizardLocalVoiceBar.view(status("error", "Local voice status unavailable"))
        XCTAssertTrue(failed.showsRetry)
        XCTAssertEqual(failed.text, "Local voice needs attention · Local voice status unavailable")
        XCTAssertTrue(WizardLocalVoiceBar.view(status("bogus", "")).showsRetry)
        for stage in ["Waiting for local voice preparation", "Preparing local voice", "Installing voice dependencies",
                      "Installing local voice", "Downloading voice model", "Loading voice model", "Starting voice engine"] {
            XCTAssertFalse(WizardLocalVoiceBar.view(status("preparing", stage, 1, total)).showsRetry, stage)
        }
    }

    func testGoneWhenReadyUnknownOrUpdating() {
        XCTAssertEqual(WizardLocalVoiceBar.view(status("ready", "Local voice ready", total, total)), .hidden)
        XCTAssertEqual(WizardLocalVoiceBar.view(nil), .hidden)
        XCTAssertEqual(WizardLocalVoiceBar.view(status("retrying", "Local voice will retry"), osUpdating: true), .hidden)
        XCTAssertEqual(WizardLocalVoiceBar.View.hidden.height, 0)
    }
}
