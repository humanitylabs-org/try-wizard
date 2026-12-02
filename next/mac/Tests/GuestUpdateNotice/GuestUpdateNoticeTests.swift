import XCTest
@testable import WizardGuestUpdateNotice

/// try-wizard#228: a guest update that doesn't go in says why in owner words and what happens next.
final class GuestUpdateNoticeTests: XCTestCase {
    /// The exact reason a fresh 0.8.21 Mac showed on 2 Dec (inside "The latest setup couldn't be added (…)").
    let field = "Prior guest restored — Local maintenance deferred: A Hermes command-line or terminal session is still open. Finish and close it normally, then retry. It has not been interrupted."

    func testFreshInstallTerminalRefusalReadsAsStartingUp() {
        let text = WizardGuestUpdateNotice.freshInstallFailed(field)
        XCTAssertEqual(text, "The latest WizardOS setup couldn't be added yet: WizardOS was still starting up (or a Hermes terminal was open). Nothing was lost, and setup goes on.")
        XCTAssertFalse(text.contains("Prior guest"))
        XCTAssertFalse(text.contains("Local maintenance deferred"))
        XCTAssertFalse(text.contains("Finish and close it normally"))
    }

    func testWrappersAreRemovedInAnyOrder() {
        XCTAssertEqual(WizardGuestUpdateNotice.core(field).prefix(8), "A Hermes")
        XCTAssertEqual(WizardGuestUpdateNotice.core("Prior guest restored and left stopped — Local maintenance deferred: x"), "x")
        XCTAssertEqual(WizardGuestUpdateNotice.core("  Local maintenance deferred: Prior guest restored — y "), "y")
    }

    func testKnownReasons() {
        let r = WizardGuestUpdateNotice.reason
        XCTAssertEqual(r("Local maintenance deferred: standalone_session_busy_close_CLI_or_TUI_and_retry"),
                       "WizardOS was still starting up (or a Hermes terminal was open)")
        // The outside-session code also contains "session_busy": it must not read as starting up.
        XCTAssertEqual(r("Local maintenance deferred: A Hermes session was started outside managed launching (unmanaged_session_busy_close_Hermes_sessions_and_retry)"),
                       "a Hermes session started outside WizardOS is open; close it first")
        XCTAssertEqual(r("Prior guest restored — Local maintenance deferred: A local agent is still working. Let it finish, then retry."),
                       "an agent was still working, and WizardOS never interrupts one")
        XCTAssertEqual(r("Local maintenance deferred: backend_busy_or_unknown"), "an agent was still working, and WizardOS never interrupts one")
        XCTAssertEqual(r("Local maintenance deferred: runtime_operation_in_flight"), "WizardOS was busy starting or stopping an agent")
        XCTAssertEqual(r("Prior guest restored — Guest did not become ready for migration"), "WizardOS took too long to start")
        XCTAssertEqual(r("Normal runtime did not reconnect after maintenance; prior disk and app remain available"), "WizardOS took too long to start")
        XCTAssertEqual(r("Another Host appeared; no disk restored"), "another copy of WizardOS was running on this Mac; quit it first")
    }

    func testUnknownReasonKeepsItsOwnWords() {
        XCTAssertEqual(WizardGuestUpdateNotice.reason("Prior guest restored — Guest payload validation failed"), "Guest payload validation failed")
        XCTAssertEqual(WizardGuestUpdateNotice.reason("Prior guest restored — "), "something went wrong while adding it")
    }

    func testRollbackProgressSaysWhatHappens() {
        XCTAssertEqual(WizardGuestUpdateNotice.progress("Activation failed; stopping safely to restore the prior disk…"), WizardGuestUpdateNotice.rollingBack)
        XCTAssertTrue(WizardGuestUpdateNotice.rollingBack.contains("few minutes"))
        XCTAssertEqual(WizardGuestUpdateNotice.progress("Activating verified local Wizard software…"), "Activating verified local Wizard software…")
    }

    func testFinishAndAppUpdateTexts() {
        XCTAssertEqual(WizardGuestUpdateNotice.finishFailed(field, rolledBack: true),
                       "Wizard couldn't finish updating: WizardOS was still starting up (or a Hermes terminal was open). Your previous WizardOS disk is back, with your data.")
        XCTAssertEqual(WizardGuestUpdateNotice.finishFailed("x", rolledBack: false), "Wizard couldn't finish updating: x. Your previous disk is kept.")
        XCTAssertEqual(WizardGuestUpdateNotice.appUpdateFailed(field),
                       "Wizard updated, but the latest WizardOS setup couldn't be added yet: WizardOS was still starting up (or a Hermes terminal was open). Nothing was lost, and WizardOS starts as it was.")
    }
}
