// Wizard Host's encryption report (try-wizard#494) against this Mac and a stand-in WizardOS. Run by test_mac_encryption.py on
// macOS, compiled with Host/EncryptionReport.swift and the shared files it uses; only the VM and WizardShared are stand-ins.
import Foundation

enum WizardShared {
    static var encryptionCheckOn = false
    static let supportDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("No Such Wizard")
    static var activeSharedFolder: URL?
}
func log(_ message: String) { print("log", message) }

final class VMController {
    enum State { case stopped, running }
    var state = State.stopped
    var reply: Data?
    var sent: [String] = []
    func control(_ command: String, timeout: TimeInterval, _ done: @escaping (Data?) -> Void) {
        sent.append(command)
        DispatchQueue.main.async { done(self.reply) }
    }
}

func check(_ ok: Bool, _ what: String) { print(ok ? "ok" : "FAIL", what); if !ok { exit(1) } }
let vm = VMController(), report = EncryptionReport(vm: vm)
func tick() { report.tick(); RunLoop.main.run(until: Date().addingTimeInterval(1.5)) }
let yes = Data(#"{"ok": true}"#.utf8)

vm.state = .running; vm.reply = yes
tick(); check(vm.sent.isEmpty, "switch off: WizardOS is told nothing")
WizardShared.encryptionCheckOn = true
vm.state = .stopped; tick(); check(vm.sent.isEmpty, "nothing is sent while WizardOS is stopped")
vm.state = .running; vm.reply = Data("unknown\n".utf8)
tick(); tick(); check(vm.sent.count == 2, "asked again until WizardOS takes it")
vm.reply = yes
tick(); tick(); check(vm.sent.count == 3, "told once")
vm.state = .stopped; report.stateChanged(); vm.state = .running
tick(); check(vm.sent.count == 4 && vm.sent[3] == vm.sent[2], "told again after a restart")
let sent = Data(base64Encoded: String(vm.sent[3].dropFirst("host-disk ".count)))!
let facts = try! JSONSerialization.jsonObject(with: sent) as! [String: Any]
let volume = (facts["volumes"] as! [[String: Any]])[0]
print("facts", String(decoding: sent, as: UTF8.self))
check(["on", "off"].contains(facts["filevault"] as? String), "this Mac's FileVault state is known")
check(volume["startup"] as? Bool == true && volume["encrypted"] as? Bool == (facts["filevault"] as? String == "on"), "FileVault covers the Mac's own disk")
WizardShared.encryptionCheckOn = false
tick(); tick(); check(vm.sent.count == 5 && vm.sent[4] == "host-disk -", "switched off: taken away once")
print("ENCRYPTION_REPORT_OK")
