import Foundation

/// How the Mac judges a WizardOS update from the App Manager's `update-status` answers (Host/OSUpdates.swift monitor
/// and verify). Pure, so the rules run on Linux against real answers (Tests/OSUpdateVerdict, try-wizard#412); the
/// same cases drive the fresh-guest update-now scenario's verdict (next/guest/fresh-guest-scenarios/update_verdict.py).
/// Every reason here is written to host.log as `WizardOS update failed: <reason>` and listed in next/mac/UPDATE-CHECKS.md.
enum WizardOSUpdateVerdict {
    /// How long the installer has to show itself running after `wam updates --apply` said it started (try-wizard#412).
    /// The installer runs detached: the full installer deletes install-status.json and gives its runner 10 s, and the
    /// quick path marks itself running only after its plan, so the first answers can still say "not installing" with
    /// the old release installed. Read as finished, that rolled back good updates ("reports 0.3.763 instead of 0.3.765").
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

    /// The target, or a newer release cut while the disk was copied (#696 review 4d), is installed.
    static func landed(_ st: [String: Any], target: String?) -> Bool {
        guard let installed = st["installed"] as? String else { return false }
        return installed == target || newer(installed, than: target ?? "")
    }

    /// Whether an answer ends the wait for the installer. `sawInstalling`: an earlier answer said `installing`.
    /// Not installing counts only once the install was seen running, already landed, or `startGrace` has passed.
    static func finished(_ st: [String: Any], target: String?, sawInstalling: Bool, sinceStart: TimeInterval) -> Bool {
        if st["installing"] as? Bool == true { return false }
        return sawInstalling || landed(st, target: target) || sinceStart >= startGrace
    }

    /// Why a finished install is not the update (the Mac then puts the copy back), or nil when it is.
    static func installProblem(_ st: [String: Any], target: String?, osName: String = "WizardOS") -> String? {
        let installed = st["installed"] as? String
        if st["failed"] as? Bool == true || st["interrupted"] as? Bool == true || !landed(st, target: target) {
            return (st["failure_reason"] as? String).map { "The installer said: \($0)" }
                ?? (st["interrupted"] as? Bool == true ? "The installer stopped before it finished." : nil)
                ?? "\(osName) reports \(installed ?? "no installed release") instead of \(target ?? "the new release")."
        }
        // On a Mac the install must be exactly the release: a "drift" read-back (e.g. an image that couldn't be pulled,
        // so the old one kept running) is a half-applied update, not a success. Older App Managers send no receipt.
        if let receipt = st["receipt"] as? String, receipt != "pinned" {
            return "Part of the update didn't install (the install read back as \(receipt))."
        }
        return nil
    }

    static func windowProblem(installed: String?) -> String {
        "Wizard \(installed ?? "") was installed, but the Wizard window didn't answer."
    }

    /// A short code for the reason (the web words it); the full text stays in host.log.
    static let reasonCodes: [(String, String)] = [("installer said", "installer"), ("installer stopped", "interrupted"),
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
