import AppKit
import ServiceManagement

/// Settings › Wizard › Run 24/7 on this Mac (try-wizard#453, switch `RunAlwaysOn`, off by default:
/// `defaults write org.humanitylabs.wizard.mvp RunAlwaysOn -bool YES`). On: this Mac never sleeps on power and starts
/// up after a power cut (`pmset`, one admin prompt), and launchd starts Wizard Host (which boots WizardOS) at login and
/// again if it crashes (the bundled agent, SMAppService). FileVault is the owner's choice, asked once. Off: the saved
/// pmset values go back and the agent is removed. Rules and words: Shared/AlwaysOn.swift; the why: ALWAYS-ON.md.
@MainActor
final class WizardAlwaysOnSettings: NSObject {
    static let shared = WizardAlwaysOnSettings()
    private typealias A = WizardAlwaysOn

    private var view: NSView?
    private let toggle = NSButton(checkboxWithTitle: "Run 24/7 on this Mac", target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private let missing = NSTextField(wrappingLabelWithString: "")
    private let fixButton = NSButton(title: "", target: nil, action: nil)
    private let choiceButton = NSButton(title: "FileVault choice…", target: nil, action: nil)
    private var fix: A.Fix?
    private var busy = false

    nonisolated static var agent: SMAppService { SMAppService.agent(plistName: WizardAlwaysOn.agentPlistName) }
    nonisolated static var saved: WizardAlwaysOn.Saved? { WizardAlwaysOn.parse(try? Data(contentsOf: WizardShared.alwaysOnFile)) }
    nonisolated static var isOn: Bool { WizardShared.alwaysOnOn && saved?.on == true }
    /// Settings shows the section with the switch on, and also while Run 24/7 is still on after the switch was turned
    /// off, so the owner can always turn it off (and get his settings back).
    nonisolated static var showSection: Bool { WizardShared.alwaysOnOn || saved?.on == true }

    nonisolated static func agentState(_ s: SMAppService.Status) -> WizardAlwaysOn.Agent {
        switch s {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        default: return .notRegistered
        }
    }

    /// The section the Settings window shows under Wizard (only with the switch on).
    func section() -> NSView {
        if let view { return view }
        let heading = NSTextField(labelWithString: "Run 24/7")
        heading.font = .boldSystemFont(ofSize: 13)
        let intro = NSTextField(wrappingLabelWithString:
            "For a Mac that's just for your Wizard: it stays awake on power (the screen can still turn off) and WizardOS comes back by itself after a restart or power cut, so your phone reconnects with nobody at the Mac. Turning it on restarts WizardOS once.")
        intro.textColor = .secondaryLabelColor
        toggle.target = self; toggle.action = #selector(toggled(_:))
        missing.textColor = .systemOrange
        missing.font = .systemFont(ofSize: 11)
        fixButton.target = self; fixButton.action = #selector(fixIt(_:))
        choiceButton.target = self; choiceButton.action = #selector(changeChoice(_:))
        let buttons = NSStackView(views: [fixButton, choiceButton])
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [heading, intro, toggle, status, missing, buttons])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        for l in [intro, status, missing] { l.widthAnchor.constraint(equalToConstant: 420).isActive = true }
        view = stack
        return stack
    }

    // MARK: Status

    /// Reads what is really set (pmset, the agent, FileVault, automatic login) off the main thread, then shows it.
    func refresh() {
        let saved = Self.saved
        let on = saved?.on == true
        toggle.state = on ? .on : .off
        toggle.isEnabled = !busy
        choiceButton.isHidden = !on
        guard on else {
            status.stringValue = "Off. This Mac sleeps and starts up the way macOS normally does."
            missing.isHidden = true; fixButton.isHidden = true
            return
        }
        status.stringValue = "Checking…"
        let agent = Self.agentState(Self.agent.status)
        Task.detached(priority: .userInitiated) {
            let facts = Self.readFacts(agent: agent, choice: saved?.fileVault)
            await MainActor.run { self.show(WizardAlwaysOn.status(facts)) }
        }
    }

    nonisolated static func readFacts(agent: WizardAlwaysOn.Agent, choice: WizardAlwaysOn.FileVaultChoice?) -> WizardAlwaysOn.Facts {
        let power = WizardAlwaysOn.parsePower(run("/usr/bin/pmset", ["-g", "custom"]))
        let fileVault = WizardAlwaysOn.parseFileVault(run("/usr/bin/fdesetup", ["status"]))
        let auto = run("/usr/bin/defaults", ["read", "/Library/Preferences/com.apple.loginwindow", "autoLoginUser"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return WizardAlwaysOn.Facts(power: power, agent: agent, fileVaultOn: fileVault,
                                    autoLoginUser: auto.isEmpty || auto.contains("does not exist") ? nil : auto,
                                    me: NSUserName(), choice: choice)
    }

    private func show(_ s: WizardAlwaysOn.Status) {
        guard Self.saved?.on == true else { refresh(); return }
        status.stringValue = s.headline
        missing.stringValue = s.missing.map { "• " + $0 }.joined(separator: "\n")
        missing.isHidden = s.missing.isEmpty
        fix = s.fix
        switch s.fix {
        case .loginItems: fixButton.title = "Open Login Items"
        case .usersAndGroups: fixButton.title = "Open Users & Groups"
        case .fileVault: fixButton.title = "Open FileVault Settings"
        case .turnOnAgain: fixButton.title = "Set It Up Again"
        case nil: fixButton.title = ""
        }
        fixButton.isHidden = s.fix == nil || (s.fix == .fileVault && Self.saved?.fileVault == .keep)
        NSLog("Wizard: Run 24/7 status: \(s.headline) \(s.missing.joined(separator: " | "))")
    }

    // MARK: Turning it on and off

    @objc private func toggled(_ sender: NSButton) {
        if sender.state == .on { turnOn() } else { turnOff() }
    }

    func turnOn() {
        guard WizardShared.alwaysOnOn, !busy else { return }
        busy = true; toggle.isEnabled = false
        status.stringValue = "Setting up…"
        Task.detached(priority: .userInitiated) {
            let custom = Self.run("/usr/bin/pmset", ["-g", "custom"])
            let fileVault = WizardAlwaysOn.parseFileVault(Self.run("/usr/bin/fdesetup", ["status"]))
            await MainActor.run { self.turnOn(before: WizardAlwaysOn.parsePower(custom), fileVaultOn: fileVault) }
        }
    }

    private func turnOn(before: WizardAlwaysOn.Power?, fileVaultOn: Bool?) {
        // Without the values from before, turning off couldn't put them back: change nothing.
        guard before != nil || Self.saved?.before != nil else {
            busy = false; refresh()
            WizardReset.tell("Run 24/7 wasn't turned on", "Couldn't read this Mac's power settings (pmset), so they couldn't be put back later.\n\nNothing was changed.", window: view?.window)
            return
        }
        var choice = Self.saved?.fileVault
        if fileVaultOn == true && choice == nil {
            guard let asked = askFileVault() else { busy = false; refresh(); return }
            choice = asked
        }
        let picked = choice
        // pmset first (one admin prompt): if the owner cancels it, nothing at all has changed.
        Task.detached(priority: .userInitiated) {
            let result = Self.admin(WizardAlwaysOn.pmsetCommand(WizardAlwaysOn.onPower),
                                    prompt: "WizardOS wants to keep this Mac awake on power and start it up after a power cut.")
            await MainActor.run {
                if let error = result {
                    self.busy = false
                    self.refresh()
                    if error != "cancelled" { WizardReset.tell("Run 24/7 wasn't turned on", error + "\n\nNothing was changed.", window: self.view?.window) }
                    return
                }
                // Set It Up Again keeps the first saved values: by then pmset already reads Run 24/7's own.
                let saved = WizardAlwaysOn.Saved(on: true, before: Self.saved?.before ?? before, fileVault: picked,
                                                 at: Date().timeIntervalSince1970)
                try? WizardAlwaysOn.encode(saved).write(to: WizardShared.alwaysOnFile, options: .atomic)
                if Self.agent.status != .enabled { do { try Self.agent.register() } catch { NSLog("Wizard: Run 24/7 agent register failed: \(error)") } }
                NSLog("Wizard: Run 24/7 on (before: \(before.map { "sleep \($0.sleep) autorestart \($0.autorestart)" } ?? "unknown"), FileVault \(picked?.rawValue ?? "off already"))")
                self.busy = false
                self.refresh()
                self.handOverHostToLaunchd()
                if picked == .off && fileVaultOn == true { Self.open(.fileVault) }
            }
        }
    }

    /// A Host the app launched isn't launchd's, so launchd wouldn't restart it after a crash: let it stop WizardOS
    /// cleanly and quit, then launchd starts it again (WizardOS is back in about a minute).
    private func handOverHostToLaunchd() {
        guard HostControl.isRunning, Self.agent.status == .enabled else { HostControl.ensureRunning(); return }
        NSLog("Wizard: Run 24/7: handing Wizard Host over to launchd (WizardOS restarts once)")
        HostControl.send("quit")
        Task { @MainActor in
            for _ in 0..<150 where HostControl.isRunning { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            HostControl.ensureRunning()
            self.refresh()
        }
    }

    func turnOff() {
        guard !busy else { return }
        busy = true; toggle.isEnabled = false
        status.stringValue = "Putting this Mac's settings back…"
        let saved = Self.saved
        Task.detached(priority: .userInitiated) {
            let result = Self.admin(WizardAlwaysOn.restoreCommand(saved),
                                    prompt: "WizardOS wants to put this Mac's sleep and power-failure settings back the way they were.")
            await MainActor.run {
                if let error = result {
                    self.busy = false
                    self.refresh()
                    if error != "cancelled" { WizardReset.tell("Run 24/7 is still on", error, window: self.view?.window) }
                    return
                }
                Self.removeAgent()
                try? FileManager.default.removeItem(at: WizardShared.alwaysOnFile)
                NSLog("Wizard: Run 24/7 off (restored: \(WizardAlwaysOn.restoreCommand(saved)))")
                self.busy = false
                self.refresh()
                if saved?.fileVault == .off {
                    WizardReset.tell("Run 24/7 is off",
                        "This Mac's sleep and power-failure settings are back the way they were. You turned FileVault off and automatic login on yourself for Run 24/7: you can turn them back in System Settings › Privacy & Security › FileVault and Users & Groups.",
                        window: self.view?.window)
                }
            }
        }
    }

    /// Unregistering stops the agent's Host (SIGTERM: it stops WizardOS cleanly first); the app then starts it as usual.
    static func removeAgent() {
        let a = agent
        guard a.status == .enabled || a.status == .requiresApproval else { return }
        do { try a.unregister() } catch { NSLog("Wizard: Run 24/7 agent unregister failed: \(error)") }
        guard WizardShared.osInstalled, !WizardReset.active else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            for _ in 0..<150 where HostControl.isRunning { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            if !WizardReset.active && !HostControl.isRunning { HostControl.ensureRunning() }
        }
    }

    /// Reset and Uninstall erase the folder that holds the values from before: put them back first. go = carry on.
    /// When the admin prompt is cancelled or fails, the owner sees the one command that does it and chooses.
    static func restoreBeforeErase(window: NSWindow?, _ then: @escaping (Bool) -> Void) {
        guard let saved = Self.saved, saved.on else { then(true); return }
        let command = WizardAlwaysOn.restoreCommand(saved)
        Task.detached(priority: .userInitiated) {
            let result = admin(command, prompt: "WizardOS wants to put this Mac's sleep and power-failure settings back before it erases itself.")
            await MainActor.run {
                if result == nil {
                    NSLog("Wizard: Run 24/7 settings put back before erasing (\(command))")
                    try? FileManager.default.removeItem(at: WizardShared.alwaysOnFile)
                    then(true); return
                }
                let alert = NSAlert()
                alert.messageText = "This Mac's sleep settings weren't put back"
                alert.informativeText = "Run 24/7 changed them. To put them back later, run this in Terminal:\n\nsudo \(command)"
                alert.addButton(withTitle: "Continue")
                alert.addButton(withTitle: "Cancel")
                then(alert.runModal() == .alertFirstButtonReturn)
            }
        }
    }

    // MARK: FileVault, asked once

    private func askFileVault() -> WizardAlwaysOn.FileVaultChoice? {
        let alert = NSAlert()
        alert.messageText = A.fileVaultQuestionTitle
        alert.informativeText = A.fileVaultQuestion
        alert.addButton(withTitle: A.keepButton)
        alert.addButton(withTitle: A.turnOffButton)
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .keep
        case .alertSecondButtonReturn: return .off
        default: return nil
        }
    }

    @objc private func changeChoice(_ sender: Any?) {
        guard var saved = Self.saved, saved.on, let choice = askFileVault() else { return }
        saved.fileVault = choice
        try? WizardAlwaysOn.encode(saved).write(to: WizardShared.alwaysOnFile, options: .atomic)
        if choice == .off { Self.open(.fileVault) }
        refresh()
    }

    @objc private func fixIt(_ sender: Any?) {
        guard let fix else { return }
        if fix == .turnOnAgain { turnOn(); return }
        Self.open(fix)
    }

    nonisolated static func open(_ fix: WizardAlwaysOn.Fix) {
        switch fix {
        case .loginItems: SMAppService.openSystemSettingsLoginItems()
        case .usersAndGroups:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension")!)
        case .fileVault:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?FileVault")!)
        case .turnOnAgain: break
        }
    }

    // MARK: The offer, once, on a Mac with nothing else to do (no battery: a Mac mini or Studio)

    func offerOnce(window: NSWindow?) {
        guard WizardShared.alwaysOnOn, !Self.isOn, WizardShared.osInstalled,
              !UserDefaults.standard.bool(forKey: A.offeredKey) else { return }
        Task.detached(priority: .utility) {
            let battery = WizardAlwaysOn.hasBattery(Self.run("/usr/bin/pmset", ["-g", "custom"]))
            await MainActor.run {
                guard !battery, !UserDefaults.standard.bool(forKey: A.offeredKey) else { return }
                UserDefaults.standard.set(true, forKey: A.offeredKey)
                let alert = NSAlert()
                alert.messageText = A.offerTitle
                alert.informativeText = A.offerText
                alert.addButton(withTitle: "Run 24/7")
                alert.addButton(withTitle: "Not Now")
                let answer: (NSApplication.ModalResponse) -> Void = { r in
                    if r == .alertFirstButtonReturn { self.turnOn() }
                }
                if let window { alert.beginSheetModal(for: window, completionHandler: answer) } else { answer(alert.runModal()) }
            }
        }
    }

    // MARK: System calls

    nonisolated static func run(_ tool: String, _ args: [String]) -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Runs one fixed command as an administrator (macOS asks for the password). nil = done, "cancelled", or why not.
    /// Only WizardAlwaysOn.pmsetCommand strings come here: digits and fixed words, nothing quoted from outside.
    nonisolated static func admin(_ command: String, prompt: String) -> String? {
        guard command.allSatisfy({ $0.isLetter || $0.isNumber || " /-".contains($0) }) else { return "Unexpected command" }
        let script = "do shell script \"\(command)\" with administrator privileges with prompt \"\(prompt)\""
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript"); p.arguments = ["-e", script]
        let err = Pipe(); p.standardError = err; p.standardOutput = Pipe()
        do { try p.run() } catch { return error.localizedDescription }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus == 0 { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return text.contains("-128") ? "cancelled" : "macOS said: \(text.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    /// With Run 24/7 on, Wizard Host is started through launchd (so launchd restarts it after a crash). false = the
    /// caller starts it the usual way.
    nonisolated static func kickstartHost() -> Bool {
        let out = Process(); out.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        out.arguments = ["kickstart", "gui/\(getuid())/\(WizardAlwaysOn.agentLabel)"]
        out.standardOutput = Pipe(); out.standardError = Pipe()
        do { try out.run() } catch { return false }
        out.waitUntilExit()
        return out.terminationStatus == 0
    }
}
