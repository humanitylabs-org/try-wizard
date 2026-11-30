import Foundation

/// The maintenance lease a guest update asks for, tried again while the guest is still settling (try-wizard#191).
///
/// The Host asks a Mac-line guest for its maintenance lease (`POST /wizard/v1/maintenance`) seconds after the guest
/// first answers `/wizard/health`. Right after a boot, Runtipi is still starting and re-creating the runtime containers,
/// so the guest's lease helper can't read them yet: `docker ps/inspect/exec` fails and the guest refuses with
/// `runtime_control_failed` (or another "can't tell yet" code). That refusal says nothing about work: nothing was
/// stopped and nothing was authorised. On a fresh install the first refusal used to roll the bundled guest update
/// back for good, although the same lease was granted a second later.
///
/// So the guest update asks again, every `interval` seconds, for up to `window` seconds, while the refusal is a
/// "not ready yet" one. A real refusal is never retried and goes back to the caller at once, as before:
///   - a Hermes session started outside managed launching, or an agent-runtime operation in flight,
///   - the lease belongs to someone else or this guest can't give one at all,
///   - anything that is not the Mac-line lease answering (the standard-install check, a token the Mac couldn't keep).
/// A refusal that says the guest kept a half-taken lease (`maintenance_recovery_required_cancel_with_same_token`) is
/// released with the same token first, which is what the guest asks for, then tried again.
///
/// The Hermes engine starting up is asked again too (try-wizard#219). Every guest update asks right after a boot, while
/// the engine container is still starting, and its start looks like work to the guest's lease helper:
///   - "A Hermes command-line or terminal session is still open" (`standalone_session_busy...`): the helper calls every
///     Python process in the engine that isn't one of its two s6 services a terminal session, and the engine's own
///     boot steps are such processes (`python -m hermes_cli.container_boot` in cont-init, the first `hermes gateway
///     run` before it hands the gateway to s6, a short-lived child of the gateway later);
///   - "A local agent is still working" (`agent_busy...`, `backend_busy...`): while the gateway says `starting` its
///     status has no `active_agents` yet, which the helper counts as busy.
/// A fresh Mac met these on its maintenance boot and rolled the bundled update back, although nobody had opened a
/// terminal and nothing was working. Asking again is safe: the guest never interrupts a session or a turn, and work
/// that really goes on is still refused when the window ends, as before (the update then rolls back, as it always did).
enum WizardLeaseRetry {
    static let interval: TimeInterval = 5
    static let window: TimeInterval = 240
    /// Only refusals from the Mac-line lease route start this way (WizardUpdate.maintenance).
    static let leasePrefix = "Local maintenance deferred:"
    /// What the engine's own start looks like to the lease (see above): asked again while the window lasts. Checked
    /// before `final`, whose "session_busy" would also match a code.
    static let settling = [
        "command-line or terminal session",                  // standalone_session_busy_close_CLI_or_TUI_and_retry
        "is still working",                                  // agent_busy_finish_current_work_and_retry, backend_busy_or_unknown
        "standalone_session_busy", "agent_busy", "backend_busy",
    ]
    /// The guest's own words and codes for a refusal that waiting doesn't change. Any of these is final.
    static let final = [
        "Hermes session was started outside",                // unmanaged_session_busy_close_Hermes_sessions_and_retry
        "session_busy", "runtime_operation_in_flight",
        "maintenance_token_mismatch", "invalid_maintenance_token", "runtime_maintenance_barrier_unavailable",
        "managed_maintenance_unconfigured", "unknown_runtime_fail_closed", "owner_required", "access_required",
    ]
    static let recoveryRequired = "maintenance_recovery_required"

    enum Step: Equatable { case done, retry, releaseThenRetry }

    /// What to do with one answer of the lease: nil (granted) or the refusal the Host got.
    static func step(_ reason: String?, elapsed: TimeInterval, window: TimeInterval = window) -> Step {
        guard let reason, reason.hasPrefix(leasePrefix), elapsed < window else { return .done }
        if settling.contains(where: { reason.contains($0) }) { return .retry }
        if final.contains(where: { reason.contains($0) }) { return .done }
        return reason.contains(recoveryRequired) ? .releaseThenRetry : .retry
    }

    /// Ask for the lease until it is granted, refused for real, or the window ends; `done` gets the last answer.
    /// `lease` is one ask, `release` gives back a half-taken lease, `after` schedules the next ask.
    static func acquire(lease: @escaping (@escaping (String?) -> Void) -> Void,
                        release: @escaping (@escaping () -> Void) -> Void,
                        after: @escaping (TimeInterval, @escaping () -> Void) -> Void,
                        now: @escaping () -> Date = Date.init,
                        window: TimeInterval = window, interval: TimeInterval = interval,
                        log: @escaping (String) -> Void = { _ in },
                        done: @escaping (String?) -> Void) {
        let start = now()
        var tries = 0
        func ask() {
            tries += 1
            lease { reason in
                let elapsed = now().timeIntervalSince(start)
                switch step(reason, elapsed: elapsed, window: window) {
                case .done:
                    if tries > 1 { log(reason.map { "maintenance lease still refused after \(tries) tries: \($0)" } ?? "maintenance lease granted on try \(tries)") }
                    done(reason)
                case .retry:
                    log("maintenance lease not ready yet (try \(tries), \(Int(elapsed)) s): \(reason ?? "")")
                    after(interval, ask)
                case .releaseThenRetry:
                    log("maintenance lease half taken (try \(tries)); releasing it, then asking again")
                    release { after(interval, ask) }
                }
            }
        }
        ask()
    }
}
