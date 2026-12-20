import Foundation

/// How the Mac judges a WizardOS update from the App Manager's `update-status` answers (Host/OSUpdates.swift monitor
/// and verify). Pure, so the rules run on Linux against real answers (Tests/OSUpdateVerdict, try-wizard#412); the
/// same cases drive the fresh-guest update-now scenario's verdict (next/guest/fresh-guest-scenarios/update_verdict.py).
/// Every reason here is written to host.log as `WizardOS update failed: <reason>` and listed in next/mac/UPDATE-CHECKS.md.
enum WizardOSUpdateVerdict {
    /// How long "not installing" must hold, with the new release not installed and no failure reported, before it
    /// counts as the end of the install (try-wizard#412). Counted from the start, then from the last answer that said
    /// installing. The installer runs detached: the full installer deletes install-status.json and gives its runner
    /// 10 s, and the quick path marks itself running only after its plan, so the first answers can still say "not
    /// installing" with the old release installed. Mid-install, the installer's `needs_owner` moment (e.g. Tailscale
    /// not signed in) also reads as "not installing". Read as finished, both rolled back good updates ("reports
    /// 0.3.763 instead of 0.3.765").
    static let startGrace: TimeInterval = 3 * 60
    /// How long the window's /wizard/health has to answer 200 on the new release.
    static let windowWait: TimeInterval = 5 * 60

    /// `a` is a later release than `b` (major.minor.patch, numbers only; a test-build suffix doesn't count).
    static func newer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int]? {
            let core = v.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
            let n = core.split(separator: ".").map { Int($0) }
            guard n.count == 3, !n.contains(where: { $0 == nil }) else { return nil }
            return n.map { $0 ?? 0 }
        }
        guard let x = parts(a), let y = parts(b) else { return false }
        for i in 0..<3 where x[i] != y[i] { return x[i] > y[i] }
        return false
    }

    /// A WizardOS release number (major.minor.patch, an optional test-build suffix).
    static func isVersion(_ v: String) -> Bool {
        v.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]{1,24})?$"#, options: .regularExpression) != nil
    }

    /// The release a fresh install's first setup updates to (Host/OSUpdates.swift firstSetupUpdateOnce): the newer of
    /// the one whose setup page it showed and the channel's newest, so setup never ends on an older page than it
    /// showed (Miguel, 8 Dec 2026) and the owner's first screen never offers an update (wizard-os#1746: the page comes
    /// from the disk's own release since 16 Dec, so preferring it skipped the For testers release every time).
    /// nil when that is not newer than the installed one (never backwards).
    static func firstSetupTarget(shown: String?, channel: String?, installed: String) -> String? {
        let known = [shown, channel].compactMap { $0 }.filter { isVersion($0) }
        guard var want = known.first else { return nil }
        for v in known.dropFirst() where newer(v, than: want) { want = v }
        return installed.isEmpty || newer(want, than: installed) ? want : nil
    }

    /// The target, or a newer release cut while the disk was copied (#696 review 4d), is installed.
    static func landed(_ st: [String: Any], target: String?) -> Bool {
        guard let installed = st["installed"] as? String else { return false }
        return installed == target || newer(installed, than: target ?? "")
    }

    /// Whether an answer ends the wait for the installer. `sawInstalling`: an earlier answer said `installing`.
    /// `quietFor`: seconds since the last answer that said `installing` (since the start before any did).
    /// Not installing ends it when the new release landed, when a seen install reports failed or interrupted (a failure
    /// left from an earlier attempt doesn't count before the new run shows itself), or after `startGrace` of quiet.
    static func finished(_ st: [String: Any], target: String?, sawInstalling: Bool, quietFor: TimeInterval) -> Bool {
        if st["installing"] as? Bool == true { return false }
        if landed(st, target: target) { return true }
        if sawInstalling, st["failed"] as? Bool == true || st["interrupted"] as? Bool == true { return true }
        return quietFor >= startGrace
    }

    /// Read-backs that are the release: "pinned" (exactly it) and "drift" (every core check passed; only informational
    /// ones differ, e.g. a stock Runtipi store's source commit for an app whose image is the release's). The App Manager
    /// counts both as installed (wam/updates.py installed()); "mismatch", "install-failed" and the rest are not.
    static let goodReceipts: Set<String> = ["pinned", "drift"]

    /// Why a finished install is not the update (the Mac then puts the copy back), or nil when it is.
    static func installProblem(_ st: [String: Any], target: String?, osName: String = "WizardOS") -> String? {
        let installed = st["installed"] as? String
        if st["failed"] as? Bool == true || st["interrupted"] as? Bool == true || !landed(st, target: target) {
            return (st["failure_reason"] as? String).map { "The installer said: \($0)" }
                ?? (st["interrupted"] as? Bool == true ? "The installer stopped before it finished." : nil)
                ?? "\(osName) reports \(installed ?? "no installed release") instead of \(target ?? "the new release")."
        }
        // A core check that failed (an image or the App Manager not the release's) reads back as "mismatch" and is a
        // half-applied update. "drift" is only informational checks (try-wizard#412: every 0.3.763 -> 0.3.765 style
        // update read back drift on a stock Runtipi guest and was rolled back). Older App Managers send no receipt.
        if let receipt = st["receipt"] as? String, !goodReceipts.contains(receipt) {
            return "Part of the update didn't install (the install read back as \(receipt))."
        }
        return nil
    }

    /// How long the guest's Tailscale step may take (try-wizard#461): its own limits add up to about 15 minutes (apt,
    /// the 2-minute wait for `tailscaled`, the 60 s wait for the phone link).
    static let tailscaleWait: TimeInterval = 20 * 60

    /// Why the guest's Tailscale step (wizard-ctl `tailscale-update`, next/guest/.../wizard-tailscale-update) is a
    /// failed update (the Mac then puts the copy back), or nil. Only `failed` is: `current`, `updated`, `absent` and
    /// `behind` (nothing changed) are fine, and an older guest without the step answers `unknown` (nil here).
    static func tailscaleProblem(_ res: [String: Any]?) -> String? {
        guard let res, res["state"] as? String == "failed" else { return nil }
        let why = (res["reason"] as? String).map { String($0.prefix(200)) } ?? "no reason given"
        return "Tailscale didn't come back right after its update: \(why)."
    }

    static func windowProblem(installed: String?) -> String {
        "Wizard \(installed ?? "") was installed, but the Wizard window didn't answer."
    }

    /// A short code for the reason (the web words it); the full text stays in host.log.
    /// First match wins: the Tailscale step's reason leads (its own reason can also say "didn't answer").
    static let reasonCodes: [(String, String)] = [("tailscale didn't come back", "tailscale"), ("installer said", "installer"),
        ("installer stopped", "interrupted"),
        ("part of the update", "drift"), ("reports", "version"), ("window didn", "window"), ("still running after", "timeout"),
        ("stopped during", "stopped"), ("stopped answering", "noanswer"), ("shut down cleanly", "shutdown"),
        ("free space", "space"), ("couldn't copy", "copy"), ("already up to date", "current"),
        ("already running", "running"), ("didn't answer", "noanswer"), ("didn't start", "notstarted"),
        ("did not start", "notstarted"), ("quit", "quit")]
    static func reasonCode(_ r: String?) -> String {
        guard let r = r?.lowercased() else { return "-" }
        return reasonCodes.first { r.contains($0.0) }?.1 ?? "other"
    }
}
