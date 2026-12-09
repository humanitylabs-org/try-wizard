import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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
///   - an agent is working while the Hermes engine answers (a turn, a busy backend), a Hermes session started outside
///     managed launching, an agent-runtime operation in flight,
///   - the lease belongs to someone else or this guest can't give one at all,
///   - anything that is not the Mac-line lease answering (a token the Mac couldn't keep), except the standard-install
///     check's "can't tell yet" and boot work (`standardSettling`, try-wizard#306), which wait like the lease does.
/// A refusal that says the guest kept a half-taken lease (`maintenance_recovery_required_cancel_with_same_token`) is
/// released with the same token first, which is what the guest asks for, then tried again.
///
/// The Hermes engine starting up is waited for too (try-wizard#219). Every guest update asks right after a boot, while
/// the engine container is still starting, and its start looks like work to the guest's lease helper:
///   - "A Hermes command-line or terminal session is still open" (`standalone_session_busy...`): the helper calls every
///     Python process in the engine that isn't one of its two s6 services a terminal session, and the engine's own
///     start makes such processes (`python -m hermes_cli.container_boot` in cont-init, the first `hermes gateway run`
///     before it hands the gateway to s6, short-lived children of the gateway). This one is always asked again: the
///     guest never interrupts a session, and one that is really open is still refused when the window ends.
///   - "A local agent is still working" (`agent_busy...`, `backend_busy...`): while the gateway is still `starting` its
///     status has no `active_agents` yet, which the helper counts as busy. No turn can run before the engine answers,
///     so this one is asked again only while the guest's health says the engine is not reachable yet
///     (`upstream_reachable: false`, see `engineStarting`). With the engine up it stays final, as before.
/// A fresh Mac met these on its maintenance boot and rolled the bundled update back, although nobody had opened a
/// terminal and nothing was working.
enum WizardLeaseRetry {
    static let interval: TimeInterval = 5
    static let window: TimeInterval = 240
    /// Only refusals from the Mac-line lease route start this way (WizardUpdate.maintenance).
    static let leasePrefix = "Local maintenance deferred:"
    /// What the engine's own start looks like (see above): asked again while the window lasts. Checked before `final`,
    /// whose "session_busy" would also match the code.
    static let settling = [
        "command-line or terminal session",                  // standalone_session_busy_close_CLI_or_TUI_and_retry
        "standalone_session_busy",
    ]
    /// An agent at work: final, unless the engine hasn't started yet (then nothing can be working).
    static let working = [
        "is still working",                                  // agent_busy_finish_current_work_and_retry, backend_busy_or_unknown
        "agent_busy", "backend_busy",
    ]
    /// The guest's own words and codes for a refusal that waiting doesn't change. Any of these is final.
    static let final = [
        "Hermes session was started outside",                // unmanaged_session_busy_close_Hermes_sessions_and_retry
        "session_busy", "runtime_operation_in_flight",
        "maintenance_token_mismatch", "invalid_maintenance_token", "runtime_maintenance_barrier_unavailable",
        "managed_maintenance_unconfigured", "unknown_runtime_fail_closed", "owner_required", "access_required",
    ]
    static let recoveryRequired = "maintenance_recovery_required"
    /// A standard-install guest (today's WizardOS, e.g. the 0.6.0 Mac disk) has no lease route: the Host asks it what
    /// is running instead (Shared/StandardAdmission.swift, whose `unknownText` and `busyText` start with these).
    /// Right after the boot the app makes for its guest update, its answers are about that boot itself
    /// (try-wizard#306): the App Manager can't read the Agent Service yet ("couldn't check what is running"), then
    /// its own boot-time `wam app-updates` run is "App updates". The window is frozen while the update runs, so no
    /// owner work can start: asked again for the same window as the lease, and still final once it ends.
    static let standardSettling = [
        "Wizard couldn't check what is running",            // WizardStandardAdmission.unknownText
        "Wizard is working on ",                             // WizardStandardAdmission.busyText
    ]

    enum Step: Equatable { case done, retry, releaseThenRetry }

    /// What to do with one answer of the lease: nil (granted) or the refusal the Host got. `engineStarting`: the guest
    /// said its Hermes engine isn't reachable yet (asked only for a `working` refusal).
    static func step(_ reason: String?, elapsed: TimeInterval, window: TimeInterval = window, engineStarting: Bool = false) -> Step {
        guard let reason, elapsed < window else { return .done }
        if standardSettling.contains(where: { reason.hasPrefix($0) }) { return .retry }
        guard reason.hasPrefix(leasePrefix) else { return .done }
        if settling.contains(where: { reason.contains($0) }) { return .retry }
        if isWorking(reason) { return engineStarting ? .retry : .done }
        if final.contains(where: { reason.contains($0) }) { return .done }
        return reason.contains(recoveryRequired) ? .releaseThenRetry : .retry
    }
    static func isWorking(_ reason: String) -> Bool { working.contains(where: { reason.contains($0) }) }

    /// Is the guest's Hermes engine still starting? Its health (`GET /wizard/health`, the Agent Service's) says
    /// `upstream_reachable: false` until the engine's API answers. Only an explicit false counts: no answer, another
    /// shape or a reachable engine means "can't tell", and the refusal stays final. Calls back on the main queue.
    static func engineStarting(_ health: URL, _ done: @escaping (Bool) -> Void) {
        var req = URLRequest(url: health); req.timeoutInterval = 5; req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, response, _ in
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let starting = (response as? HTTPURLResponse)?.statusCode == 200 && body?["upstream_reachable"] as? Bool == false
            DispatchQueue.main.async { done(starting) }
        }.resume()
    }

    /// Ask for the lease until it is granted, refused for real, or the window ends; `done` gets the last answer.
    /// `lease` is one ask, `release` gives back a half-taken lease, `after` schedules the next ask, `engineStarting`
    /// answers whether the guest's Hermes engine is still starting (asked only after a `working` refusal).
    static func acquire(lease: @escaping (@escaping (String?) -> Void) -> Void,
                        release: @escaping (@escaping () -> Void) -> Void,
                        after: @escaping (TimeInterval, @escaping () -> Void) -> Void,
                        engineStarting: @escaping (@escaping (Bool) -> Void) -> Void = { $0(false) },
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
                guard let reason, isWorking(reason), step(reason, elapsed: elapsed, window: window, engineStarting: true) == .retry else {
                    answered(reason, elapsed, starting: false); return
                }
                engineStarting { starting in answered(reason, elapsed, starting: starting) }
            }
        }
        func answered(_ reason: String?, _ elapsed: TimeInterval, starting: Bool) {
            switch step(reason, elapsed: elapsed, window: window, engineStarting: starting) {
            case .done:
                if tries > 1 { log(reason.map { "maintenance lease still refused after \(tries) tries: \($0)" } ?? "maintenance lease granted on try \(tries)") }
                done(reason)
            case .retry:
                log("maintenance lease not ready yet (try \(tries), \(Int(elapsed)) s\(starting ? ", Hermes engine still starting" : "")): \(reason ?? "")")
                after(interval, ask)
            case .releaseThenRetry:
                log("maintenance lease half taken (try \(tries)); releasing it, then asking again")
                release { after(interval, ask) }
            }
        }
        ask()
    }
}
