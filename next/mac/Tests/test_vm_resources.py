#!/usr/bin/env python3
"""try-wizard#434: the VM resources setting (switch VMResources) is wired end to end and changes nothing when off.

The sizing rules themselves are XCTest-covered (Tests/VMResources, `swift test` on macOS CI); this pins the wiring
the Swift tests can't see: both binaries compile the rules, the Host asks them at every start, the switch is off by
default, and the Settings menu item exists only with the switch on.
"""
import re
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]


class VMResourcesWiring(unittest.TestCase):
    def setUp(self):
        self.host = (MAC / 'Host/main.swift').read_text()
        self.app = (MAC / 'App/main.swift').read_text()
        self.ui = (MAC / 'App/WizardVMResources.swift').read_text()
        self.shared = (MAC / 'Shared/Shared.swift').read_text()
        self.rules = (MAC / 'Shared/VMResources.swift').read_text()
        self.build = (MAC / 'build.sh').read_text()

    def test_both_binaries_compile_the_rules(self):
        lines = [l for l in self.build.splitlines() if '-o "$' in l and 'Shared/Shared.swift' in l]
        host = [l for l in lines if 'Host/main.swift' in l]
        app = [l for l in lines if 'App/main.swift' in l]
        self.assertEqual(len(host), 1)
        self.assertEqual(len(app), 1)
        self.assertIn('Shared/VMResources.swift', host[0])
        self.assertIn('Shared/VMResources.swift', app[0])
        self.assertIn('App/WizardVMResources.swift', app[0])
        package = (MAC / 'Package.swift').read_text()
        self.assertIn('sources: ["VMResources.swift"]', package)
        self.assertIn('path: "Tests/VMResources"', package)

    def test_switch_is_off_by_default_and_read_from_the_app_domain(self):
        self.assertIn('defaults?.bool(forKey: "VMResources") ?? false', self.shared)
        self.assertIn('UserDefaults(suiteName: appBundleID)', self.shared)
        self.assertIn('static let switchKey = "VMResources"', self.rules)

    def test_host_sizes_every_start_from_the_rules_and_logs_the_line(self):
        config = self.host[self.host.index('    private func makeConfiguration()'):self.host.index('    private func stableMAC()')]
        self.assertIn('WizardVMResources.resolve(switchOn: WizardShared.vmResourcesOn', config)
        self.assertIn('WizardShared.vmResourcesFile', config)
        self.assertIn('c.cpuCount = sizing.size.cpus', config)
        self.assertIn('c.memorySize = sizing.size.memory', config)
        # The old hard-coded formula lives only in WizardVMResources.shared now (one copy, XCTest-pinned).
        self.assertNotIn('min(4, max(2, cores / 2))', config)
        self.assertIn('min(4, max(2, hw.cores / 2))', self.rules)
        self.assertIn('try c.validate()', config)
        self.assertRegex(self.host, r'log\("starting WizardOS \(cpus=\\\(config\.cpuCount\) mem=\\\(config\.memorySize >> 20\)MiB\)"')
        self.assertIn('(WizardShared.vmResourcesOn ? " preset=', self.host)

    def test_host_reports_limits_and_size_only_with_the_switch_on(self):
        status = self.host[self.host.index('    private func writeStatus()'):]
        status = status[:status.index('\n    }\n')]
        self.assertIn('if WizardShared.vmResourcesOn {', status)
        self.assertIn('s["vmLimits"]', status)
        self.assertIn('s["vm"] = vm', status)

    def test_settings_item_only_with_the_switch_on(self):
        add = self.ui[self.ui.index('static func addMenuItem'):]
        add = add[:add.index('\n    }\n')]
        self.assertIn('guard WizardShared.vmResourcesOn || WizardAlwaysOnSettings.showSection else { return }', add)  # RunAlwaysOn (try-wizard#453) shares the window
        self.assertIn('"Settings…"', add)
        self.assertIn('WizardVMResourcesSettings.addMenuItem(to: appMenu)', self.app)
        self.assertIn('Restart Wizard now (about 20 seconds)', self.ui)
        self.assertIn('self?.restartLocal()', self.app)

    def test_greyed_with_a_reason(self):
        self.assertIn('presets.setEnabled(refused == nil, forSegment: i)', self.ui)
        self.assertIn('presets.setToolTip(refused, forSegment: i)', self.ui)
        self.assertIn('cpuSlider.isEnabled = sliders.cpus == nil', self.ui)
        self.assertIn('memSlider.isEnabled = sliders.memory == nil', self.ui)

    def test_switch_is_linked_to_its_issue(self):
        self.assertIn('humanitylabs-org/try-wizard#434', self.rules)
        self.assertTrue(re.search(r'defaults write org\.humanitylabs\.wizard\.mvp VMResources -bool YES', self.ui))


if __name__ == '__main__':
    unittest.main()
