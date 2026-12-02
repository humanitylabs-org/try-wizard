#!/usr/bin/env python3
"""try-wizard#234: a second macOS user's WizardOS never shows or controls the first user's Wizard.

Loopback ports are shared by every user on a Mac. The rules (who owns 127.0.0.1:48023/48030, binding them, the
owner's words) are Shared/LoopbackOwner.swift with XCTest Tests/LoopbackOwner; this checks they are wired in: the
Host doesn't boot without the ports, says so in host-status.json and its menu, never asks for an update lease without
them, every readiness probe asks first, and the window tells the owner plainly."""
import pathlib
import re
import unittest

MAC = pathlib.Path(__file__).resolve().parents[1]


def body(text, start):
    """The brace-balanced body that follows the first occurrence of `start`."""
    i = text.index(start)
    j = text.index('{', i)
    depth = 0
    for k in range(j, len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[j:k + 1]
    raise AssertionError('unbalanced ' + start)


class LoopbackOwnerWiring(unittest.TestCase):
    def setUp(self):
        self.host = (MAC / 'Host/main.swift').read_text()
        self.app = (MAC / 'App/main.swift').read_text()
        self.shared = (MAC / 'Shared/Shared.swift').read_text()
        self.build = (MAC / 'build.sh').read_text()

    def test_built_into_host_and_app_and_tested(self):
        lines = [l for l in self.build.splitlines() if 'Shared/Shared.swift' in l and '-o "$' in l]
        self.assertEqual(len(lines), 2)
        for line in lines:
            self.assertIn('Shared/LoopbackOwner.swift', line)
        pkg = (MAC / 'Package.swift').read_text()
        self.assertIn('sources: ["LoopbackOwner.swift"]', pkg)
        self.assertIn('path: "Tests/LoopbackOwner"', pkg)

    def test_bridge_binds_through_the_shared_rule_and_can_retry(self):
        bridge = body(self.host, 'final class LoopbackBridge')
        self.assertIn('WizardLoopback.listen(port: hostPort)', bridge)
        self.assertIn('if fd >= 0 { return true }', bridge, 'Try Again binds a port that is free again')
        self.assertNotIn('bind(fd', bridge, 'one bind implementation: WizardLoopback.listen')

    def test_vm_does_not_boot_without_the_ports(self):
        start = body(self.host, '    func start() {\n        guard vm == nil')
        blocked = start.index('if let blocked = startBlocker?() { fail(blocked); return }')
        self.assertLess(blocked, start.index('makeConfiguration()'))
        status = body(self.host, 'private func writeStatus()')
        self.assertIn('s["loopback"] = l', status)
        launch = body(self.host, 'func applicationDidFinishLaunching')
        self.assertIn('vm.startBlocker = { [weak self] in self?.claimLoopback() }', launch)
        self.assertLess(launch.index('vm.startBlocker'), launch.index('vm.start()'))
        self.assertNotIn('bridges.forEach { $0.start() }', launch)
        claim = body(self.host, 'func claimLoopback()')
        self.assertIn('vm.loopback = WizardLoopback.taken', claim)
        self.assertIn('vm.loopback = WizardLoopback.bound', claim)
        self.assertIn('WizardLoopback.failure(port:', claim)

    def test_no_update_lease_without_the_ports(self):
        guest = body(self.host, 'private func applyGuestUpdate()')
        self.assertLess(guest.index('guard loopbackHeld else'), guest.index('WizardLeaseRetry.acquire('))
        prepare = body(self.host, 'private func prepareUpdate()')
        self.assertRegex(prepare, r'if self\.vm\.state == [^\n]*\|\| !loopbackHeld \{ stopWhenIdle\(nil\) \}')
        launch = body(self.host, 'func applicationDidFinishLaunching')
        self.assertIn('self.vm.state == .running, self.loopbackHeld', launch, 'no lease release to someone else either')

    def test_every_readiness_probe_asks_whose_ports_first(self):
        probe = body(self.shared, 'static func probeReady')
        self.assertTrue(probe.lstrip('{ \n').startswith('guard loopbackAccess == .ours else { done(false); return }'))
        self.assertIn('WizardLoopback.access(status: WizardUpdate.json(statusFile), alive: { kill($0, 0) == 0 })', self.shared)

    def test_window_and_menus_say_it_plainly(self):
        connect = body(self.app, 'func connectLocal()')
        self.assertIn('WizardLoopback.isTaken(error)', connect)
        self.assertIn('is open for another user', connect)
        self.assertIn('("Quit Wizard", #selector(self.quitWizard))', connect)
        failed = body(self.app, 'private func loadFailed')
        self.assertIn('if case .taken = WizardShared.loopbackAccess { self?.connectLocal() }', failed)
        self.assertIn('is running for another user on this Mac', body(self.app, 'func statusLine()'))
        self.assertIn('is running for another user on this Mac', body(self.host, 'func refresh()'))


if __name__ == '__main__':
    unittest.main(verbosity=2)
