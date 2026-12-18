#!/usr/bin/env python3
"""try-wizard#453: Run 24/7 on this Mac (switch RunAlwaysOn) is wired end to end and changes nothing when off.

The rules (pmset parsing, commands, saved state, status line) are XCTest-covered (Tests/AlwaysOn, `swift test` on macOS
CI). This pins the wiring the Swift tests can't see: the bundled launchd agent, the switch off by default, every
system change behind the switch and the owner's own action, the Host's clean stop under launchd, and reset removing it.
"""
import plistlib
import re
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]
ROOT = MAC.parents[1]


class AlwaysOnWiring(unittest.TestCase):
    def setUp(self):
        self.host = (MAC / 'Host/main.swift').read_text()
        self.app = (MAC / 'App/main.swift').read_text()
        self.ui = (MAC / 'App/WizardAlwaysOn.swift').read_text()
        self.settings = (MAC / 'App/WizardVMResources.swift').read_text()
        self.shared = (MAC / 'Shared/Shared.swift').read_text()
        self.rules = (MAC / 'Shared/AlwaysOn.swift').read_text()
        self.build = (MAC / 'build.sh').read_text()

    def agent_plist(self):
        m = re.search(r"<<'AGENT'\n(.*?)\nAGENT\n", self.build, re.S)
        self.assertIsNotNone(m, 'build.sh writes the agent plist from a quoted heredoc')
        return plistlib.loads(m.group(1).encode())

    def test_agent_plist_starts_the_host_restarts_it_after_a_crash_and_waits_for_its_clean_stop(self):
        p = self.agent_plist()
        self.assertIn('mkdir -p "$APP/Contents/Library/LaunchAgents"', self.build)
        self.assertIn('"$APP/Contents/Library/LaunchAgents/org.humanitylabs.wizard.mvp.host.alwayson.plist"', self.build)
        self.assertEqual(p['Label'], 'org.humanitylabs.wizard.mvp.host.alwayson')
        self.assertIn('static let agentLabel = "org.humanitylabs.wizard.mvp.host.alwayson"', self.rules)
        self.assertEqual(p['BundleProgram'], 'Contents/Library/LoginItems/Wizard Host.app/Contents/MacOS/Wizard Host')
        self.assertEqual(p['ProgramArguments'], ['Wizard Host', '--always-on'])
        self.assertIn('static let hostArgument = "--always-on"', self.rules)
        self.assertIs(p['RunAtLoad'], True)
        # Only a crash restarts it: a Host that quits, or exits because another Host runs, stays quit.
        self.assertEqual(p['KeepAlive'], {'Crashed': True})
        self.assertEqual(p['ExitTimeOut'], 120)
        self.assertIn('static let exitTimeOut = 120', self.rules)
        self.assertEqual(p['LimitLoadToSessionType'], 'Aqua')
        self.assertEqual(p['AssociatedBundleIdentifiers'], ['org.humanitylabs.wizard.mvp'])
        # The plist is written before the bundle is signed, so the signature seals it.
        self.assertLess(self.build.index('alwayson.plist" <<'), self.build.index('codesign --force'))

    def test_app_compiles_the_rules_and_the_window(self):
        app = [l for l in self.build.splitlines() if '-o "$APP/Contents/MacOS/Wizard"' in l]
        self.assertEqual(len(app), 1)
        self.assertIn('Shared/AlwaysOn.swift', app[0])
        self.assertIn('App/WizardAlwaysOn.swift', app[0])
        package = (MAC / 'Package.swift').read_text()
        self.assertIn('sources: ["AlwaysOn.swift"]', package)
        self.assertIn('path: "Tests/AlwaysOn"', package)

    def test_switch_is_off_by_default_and_read_from_the_app_domain(self):
        self.assertIn('defaults?.bool(forKey: "RunAlwaysOn") ?? false', self.shared)
        self.assertIn('static let switchKey = "RunAlwaysOn"', self.rules)

    def test_switch_off_changes_nothing(self):
        # Settings shows the section, the menu item and the offer only with the switch on.
        self.assertIn('guard WizardShared.vmResourcesOn || WizardAlwaysOnSettings.showSection else { return }', self.settings)
        self.assertIn('if WizardAlwaysOnSettings.showSection { views.append(WizardAlwaysOnSettings.shared.section()) }', self.settings)
        # ...or while Run 24/7 is still on after the switch went off, so it can always be turned off.
        self.assertIn('static var showSection: Bool { WizardShared.alwaysOnOn || saved?.on == true }', self.ui)
        self.assertIn('if WizardShared.vmResourcesOn {', self.settings)
        offer = self.ui[self.ui.index('    func offerOnce('):]
        self.assertIn('guard WizardShared.alwaysOnOn, !Self.isOn', offer)
        self.assertIn('if WizardShared.alwaysOnOn {\n                    DispatchQueue.main.asyncAfter', self.app)
        turn_on = self.ui[self.ui.index('    func turnOn()'):]
        self.assertIn('guard WizardShared.alwaysOnOn, !busy else { return }', turn_on)
        # The Host starts through launchd only with the switch on and the agent registered; else exactly as before.
        ensure = self.app[self.app.index('    static func ensureRunning()'):self.app.index('    static func send(')]
        self.assertIn('if WizardShared.alwaysOnOn, WizardAlwaysOnSettings.agent.status == .enabled, WizardAlwaysOnSettings.kickstartHost()', ensure)
        self.assertIn('NSWorkspace.shared.openApplication(at: embeddedHostURL', ensure)
        # The Host's SIGTERM handling exists only when launchd's agent started it.
        self.assertIn('if CommandLine.arguments.contains("--always-on") { stopCleanlyOnSIGTERM() }', self.host)
        # Nothing registers the agent or runs pmset outside the owner's turn-on.
        self.assertEqual(self.ui.count('.register()'), 2)
        self.assertIn('guard saved?.on == true, agent.status != .enabled else { return }', self.ui)  # restoreAgentIfOn
        self.assertNotIn('.register()', self.app)
        self.assertNotIn('pmset', self.app)
        self.assertNotIn('pmset', self.host)

    def test_turning_on_saves_the_old_values_and_turning_off_puts_them_back(self):
        self.assertIn('WizardAlwaysOn.pmsetCommand(WizardAlwaysOn.onPower)', self.ui)
        self.assertIn('before: Self.saved?.before ?? before', self.ui)
        self.assertIn('guard before != nil || Self.saved?.before != nil else {', self.ui)
        self.assertIn('WizardAlwaysOn.restoreCommand(saved)', self.ui)
        off = self.ui[self.ui.index('    func turnOff()'):self.ui.index('    static func removeAgent()')]
        self.assertIn('Self.removeAgent()', off)
        self.assertIn('removeItem(at: WizardShared.alwaysOnFile)', off)
        # Display sleep is never touched; the admin command takes only digits and fixed words.
        self.assertNotIn('displaysleep', self.rules + self.ui)
        self.assertIn("guard command.allSatisfy({ $0.isLetter || $0.isNumber || \" /-\".contains($0) })", self.ui)

    def test_filevault_is_the_owners_choice_never_turned_off_by_the_app(self):
        self.assertNotIn('fdesetup disable', self.ui + self.rules)
        self.assertNotIn('sysadminctl', self.ui + self.rules)
        self.assertNotIn('kcpassword', self.ui + self.rules)
        self.assertIn('if fileVaultOn == true && choice == nil {', self.ui)
        self.assertIn('x-apple.systempreferences:com.apple.preference.security?FileVault', self.ui)

    def test_host_stops_cleanly_when_launchd_asks(self):
        handler = self.host[self.host.index('    private func stopCleanlyOnSIGTERM()'):]
        handler = handler[:handler.index('\n    }\n') + 6]
        self.assertIn('signal(SIGTERM, SIG_IGN)', handler)
        self.assertIn('DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)', handler)
        self.assertIn('self?.quitAll()', handler)

    def test_reset_and_uninstall_put_power_back_and_remove_the_agent_before_stopping_the_host(self):
        reset = self.app[self.app.index('    @MainActor func runReset('):]
        reset = reset[:reset.index('    // MARK: Uninstall')]
        # Refusals come first; the saved values live in the folder the reset erases: restore once the Host has
        # stopped, erase only after.
        self.assertLess(reset.index('resetRefusal()'), reset.index('WizardAlwaysOnSettings.removeAgent()'))
        self.assertLess(reset.index('WizardAlwaysOnSettings.removeAgent()'), reset.index('stopHostForReset {'))
        self.assertLess(reset.index('stopHostForReset {'), reset.index('WizardAlwaysOnSettings.restoreBeforeErase('))
        self.assertLess(reset.index('WizardAlwaysOnSettings.restoreBeforeErase('), reset.index('WizardReset.launchEraser('))
        # A reset that doesn't go ahead puts the agent back (Run 24/7 is still on).
        self.assertEqual(reset.count('WizardAlwaysOnSettings.restoreAgentIfOn()'), 2)
        restore = self.ui[self.ui.index('    static func restoreBeforeErase('):]
        self.assertIn('guard let saved = Self.saved, saved.on else { then(true); return }', restore)
        self.assertIn('WizardAlwaysOn.restoreCommand(saved)', restore)
        remove = self.ui[self.ui.index('    static func removeAgent()'):]
        self.assertIn('guard a.status == .enabled || a.status == .requiresApproval else { return }', remove)
        self.assertIn('guard WizardShared.osInstalled, !WizardReset.active else { return }', remove)

    def test_planned_restart_with_filevault_on_uses_the_authenticated_restart(self):
        self.assertIn('static let authRestartArguments = ["-S", "-k", "-p", "", "/usr/bin/fdesetup", "authrestart", "-delayminutes", "0", "-inputplist"]', self.rules)
        restart = self.ui[self.ui.index('    @objc private func restartMac('):self.ui.index('    nonisolated static func wizardRunning()')]
        # The password goes only through stdin, the field is cleared, and WizardOS stops cleanly first.
        self.assertIn('NSSecureTextField', restart)
        self.assertIn('field.stringValue = ""', restart)
        self.assertLess(restart.index('HostControl.send("stop")'), restart.index('Self.authRestart(input)'))
        auth = self.ui[self.ui.index('    nonisolated static func authRestart('):]
        self.assertIn('p.standardInput = stdin', auth)
        self.assertIn('WizardAlwaysOn.authRestartArguments', auth)
        self.assertNotIn('NSLog', auth[:auth.index('\n    }\n')], 'never log what goes to stdin')
        self.assertIn('restartButton.isHidden = !fileVaultOn', self.ui)

    def test_set_it_up_again_is_hidden_when_the_switch_is_off(self):
        # turnOn() returns at once with the switch off, so the button would do nothing: only turning off is offered.
        self.assertIn('|| (s.fix == .turnOnAgain && !WizardShared.alwaysOnOn)', self.ui)
        self.assertIn('guard WizardShared.alwaysOnOn, !busy else { return }', self.ui)

    def test_refuses_an_install_with_its_own_data_home(self):
        # The agent passes no --wizard-data-home, so launchd's Host boots the default folder: refuse before any change.
        self.assertNotIn('--wizard-data-home', str(self.agent_plist()))
        body = self.ui.split('func turnOn() {', 1)[1]
        guard = body.index('UserDefaults.standard.string(forKey: "DataHome") != nil')
        self.assertLess(guard, body.index('Task.detached'))
        self.assertLess(guard, body.index('busy = true'))

    def test_the_approach_is_documented(self):
        doc = (MAC / 'ALWAYS-ON.md').read_text()
        for words in ['FileVault', 'automatic login', 'pmset -g', 'RunAlwaysOn', 'Virtualization']:
            self.assertIn(words, doc)


if __name__ == '__main__':
    unittest.main()
