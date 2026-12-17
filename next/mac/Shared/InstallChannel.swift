import Foundation

/// Which WizardOS disk feed and update channel a fresh install follows (Miguel, 17 Dec 2026).
///
/// The aiwizards.com/mac Terminal installer writes two defaults before it opens the app (mac.sh, default tester path):
///   defaults write org.humanitylabs.wizard.mvp osFeedURL https://downloads.aiwizards.com/os-beta/latest.json
///   defaults write org.humanitylabs.wizard.mvp testersChannel -bool YES
/// A DMG install (Install WizardOS.pkg) never ran that script, so it read os/latest.json and the For everyone
/// channel: an older disk, updated right after launch. The app now writes the same two defaults itself on a fresh
/// install, so a plain DMG install behaves exactly like `curl -fsSL https://aiwizards.com/mac | bash`.
///
/// To go back to For everyone for new installs (when onboarding is signed off): set `testersByDefault` to false here
/// AND `BETA=` in aiwizards.com public/mac.sh. Explicit `defaults` always win: when either key is already set
/// (mac.sh `stable` writes os/latest.json and testersChannel NO; QA points osFeedURL elsewhere), nothing is written.
/// Existing Wizards on this Mac are never moved: only a fresh install (no WizardOS on this Mac, no Wizard
/// connected) is seeded.
enum WizardInstallChannel {
    /// THE switch. true = new installs use the tester disk feed and the For testers channel.
    static let testersByDefault = true

    static let appBundleID = "org.humanitylabs.wizard.mvp"
    static let downloadsBase = "https://downloads.aiwizards.com/"
    static let everyoneFeed = downloadsBase + "os/latest.json"
    static let testersFeed = downloadsBase + "os-beta/latest.json"
    static let feedKey = "osFeedURL"
    static let testersKey = "testersChannel"

    /// The feed when no `osFeedURL` default is set (an install from before this rule, or testersByDefault off).
    static func feed(override: String?) -> String {
        if let o = override?.trimmingCharacters(in: .whitespacesAndNewlines), !o.isEmpty { return o }
        return everyoneFeed
    }

    /// The defaults a fresh install writes, or [:] when nothing should change.
    /// - fresh: no WizardOS installed on this Mac and no Wizard connection saved yet.
    /// - hasFeed / hasTesters: the key is present in the app's defaults (set by mac.sh, QA or an earlier launch).
    static func seed(fresh: Bool, hasFeed: Bool, hasTesters: Bool, testersDefault: Bool = testersByDefault) -> [String: Any] {
        guard testersDefault, fresh, !hasFeed, !hasTesters else { return [:] }
        return [feedKey: testersFeed, testersKey: true]
    }
}
