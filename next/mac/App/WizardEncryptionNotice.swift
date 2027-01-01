import AppKit

/// The one warning when whoever takes this Mac could read its Wizard (try-wizard#494, switch `EncryptionCheck`): the same
/// small card as the update notice, over the page and over the app's own setup screens. It blocks nothing: Later puts it
/// away until the next launch. Checked at launch, on every setup step and when the owner comes back to the app, so it
/// goes by itself once FileVault is on.
@MainActor final class WizardEncryptionNotice: NSObject {
    static let shared = WizardEncryptionNotice()
    let card = WizardUpdateCard()
    private var warning: WizardMacEncryption.Warning?
    /// What Later put away. Another warning (a drive chosen since) still shows.
    private var dismissed: String?
    private var checking = false
    private var again = false

    func attach(to root: NSView) {
        card.action.target = self; card.action.action = #selector(fix)
        card.later.target = self; card.later.action = #selector(later)
        card.attach(to: root, describedAs: "Mac encryption")
        NotificationCenter.default.addObserver(self, selector: #selector(check), name: NSApplication.didBecomeActiveNotification, object: nil)
        check()
    }

    @objc func check() {
        // A window onto a Wizard on another computer, with none on this Mac, has nothing here to protect.
        guard WizardShared.encryptionCheckOn, Store.active?.kind != .remote || WizardShared.osInstalled else { show(nil); return }
        guard !checking else { again = true; return }   // a folder or drive chosen meanwhile
        checking = true
        Task.detached(priority: .utility) {
            let report = WizardMacEncryptionReader.read()
            await MainActor.run {
                self.checking = false
                let runs247 = WizardAlwaysOnSettings.saved
                self.show(WizardMacEncryption.warning(report, choseOff: runs247?.on == true && runs247?.fileVault == .off))
                if self.again { self.again = false; self.check() }
            }
        }
    }

    private func show(_ w: WizardMacEncryption.Warning?) {
        warning = w
        if let w { card.label.stringValue = w.text; card.action.title = w.button }
        card.noticeOn = w != nil && w?.text != dismissed
    }

    @objc private func later() { dismissed = warning?.text; card.noticeOn = false }

    @objc private func fix() {
        switch warning?.fix {
        case .fileVault: WizardAlwaysOnSettings.open(.fileVault)
        case .showDrive(let mount): NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: mount)])
        case nil: break
        }
    }
}
