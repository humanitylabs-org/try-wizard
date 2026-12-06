import XCTest
@testable import WizardLeaseRetry
@testable import WizardStandardAdmission

/// try-wizard#191: a fresh Mac's bundled guest update asked for the maintenance lease seconds after the guest booted,
/// got `runtime_control_failed` once, and rolled back for good. The refusal texts here are the guest's own
/// (wizard-agent-service maintenanceReason, wrapped by WizardUpdate.maintenance).
final class LeaseRetryTests: XCTestCase {
    static func deferred(_ code: String) -> String {
        "Local maintenance deferred: The local runtime could not safely enter maintenance. No update was authorized. \(code)"
    }
    let notReady = deferred("runtime_control_failed")
    let busy = "Local maintenance deferred: A local agent is still working. Let it finish, then retry the update."

    /// Runs acquire() on a fake clock: `after` moves the clock and runs the next ask at once.
    final class Run {
        var clock = Date(timeIntervalSince1970: 1_000)
        var asks = 0, releases = 0
        var waits: [TimeInterval] = []
        var result: String?? = .none
        var logs: [String] = []
        var healthAsks = 0
        init(answers: @escaping (Int) -> String?, window: TimeInterval = WizardLeaseRetry.window,
             starting: @escaping (Int) -> Bool = { _ in false }) {
            WizardLeaseRetry.acquire(
                lease: { [unowned self] answer in self.asks += 1; answer(answers(self.asks)) },
                release: { [unowned self] next in self.releases += 1; next() },
                after: { [unowned self] delay, next in self.waits.append(delay); self.clock += delay; next() },
                engineStarting: { [unowned self] answer in self.healthAsks += 1; answer(starting(self.asks)) },
                now: { [unowned self] in self.clock },
                window: window,
                log: { [unowned self] in self.logs.append($0) },
                done: { [unowned self] in self.result = .some($0) })
        }
    }

    func testLeaseThatFailsOnceThenSucceedsIsGranted() {
        let run = Run(answers: { $0 == 1 ? self.notReady : nil })
        XCTAssertEqual(run.asks, 2)
        XCTAssertEqual(run.result, .some(nil), "the second answer (granted) reaches the update")
        XCTAssertEqual(run.waits, [WizardLeaseRetry.interval])
        XCTAssertTrue(run.logs.contains("maintenance lease granted on try 2"))
    }

    func testFirstGrantNeedsNoRetry() {
        let run = Run(answers: { _ in nil })
        XCTAssertEqual(run.asks, 1)
        XCTAssertEqual(run.result, .some(nil))
        XCTAssertTrue(run.waits.isEmpty)
    }

    func testOtherNotReadyRefusalsAreRetried() {
        for code in ["runtime_inventory_unknown", "maintenance_runtime_unknown", "runtime_unreachable", "admission_in_flight",
                     "gateway_drain_ack_unknown", "runtime_did_not_retire"] {
            let run = Run(answers: { $0 < 3 ? Self.deferred(code) : nil })
            XCTAssertEqual(run.asks, 3, code)
            XCTAssertEqual(run.result, .some(nil), code)
        }
        // No answer at all (timeout, connection refused while the guest settles).
        let silent = Run(answers: { $0 == 1 ? "Local maintenance deferred: cannot verify all local runtimes" : nil })
        XCTAssertEqual(silent.result, .some(nil))
    }

    func testRealRefusalStillRollsBackAtOnce() {
        let refusals = [busy,
                        "Local maintenance deferred: A Hermes session was started outside managed launching. Close that session normally, then retry. It has not been interrupted.",
                        Self.deferred("runtime_operation_in_flight"), Self.deferred("maintenance_token_mismatch"),
                        Self.deferred("runtime_maintenance_barrier_unavailable"), Self.deferred("unknown_runtime_fail_closed")]
        for refusal in refusals {
            let run = Run(answers: { _ in refusal })
            XCTAssertEqual(run.asks, 1, refusal)
            XCTAssertEqual(run.result, .some(refusal), refusal)
        }
    }

    func testNonLeaseAnswersAreNotRetried() {
        // The Mac's own failures have no lease prefix and say nothing about the guest settling.
        for reason in ["Cannot retain local maintenance recovery token", "Guest migration failed; private updater.log retained"] {
            let run = Run(answers: { _ in reason })
            XCTAssertEqual(run.asks, 1, reason)
            XCTAssertEqual(run.result, .some(reason), reason)
        }
    }

    /// try-wizard#306: the 0.6.0 disk (a standard guest, no lease route) answered the Host's check, in this order, as
    /// it came up from the boot the app made for its guest update: the App Manager couldn't read the Agent Service
    /// yet, then its own boot-time app-updates run, then quiet. The first answer used to roll the update back.
    static let unknown = WizardStandardAdmission.unknownText
    static let bootWork = WizardStandardAdmission.busyText(["App updates"])

    func testStandardGuestSettlingIsAskedAgainUntilQuiet() {
        let answers: [String?] = [Self.unknown, Self.unknown, Self.bootWork, Self.bootWork, nil]
        let run = Run(answers: { answers[min($0, answers.count) - 1] })
        XCTAssertEqual(run.asks, 5)
        XCTAssertEqual(run.result, .some(nil), "quiet once the boot settled: the update goes in")
        XCTAssertEqual(run.waits, Array(repeating: WizardLeaseRetry.interval, count: 4))
        XCTAssertEqual(run.healthAsks, 0, "the standard check needs no engine probe")
        XCTAssertTrue(run.logs.contains("maintenance lease granted on try 5"))
    }

    func testStandardGuestStillBusyOrUnreadableIsRefusedAtTheEndOfTheWindow() {
        for reason in [Self.unknown, WizardStandardAdmission.busyText(["A chat reply"])] {
            let run = Run(answers: { _ in reason })
            XCTAssertEqual(run.result, .some(reason), reason)
            XCTAssertEqual(run.asks, Int(WizardLeaseRetry.window / WizardLeaseRetry.interval) + 1, reason)
            XCTAssertLessThanOrEqual(run.waits.reduce(0, +), WizardLeaseRetry.window, reason)
        }
    }

    func testStandardTextsAreTheAdmissionsOwn() {
        XCTAssertTrue(WizardLeaseRetry.standardSettling.contains { WizardStandardAdmission.unknownText.hasPrefix($0) })
        for names in [["A chat reply"], ["App updates", "Hermes is working"], ["a", "b", "c", "d"]] {
            let text = WizardStandardAdmission.busyText(names)
            XCTAssertTrue(WizardLeaseRetry.standardSettling.contains { text.hasPrefix($0) }, text)
        }
    }

    func testRetriesStopAtTheWindowWithTheLastRefusal() {
        let run = Run(answers: { _ in self.notReady })
        XCTAssertEqual(run.result, .some(notReady))
        XCTAssertEqual(run.asks, Int(WizardLeaseRetry.window / WizardLeaseRetry.interval) + 1)
        XCTAssertLessThanOrEqual(run.waits.reduce(0, +), WizardLeaseRetry.window)
        XCTAssertTrue(run.logs.last?.hasPrefix("maintenance lease still refused after") == true)
    }

    /// try-wizard#219: the Hermes engine's own start looks like work to the guest's lease: its boot steps (cont-init
    /// `container_boot`, the first `gateway run`) like a terminal session, then a gateway that is still `starting` like
    /// a working agent. A fresh Mac met that right after its maintenance boot and rolled back.
    static let terminal = "Local maintenance deferred: A Hermes command-line or terminal session is still open. Finish and close it normally, then retry. It has not been interrupted."

    func testEngineStartingUpIsAskedAgainUntilGranted() {
        // What the guest answered when its real lease code met a starting engine, in order: the engine's boot steps
        // (terminal session), the gateway not answering yet, the gateway `starting` (agent working); its health said
        // upstream_reachable false all along. Then the lease is granted.
        let start = [Self.terminal, Self.terminal, Self.deferred("gateway_ack_unknown"), busy, Self.deferred("backend_busy_or_unknown")]
        let run = Run(answers: { $0 <= start.count ? start[$0 - 1] : nil }, starting: { _ in true })
        XCTAssertEqual(run.asks, start.count + 1)
        XCTAssertEqual(run.result, .some(nil), "the update gets the lease once the engine has started")
        XCTAssertEqual(run.waits, Array(repeating: WizardLeaseRetry.interval, count: start.count))
        XCTAssertEqual(run.healthAsks, 2, "health is asked only after the two 'agent is working' answers")
        XCTAssertTrue(run.logs.contains { $0.contains("Hermes engine still starting") })
        // The guest's code itself (an Agent Service that passes it on unchanged) is not taken for a final session_busy.
        let code = Run(answers: { $0 == 1 ? Self.deferred("standalone_session_busy_close_CLI_or_TUI_and_retry") : nil })
        XCTAssertEqual(code.asks, 2)
        XCTAssertEqual(code.result, .some(nil))
    }

    func testTerminalReallyOpenIsStillRefusedAtTheEndOfTheWindow() {
        let run = Run(answers: { _ in Self.terminal })
        XCTAssertEqual(run.result, .some(Self.terminal))
        XCTAssertEqual(run.asks, Int(WizardLeaseRetry.window / WizardLeaseRetry.interval) + 1)
        XCTAssertLessThanOrEqual(run.waits.reduce(0, +), WizardLeaseRetry.window)
        XCTAssertEqual(run.healthAsks, 0)
        // A session started outside managed launching stays final.
        XCTAssertEqual(Run(answers: { _ in Self.deferred("unmanaged_session_busy_close_Hermes_sessions_and_retry") }).asks, 1)
    }

    func testWorkingAgentStaysFinalOnceTheEngineAnswers() {
        // The engine answers (health can't say it is starting): an agent at work rolls back at once, as before.
        let up = Run(answers: { _ in self.busy }, starting: { _ in false })
        XCTAssertEqual(up.asks, 1)
        XCTAssertEqual(up.result, .some(busy))
        // Starting at first, then up and still working: asked again while starting, final once up.
        let later = Run(answers: { _ in self.busy }, starting: { $0 < 3 })
        XCTAssertEqual(later.asks, 3)
        XCTAssertEqual(later.result, .some(busy))
        // An engine that never comes up: refused when the window ends.
        let never = Run(answers: { _ in self.busy }, starting: { _ in true })
        XCTAssertEqual(never.result, .some(busy))
        XCTAssertEqual(never.asks, Int(WizardLeaseRetry.window / WizardLeaseRetry.interval) + 1)
    }

    func testHalfTakenLeaseIsReleasedBeforeAskingAgain() {
        let run = Run(answers: { $0 == 1 ? Self.deferred("maintenance_recovery_required_cancel_with_same_token") : nil })
        XCTAssertEqual(run.releases, 1)
        XCTAssertEqual(run.asks, 2)
        XCTAssertEqual(run.result, .some(nil))
    }

    func testStep() {
        XCTAssertEqual(WizardLeaseRetry.step(nil, elapsed: 0), .done)
        XCTAssertEqual(WizardLeaseRetry.step(notReady, elapsed: 0), .retry)
        XCTAssertEqual(WizardLeaseRetry.step(notReady, elapsed: WizardLeaseRetry.window), .done)
        XCTAssertEqual(WizardLeaseRetry.step(busy, elapsed: 0), .done)
        XCTAssertEqual(WizardLeaseRetry.step(busy, elapsed: 0, engineStarting: true), .retry)
        XCTAssertEqual(WizardLeaseRetry.step(busy, elapsed: WizardLeaseRetry.window, engineStarting: true), .done)
        XCTAssertEqual(WizardLeaseRetry.step(Self.terminal, elapsed: 0), .retry)
        XCTAssertEqual(WizardLeaseRetry.step(Self.terminal, elapsed: WizardLeaseRetry.window), .done)
        XCTAssertEqual(WizardLeaseRetry.step(Self.unknown, elapsed: 0), .retry)
        XCTAssertEqual(WizardLeaseRetry.step(Self.bootWork, elapsed: 0), .retry)
        XCTAssertEqual(WizardLeaseRetry.step(Self.unknown, elapsed: WizardLeaseRetry.window), .done)
        XCTAssertEqual(WizardLeaseRetry.step("Cannot retain local maintenance recovery token", elapsed: 0), .done)
    }
}
