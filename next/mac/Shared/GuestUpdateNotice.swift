import Foundation

/// What the window says when a WizardOS guest update doesn't go in (try-wizard#228).
///
/// A failed guest update ends with a technical reason from the Host or the guest, for example
/// "Prior guest restored — Local maintenance deferred: A Hermes command-line or terminal session is still open. Finish
/// and close it normally, then retry. It has not been interrupted." On a brand-new Mac nobody has opened a terminal, so
/// that text told the owner nothing they could act on, and while the rollback ran (a clean stop, the previous disk put
/// back, a normal boot: several minutes) the window only said "Activation failed; stopping safely to restore the prior
/// disk…", which looked stuck. These rules turn the reason into owner words: why it didn't go in and what to do. The
/// raw reason still goes to the log (`NSLog`) for whoever looks into it.
enum WizardGuestUpdateNotice {
    /// Shown for the whole rollback after a failed try, instead of the old "stopping safely to restore the prior disk".
    static let rollingBack = "The update didn't go in this time. Putting WizardOS back the way it was, with all your data; this can take a few minutes…"

    /// The activation's own rollback line (App/WizardGuestActivation.swift `finish`), which the bar used to show as is.
    static let activationFailedPrefix = "Activation failed; stopping safely"
    /// A progress line from the guest activation as the owner sees it: the rollback line becomes `rollingBack`.
    static func progress(_ text: String) -> String { text.hasPrefix(activationFailedPrefix) ? rollingBack : text }

    /// Prefixes the update path puts in front of the guest's or the Host's own words.
    static let wrappers = ["Prior guest restored and left stopped — ", "Prior guest restored — ", "Local maintenance deferred: "]

    /// The guest's or the Host's reason without the wrappers above.
    static func core(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed {
            changed = false
            for wrapper in wrappers {
                let prefix = wrapper.trimmingCharacters(in: .whitespaces)   // a reason can be empty: "Prior guest restored —"
                guard text.hasPrefix(prefix) else { continue }
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines); changed = true
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Why the update didn't go in, in owner words (no trailing full stop). Known reasons only; anything else keeps its
    /// own words, so nothing is hidden. What to do comes with it: the bar's Finish updating button and line.
    static func reason(_ raw: String) -> String {
        let text = core(raw)
        let has = { (needles: [String]) in needles.contains { text.localizedCaseInsensitiveContains($0) } }
        // Order matters: "session_busy" is part of both session codes, and the outside-session one is a real session.
        if has(["Hermes session was started outside", "unmanaged_session_busy"]) {
            return "a Hermes session started outside WizardOS is open; close it first"
        }
        // On a new Mac this is the Hermes engine's own start-up (try-wizard#219), which the Host waits out for up to
        // 4 minutes; a terminal someone really left open looks the same to the guest.
        if has(["command-line or terminal session", "standalone_session_busy"]) {
            return "WizardOS was still starting up (or a Hermes terminal was open)"
        }
        if has(["is still working", "agent_busy", "backend_busy"]) {
            return "an agent was still working, and WizardOS never interrupts one"
        }
        if has(["runtime_operation_in_flight"]) {
            return "WizardOS was busy starting or stopping an agent"
        }
        if has(["did not become ready", "did not start within", "did not pass health checks", "did not reconnect",
                "did not finish within", "did not establish its launch fence"]) {
            return "WizardOS took too long to start"
        }
        if has(["Another Host", "Another update owns this disk", "Wizard Host is running", "Wizard Host started"]) {
            return "another copy of WizardOS was running on this Mac; quit it first"
        }
        return text.isEmpty ? "something went wrong while adding it" : text
    }

    /// The fresh-install notice: the downloaded WizardOS goes on starting, setup continues, and the bar offers Finish
    /// updating (WizardUpdater appends that line and button).
    static func freshInstallFailed(_ raw: String, osName: String = "WizardOS") -> String {
        "The latest \(osName) setup couldn't be added yet: \(reason(raw)). Nothing was lost, and setup goes on."
    }

    /// A Finish updating try (an app installed by hand, or a later try) that didn't go in.
    static func finishFailed(_ raw: String, rolledBack: Bool, osName: String = "WizardOS") -> String {
        "Wizard couldn't finish updating: \(reason(raw)). "
            + (rolledBack ? "Your previous \(osName) disk is back, with your data." : "Your previous disk is kept.")
    }

    /// An in-app update whose new app is installed but whose guest part didn't go in.
    static func appUpdateFailed(_ raw: String, osName: String = "WizardOS") -> String {
        "Wizard updated, but the latest \(osName) setup couldn't be added yet: \(reason(raw)). Nothing was lost, and \(osName) starts as it was."
    }
}
