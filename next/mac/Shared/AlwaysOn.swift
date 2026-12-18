import Foundation

/// Run 24/7 on this Mac (try-wizard#453, switch `RunAlwaysOn`, off by default:
/// `defaults write org.humanitylabs.wizard.mvp RunAlwaysOn -bool YES`). The rules, with no AppKit: what `pmset`
/// says, which commands turn it on and put the Mac back, and the plain status line Settings shows. The window and
/// the system calls live in App/WizardAlwaysOn.swift; how it works and why is in ALWAYS-ON.md.
enum WizardAlwaysOn {
    static let switchKey = "RunAlwaysOn"
    /// Asked once on a Mac with no battery (a Mac mini or Studio): the default that records it was asked.
    static let offeredKey = "RunAlwaysOnOffered"
    /// The launchd agent bundled in WizardOS.app (Contents/Library/LaunchAgents/<plistName>), registered with
    /// SMAppService.agent: it starts Wizard Host (which boots WizardOS) at login and again if it crashes.
    static let agentLabel = "org.humanitylabs.wizard.mvp.host.alwayson"
    static var agentPlistName: String { agentLabel + ".plist" }
    /// What the agent passes to Wizard Host, so the Host stops WizardOS cleanly when launchd asks it to stop.
    static let hostArgument = "--always-on"
    /// launchd waits this long after SIGTERM before SIGKILL: longer than the Host's 90 s clean stop of WizardOS.
    static let exitTimeOut = 120

    // MARK: Power (pmset)

    /// The two `pmset` values this feature changes, on power (AC): system sleep minutes (0 = never) and "start up
    /// automatically after a power failure" (1 = on). Display sleep is never touched.
    struct Power: Equatable, Codable {
        var sleep: Int
        var autorestart: Int
    }

    /// The values on power from `pmset -g custom`. A laptop lists "Battery Power:" and "AC Power:"; a Mac mini lists
    /// only "AC Power:" (some macOS versions no header at all). A key macOS leaves out reads as its default, off (0)
    /// for autorestart; sleep missing means the output is not pmset's and gives nil.
    static func parsePower(_ text: String) -> Power? {
        var section = ""
        var values: [String: [String: Int]] = [:]
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasSuffix(":") && !raw.hasPrefix(" ") { section = line.lowercased(); continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, let n = Int(parts[1]) else { continue }
            values[section, default: [:]][String(parts[0])] = n
        }
        let ac = values["ac power:"] ?? values[""] ?? [:]
        guard let sleep = ac["sleep"] else { return nil }
        return Power(sleep: sleep, autorestart: ac["autorestart"] ?? 0)
    }

    /// A laptop has a battery section; a Mac mini or Studio doesn't. Only those are offered Run 24/7 unasked.
    static func hasBattery(_ pmsetCustom: String) -> Bool {
        pmsetCustom.lowercased().contains("battery power:")
    }

    /// What Run 24/7 sets: never sleep on power, start up after a power failure.
    static let onPower = Power(sleep: 0, autorestart: 1)

    /// The one admin command (run with administrator privileges) that sets `power` on AC; values are numbers only.
    static func pmsetCommand(_ power: Power) -> String {
        "/usr/bin/pmset -c sleep \(max(0, power.sleep)) autorestart \(power.autorestart == 0 ? 0 : 1)"
    }

    // MARK: What is saved (always-on.json in the Wizard data folder)

    enum FileVaultChoice: String, Codable {
        /// FileVault stays on: back after macOS updates, a power cut waits for the password at the Mac.
        case keep
        /// The owner chose to turn FileVault off himself in System Settings, so a power cut comes back too.
        case off
    }

    struct Saved: Equatable, Codable {
        var on: Bool
        /// pmset's values before Run 24/7 changed them: turning it off puts exactly these back.
        var before: Power?
        var fileVault: FileVaultChoice?
        var at: Double?
    }

    static func parse(_ data: Data?) -> Saved? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }

    static func encode(_ saved: Saved) -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        return (try? e.encode(saved)) ?? Data("{}".utf8)
    }

    /// The command that puts the Mac back: the saved values, or macOS's defaults for a desktop when none were saved.
    static func restoreCommand(_ saved: Saved?) -> String {
        pmsetCommand(saved?.before ?? Power(sleep: 1, autorestart: 0))
    }

    // MARK: Status

    enum Agent: Equatable { case enabled, requiresApproval, notRegistered, notFound }

    /// What is really set on this Mac right now.
    struct Facts: Equatable {
        var power: Power?
        var agent: Agent
        /// `fdesetup status`: true = On, nil = couldn't tell.
        var fileVaultOn: Bool?
        /// The user macOS logs in by itself after it starts (loginwindow autoLoginUser), nil = none.
        var autoLoginUser: String?
        var me: String
        var choice: FileVaultChoice?
    }

    struct Status: Equatable {
        /// Every restart and power cut comes back by itself.
        var allSet: Bool
        var headline: String
        /// What is missing, one plain line each (empty when allSet).
        var missing: [String]
        /// Which System Settings place fixes the first missing thing.
        var fix: Fix?
    }

    enum Fix: Equatable { case loginItems, usersAndGroups, fileVault, turnOnAgain }

    static let allSetText = "WizardOS will come back by itself after a restart or power cut."

    static func status(_ f: Facts) -> Status {
        var missing: [String] = []
        var fix: Fix?
        func add(_ line: String, _ f: Fix) { missing.append(line); if fix == nil { fix = f } }

        switch f.agent {
        case .enabled: break
        case .requiresApproval:
            add("macOS hasn't allowed Wizard Host to start by itself yet: turn on WizardOS in System Settings › General › Login Items.", .loginItems)
        case .notRegistered, .notFound:
            add("Wizard Host isn't set to start by itself. Turn Run 24/7 off and on again.", .turnOnAgain)
        }
        if let p = f.power {
            if p.sleep != 0 { add("This Mac still goes to sleep after \(p.sleep) minute\(p.sleep == 1 ? "" : "s") on power.", .turnOnAgain) }
            if p.autorestart == 0 { add("This Mac won't start up by itself after a power cut.", .turnOnAgain) }
        } else {
            add("Couldn't read this Mac's power settings.", .turnOnAgain)
        }
        var fileVaultWaits = false
        if f.fileVaultOn == true {
            fileVaultWaits = true
            add(f.choice == .off
                ? "FileVault is still on: after a restart or power cut this Mac waits for your password before WizardOS can start. Turn it off in System Settings › Privacy & Security › FileVault."
                : "You kept FileVault on, so after a power cut or a restart from the Apple menu this Mac waits for your password at the Mac before WizardOS can start. Restarts for macOS updates, and Restart This Mac… here, come back by themselves.",
                .fileVault)
        } else if f.fileVaultOn == false, f.autoLoginUser != f.me {
            add("Automatic login is off, so after a restart this Mac waits at the login window. Turn on “Automatically log in as \(f.me)” in System Settings › Users & Groups.", .usersAndGroups)
        } else if f.fileVaultOn == nil {
            add("Couldn't tell whether FileVault is on.", .fileVault)
        }
        if missing.isEmpty { return Status(allSet: true, headline: allSetText, missing: [], fix: nil) }
        let onlyFileVaultKept = fileVaultWaits && f.choice != .off && missing.count == 1
        let headline = onlyFileVaultKept
            ? "WizardOS comes back by itself after macOS updates. After a power cut it waits for your FileVault password."
            : "WizardOS won't come back by itself after every restart or power cut yet:"
        return Status(allSet: false, headline: headline, missing: missing, fix: fix)
    }

    /// `fdesetup status` → On/Off, nil when it says neither.
    static func parseFileVault(_ text: String) -> Bool? {
        let t = text.lowercased()
        if t.contains("filevault is on") { return true }
        if t.contains("filevault is off") { return false }
        return nil
    }

    // MARK: A planned restart with FileVault on (macOS's authenticated restart)

    /// `sudo -S -k`: the password always comes from stdin (never a cached sudo ticket, so the first line is always read);
    /// fdesetup then reads Username/Password from the plist after it and restarts at once, unlocking FileVault once.
    static let authRestartArguments = ["-S", "-k", "-p", "", "/usr/bin/fdesetup", "authrestart", "-delayminutes", "0", "-inputplist"]

    /// What goes to sudo's stdin: the password line, then fdesetup's plist. nil = nothing to send.
    static func authRestartInput(user: String, password: String) -> Data? {
        guard !user.isEmpty, !password.isEmpty, !password.contains("\n"), !password.contains("\r"),
              let plist = try? PropertyListSerialization.data(fromPropertyList: ["Username": user, "Password": password],
                                                               format: .xml, options: 0) else { return nil }
        return Data((password + "\n").utf8) + plist
    }

    /// sudo's or fdesetup's refusal, in the owner's words.
    static func authRestartRefusal(_ stderr: String) -> String {
        let t = stderr.lowercased()
        if t.contains("incorrect password") || t.contains("sorry, try again") || t.contains("password attempt") {
            return "That password didn't work. Nothing was restarted."
        }
        if t.contains("not in the sudoers") { return "This Mac account isn't an administrator, so it can't restart this way." }
        if t.contains("authrestart") && t.contains("not supported") { return "This Mac doesn't support restarting without the FileVault screen." }
        return "macOS said: " + stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let restartTitle = "Restart this Mac without the FileVault screen?"
    static let restartText = """
    Your password unlocks FileVault once, for this restart only (macOS forgets it as the Mac starts, and WizardOS never \
    saves it), so the Mac starts and logs you back in by itself and WizardOS comes back. WizardOS stops cleanly first.
    """

    // MARK: Words the owner reads

    static let fileVaultQuestionTitle = "FileVault is on"
    static let fileVaultQuestion = """
    FileVault keeps this Mac's disk locked until someone types the password after it starts. With FileVault on, \
    WizardOS comes back by itself after macOS updates, but after a power cut it waits for your password at the Mac.

    To come back after power cuts too, FileVault has to be off, so anyone who takes this Mac could read its disk, \
    and automatic login has to be on. WizardOS never turns FileVault off for you: you do it yourself in System Settings.
    """
    static let keepButton = "Keep FileVault On"
    static let turnOffButton = "Turn It Off in System Settings…"

    static let offerTitle = "Is this Mac just for your Wizard?"
    static let offerText = """
    Run 24/7 keeps this Mac awake on power and brings WizardOS back by itself after a restart or power cut, so your \
    phone reconnects with nobody at the Mac. The screen can still turn off. You can turn it off any time in Settings.
    """
}
