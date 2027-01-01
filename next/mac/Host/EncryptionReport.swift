import Foundation

/// Tells WizardOS whether this Mac is encrypted, for Health (try-wizard#494, switch `EncryptionCheck`). WizardOS can't see
/// the Mac's disks, and the App Manager reads what arrives here from /run/wizard-host/disk.json, which is empty again
/// after every start of WizardOS. So: once per start, and again when the answer changes.
final class EncryptionReport {
    private static let recheck: TimeInterval = 10 * 60
    private let vm: VMController
    private var timer: Timer?
    private var delivered: String?
    private var readAt = Date.distantPast
    private var busy = false

    init(vm: VMController) { self.vm = vm }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// WizardOS stopped: the next start has to be told again.
    func stateChanged() { if vm.state != .running { delivered = nil } }

    func tick() {
        guard vm.state == .running, !busy else { return }
        guard WizardShared.encryptionCheckOn else {
            if delivered != nil { send(WizardMacEncryption.clearCommand) }
            return
        }
        guard delivered == nil || Date().timeIntervalSince(readAt) >= Self.recheck else { return }
        busy = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let command = WizardMacEncryption.command(WizardMacEncryptionReader.read())
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.readAt = Date()
                if command != self.delivered { self.send(command) }
            }
        }
    }

    /// An older WizardOS doesn't know the command, and one that just started may not listen yet: the next tick asks again.
    private func send(_ command: String) {
        busy = true
        vm.control(command, timeout: 20) { [weak self] reply in
            guard let self else { return }
            self.busy = false
            guard self.vm.state == .running, WizardMacEncryption.accepted(reply) else { return }
            self.delivered = command == WizardMacEncryption.clearCommand ? nil : command
            log("Mac encryption state \(self.delivered == nil ? "cleared" : "sent") for Health")
        }
    }
}
