import AppKit
import Sparkle
import Darwin

/// The window is always dark (darkAqua), but a CGColor taken once from a dynamic NSColor resolves against the
/// Mac's own appearance. In Light Mode the bar was painted white behind the window's white text, so update and
/// upgrade messages were invisible. Resolve the colour whenever the bar draws, under its own appearance.
final class NoticeBarView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor }
}

/// Sparkle owns signature validation, download, atomic replacement and relaunch.
/// Wizard owns the top notice, explicit restart choice and local Host shutdown lease.
@MainActor final class WizardUpdater: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    static let shared = WizardUpdater()
    let view = NoticeBarView()
    let label = NSTextField(wrappingLabelWithString: "")
    let action = NSButton(title: "Update and restart", target: nil, action: nil)
    let later = NSButton(title: "Later", target: nil, action: nil)
    var height: NSLayoutConstraint!
    private var updater: SPUUpdater!
    private var ready: ((SPUUserUpdateChoice) -> Void)?
    private var cancel: (() -> Void)?
    private var phase = "idle"
    private var message = ""
    private var version = ""
    private var expected: UInt64 = 0
    private var received: UInt64 = 0
    private var leaseFD: Int32 = -1
    private(set) var restartAuthorized = false
    private var preparing = false
    private var ordinaryQuitPending = false
    var isRecording: () -> Bool = { false }
    // The main page owns manual mic/Right Command takes. Unknown activity
    // defers installation; the trusted page freezes new starts atomically.
    var admitWebRestart: (@escaping (Bool) -> Void) -> Void = { done in done(false) }
    var isPreparing: Bool { preparing || activatingGuest }
    /// Native recorder callbacks are synchronous. Read the live actor-owned
    /// gate only on the main thread; an unexpected background caller defers.
    nonisolated static var captureStartAllowed: Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated { !shared.isPreparing }
    }
    var onFreeze: (Bool) -> Void = { _ in }
    var qaBusy = false
    private var stoppedHost = false
    private var incomingGuest = false
    private var incomingReleaseID = ""
    private var plannedGuestActivation = false
    private(set) var activatingGuest = false
    var onGuestFinished: () -> Void = {}
    /// Upgrade progress and failure for the window's main overlay (text, failed). The window is frozen while the
    /// guest upgrades, so the overlay is the only large surface the owner sees.
    var onActivationStatus: (String, Bool) -> Void = { _, _ in }

    func attach(to root: NSView) -> NSView {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.wantsLayer = true
        root.addSubview(view)
        height = view.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: root.leadingAnchor), view.trailingAnchor.constraint(equalTo: root.trailingAnchor), view.topAnchor.constraint(equalTo: root.topAnchor), height])
        label.font = .systemFont(ofSize: 12); label.maximumNumberOfLines = 3
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // The label takes the spare width; the buttons keep their natural size (Later used to stretch across the bar).
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for button in [action, later] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        // Belt and braces: Later never grows past a normal button, whatever the label does.
        later.widthAnchor.constraint(lessThanOrEqualToConstant: 110).isActive = true
        action.target = self; action.action = #selector(updateAndRestart)
        later.target = self; later.action = #selector(laterPressed)
        for control in [label, action, later] { control.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(control) }
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14), label.topAnchor.constraint(equalTo: view.topAnchor, constant: 30), label.trailingAnchor.constraint(equalTo: action.leadingAnchor, constant: -8), action.centerYAnchor.constraint(equalTo: label.centerYAnchor), action.trailingAnchor.constraint(equalTo: later.leadingAnchor, constant: -6), later.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12), later.centerYAnchor.constraint(equalTo: label.centerYAnchor)])
        view.isHidden = true
        return view
    }
    func start() {
        do {
            try WizardRelease.read(Bundle.main.bundleURL).validate(Bundle.main.bundleURL, verifyGuestFiles: false)
            updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
            try updater.start()
            loadManual()   // try-wizard#126
            if updater.automaticallyChecksForUpdates { updater.checkForUpdatesInBackground() }
            watchLater()   // try-wizard#128
            recoverActivation()
        } catch { show("failed", "Updates unavailable — \(error.localizedDescription)", retry: true) }
    }
    /// Called before *every* local boot, including switching from a remote backend.
    /// No missing HTTP route is interpreted as idle. A running legacy Host defers.
    func admitLegacyBootstrap() -> Bool {
        guard Store.active?.kind == .thisMac, WizardShared.legacyBootstrapNeeded else { return false }
        guard !activatingGuest else { return true }
        if HostControl.isRunning || HostControl.hasForeignRunner || isRecording() || qaBusy {
            show("busy", "Quit the old Wizard Host and finish capture before upgrading this local disk.")
            return true
        }
        let alert = NSAlert()
        alert.messageText = "Upgrade this Mac’s existing Wizard?"
        alert.informativeText = "Your accounts, chats, files and installed apps stay on the existing disk. Wizard will first make a stopped-disk rollback copy, then upgrade in a restricted maintenance boot. The old agents will not start during the upgrade."
        alert.addButton(withTitle: "Upgrade existing Wizard")
        alert.addButton(withTitle: "Not now")
        guard alert.runModal() == .alertFirstButtonReturn else {
            show("deferred", "Local Wizard remains stopped. Choose This Mac again when ready to upgrade.")
            return true
        }
        let ownership = WizardDiskOwnership()
        do {
            guard !HostControl.isRunning, !HostControl.hasForeignRunner, !isRecording(), !qaBusy else {
                throw WizardUpdate.error("Activity changed while confirming; upgrade deferred")
            }
            try ownership.acquire()
            let pins = ["boot/vmlinux": "5028c424ee9fd0f4d18c38269122e30e3d084deb1b13404ab070a3f478ddd30a",
                        "boot/initrd": "b32a28fd79ea7cedea49520befe694f513fb35af53203074006a016128c3c06b"]
            for (path, digest) in pins {
                guard try WizardUpdate.sha256(WizardShared.osDir.appendingPathComponent(path)) == digest else {
                    throw WizardUpdate.error("Unknown legacy boot files; disk left untouched")
                }
            }
            let release = try WizardRelease.read(Bundle.main.bundleURL)
            try release.validate(Bundle.main.bundleURL)
            guard release.guestPatch == "mac-stack-v1",
                  FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/GuestUpdate/source/next/guest/cold-bootstrap.py").path) else {
                throw WizardUpdate.error("This app does not contain the authenticated cold bootstrap")
            }
            try FileManager.default.createDirectory(at: WizardUpdate.dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            leaseFD = open(WizardUpdate.dir.appendingPathComponent("lease").path, O_CREAT | O_RDWR, 0o600)
            guard leaseFD >= 0, flock(leaseFD, LOCK_EX | LOCK_NB) == 0 else { throw WizardUpdate.error("Another upgrade owns this disk") }
            guard !HostControl.isRunning, !HostControl.hasForeignRunner, !isRecording() else { throw WizardUpdate.error("Activity changed during validation; disk untouched") }
            preparing = true; activatingGuest = true; onFreeze(true)
            try WizardGuestActivation.snapshotStoppedDisk()
            let nonce = UUID().uuidString
            try WizardUpdate.write(["kind": "legacy-cold", "phase": "installing", "nonce": nonce,
                "diskIdentity": WizardShared.diskIdentity, "dataHome": WizardShared.supportDir.path,
                "appPath": Bundle.main.bundleURL.path, "releaseID": release.releaseID,
                "from": "0.6.1", "to": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "",
                "guestPatch": true, "applyGuest": true], WizardUpdate.journal)
            try WizardUpdate.write(["token": nonce, "admission": "cold-pid1"], WizardUpdate.maintenanceJournal)
            ownership.release()
            WizardGuestActivation.shared.onProgress = { [weak self] text in
                self?.show("guest-activating", text); self?.onActivationStatus(text, false)
            }
            WizardGuestActivation.shared.onDone = { [weak self] error in
                guard let self else { return }
                self.activatingGuest = false; self.releaseLease()
                if let error { self.onActivationStatus(error, true) }
                if error == nil {
                    // Disk-bound normal-boot receipt was persisted under ownership
                    // before launching the Host; this callback confirms live health.
                    self.onGuestFinished()
                }
                self.show(error == nil ? "installed" : "failed", error ?? "Existing Wizard upgraded; your data is preserved.")
            }
            WizardGuestActivation.shared.activate()
        } catch {
            ownership.release(); activatingGuest = false; releaseLease()
            show("failed", "Legacy upgrade deferred — \(error.localizedDescription)")
        }
        return true
    }

    // MARK: Fresh install: the bundled guest update, once (try-wizard#137)

    /// A fresh install downloads the published WizardOS disk (os/latest.json), which can be older than the guest code
    /// this app carries (Contents/Resources/GuestUpdate). Before that disk's first boot, apply the bundled code-only
    /// guest update once, the same way an app update does, so a new Mac gets the same setup page as a Mac that updated.
    static var freshInstallMarker: URL { WizardUpdate.dir.appendingPathComponent("fresh-install.json") }
    /// Called once the OS installer has put a new disk in place. `unpackedDisk`: the identity of the disk the install
    /// unpacked when that disk is the one in place (OSInstaller.unpackedDisk); the marker keeps it as `manifestDisk`, so
    /// os/manifest.json may speak for this disk only then (try-wizard#390; a reinstall that kept the old disk still moves
    /// in the new manifest).
    static func markFreshInstall(unpackedDisk: String? = nil) {
        guard let identity = WizardDiskIdentity.read(WizardShared.osDir.appendingPathComponent("disk.img")) else { return }
        try? FileManager.default.createDirectory(at: WizardUpdate.dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? WizardUpdate.write(WizardFreshGuestCode.freshMarker(diskInPlace: identity, unpackedDisk: unpackedDisk), freshInstallMarker)
    }
    static var bundledGuestBOM: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/GuestUpdate/runtime-bom.json") }
    /// try-wizard#390: whether the disk that boots already carries the guest code this app bundles. Only for a disk
    /// this install unpacked (the marker's `manifestDisk` is the disk in place): then os/manifest.json is that disk's
    /// own. nil: apply the bundled update as before.
    static func diskCarriesBundledGuest(marker: [String: Any]) -> WizardFreshGuestCode.Verdict? {
        WizardFreshGuestCode.verdict(bom: WizardUpdate.json(bundledGuestBOM),
                                     manifest: WizardUpdate.json(WizardShared.osDir.appendingPathComponent("manifest.json")),
                                     marker: marker, diskInPlace: WizardDiskIdentity.read(WizardShared.osDir.appendingPathComponent("disk.img")))
    }
    /// Before the download, for the bar's budget only: whether the feed's disk carries this app's guest code.
    static func feedPredictsSkip(_ feed: [String: Any]) -> Bool {
        WizardFreshGuestCode.verdict(bom: WizardUpdate.json(bundledGuestBOM), disk: feed) != nil
    }
    /// What the fresh-install guest update did; the window drives the bar and the install log from this one answer.
    enum FreshGuestOutcome: Equatable {
        case activating                              // it runs now (the window waits; onGuestFinished calls begin() again)
        case skipped(WizardFreshGuestCode.Verdict)   // the disk that boots already carries this code (try-wizard#390)
        case notRun                                  // nothing to apply, not this disk, or it couldn't start
    }
    /// Runs only for the disk the installer just wrote, only once (a failed try restores that stopped disk and
    /// WizardOS starts as downloaded), and only while no Host runs.
    @discardableResult
    func admitFreshGuestUpdate() -> FreshGuestOutcome {
        guard Store.active?.kind == .thisMac, WizardShared.osInstalled else { return .notRun }
        if activatingGuest { return .activating }
        var marker = WizardUpdate.json(Self.freshInstallMarker)
        guard marker["state"] as? String == "pending", marker["diskIdentity"] as? String == WizardShared.diskIdentity else { return .notRun }
        guard !HostControl.isRunning, !HostControl.hasForeignRunner, !isRecording(), !qaBusy, !preparing else { return .notRun }
        marker["state"] = "attempted"
        guard (try? WizardUpdate.write(marker, Self.freshInstallMarker)) != nil else { return .notRun }
        let ownership = WizardDiskOwnership()
        do {
            try ownership.acquire()
            let release = try WizardRelease.read(Bundle.main.bundleURL)
            guard release.guestPatch == "mac-stack-v1",
                  FileManager.default.fileExists(atPath: Self.bundledGuestBOM.path) else {
                ownership.release(); return .notRun   // this build carries no guest update: start the disk as downloaded
            }
            try release.validate(Bundle.main.bundleURL)
            try FileManager.default.createDirectory(at: WizardUpdate.dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // try-wizard#390: the disk was built from this code (or newer): no snapshot, no maintenance boot, no wait.
            // The receipt names this release and disk, so the hand-install check (admitBundledGuestUpdate) is satisfied.
            if let verdict = Self.diskCarriesBundledGuest(marker: marker) {
                try WizardUpdate.write(["kind": "code-only", "releaseID": release.releaseID, "diskIdentity": WizardShared.diskIdentity,
                                        "skipped": "disk-\(verdict.rawValue)", "at": Date().timeIntervalSince1970],
                                       WizardUpdate.dir.appendingPathComponent("guest-receipt.json"))
                marker["state"] = "skipped"; marker["reason"] = "disk-\(verdict.rawValue)"
                try? WizardUpdate.write(marker, Self.freshInstallMarker)
                ownership.release()
                NSLog("Wizard: fresh install: the disk already carries this app's guest code (%@); bundled guest update skipped", verdict.rawValue)
                return .skipped(verdict)
            }
            leaseFD = open(WizardUpdate.dir.appendingPathComponent("lease").path, O_CREAT | O_RDWR, 0o600)
            guard leaseFD >= 0, flock(leaseFD, LOCK_EX | LOCK_NB) == 0 else { throw WizardUpdate.error("Another update owns this disk") }
            guard !HostControl.isRunning, !HostControl.hasForeignRunner else { throw WizardUpdate.error("A Wizard Host started; setup goes on without the bundled update") }
            preparing = true; activatingGuest = true; onFreeze(true)
            try WizardGuestActivation.snapshotStoppedDisk()
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? ""
            try WizardUpdate.write(["kind": "fresh-install", "phase": "installing", "nonce": UUID().uuidString,
                "diskIdentity": WizardShared.diskIdentity, "dataHome": WizardShared.supportDir.path,
                "appPath": Bundle.main.bundleURL.path, "releaseID": release.releaseID,
                "from": build, "to": build, "guestPatch": true, "applyGuest": true], WizardUpdate.journal)
            ownership.release()
            WizardGuestActivation.shared.onProgress = { [weak self] raw in
                let text = WizardGuestUpdateNotice.progress(raw)   // try-wizard#228: say what a rollback does
                self?.show("guest-activating", text, quiet: true)   // the setup page's one bar covers it
                self?.onActivationStatus(text == WizardGuestUpdateNotice.rollingBack ? text : "Adding the latest \(WizardOSName.text) setup to this Mac…", false)
            }
            WizardGuestActivation.shared.onDone = { [weak self] error in
                guard let self else { return }
                self.activatingGuest = false; self.releaseLease()
                if error == nil { WizardRollbackCleanup.start() }
                // The downloaded disk is live again after a rollback: its clone protects nothing, so free its space.
                if error != nil, WizardUpdate.json(WizardUpdate.journal)["phase"] as? String == "guest-rolled-back" {
                    try? FileManager.default.removeItem(at: WizardGuestActivation.backup)
                }
                // A failed try put the downloaded disk back: carry on with it rather than stop the first start.
                // try-wizard#228: why it didn't go in, in owner words; offerBundledGuest then adds Finish updating.
                if let error { NSLog("Wizard: fresh-install guest update did not go in: %@", error) }
                // Success needs no banner on a first setup; a failure still says why (Finish updating follows).
                self.show(error == nil ? "installed" : "failed", error.map { WizardGuestUpdateNotice.freshInstallFailed($0, osName: WizardOSName.text) } ?? "Wizard is up to date", quiet: error == nil)
                self.onGuestFinished()
            }
            WizardGuestActivation.shared.activate()
            return .activating
        } catch {
            ownership.release(); activatingGuest = false; releaseLease()
            NSLog("Wizard: fresh-install guest update skipped: %@", error.localizedDescription)
            return .notRun
        }
    }
    @objc func checkForUpdates(_ sender: Any? = nil) {
        guard let updater else { return }
        if ready != nil { show("ready", "Update \(version) available — ready to restart"); return }
        if updater.canCheckForUpdates { updater.checkForUpdates() }
    }
    // Later also stops a waiting update from asking again (waitThenRetry): the owner presses Update and restart anew.
    @objc private func hideNotice() { noticeOn = false; applyNotice(); publishStatus(); waitToken = UUID(); waitingSince = nil }

    // MARK: The notice as a page notification (Jan, 7 Dec 2026)
    // The trusted Wizard page shows this notice as a macOS-style notification (wizard-ux core/notify.js) once it says
    // so with `updates.notices`; the native bar then stays hidden. Every page load starts without that claim
    // (`pageLoadStarted`), so the setup page, an error page or an older shell still get the bar.
    private(set) var noticeOn = false
    var pageNotices = false { didSet { if pageNotices != oldValue { applyNotice() } } }
    private func applyNotice() {
        let shown = noticeOn && !pageNotices
        view.isHidden = !shown; height?.constant = shown ? 94 : 0
    }
    func pageLoadStarted() { pageNotices = false }
    /// What the bar would show now, for the page; nil when the bar has nothing to say.
    var notice: [String: Any]? {
        guard noticeOn else { return nil }
        return ["text": message, "state": phase,
                "button": action.isHidden ? NSNull() : action.title as Any, "buttonEnabled": action.isEnabled && !action.isHidden,
                "later": !later.isHidden, "laterEnabled": later.isEnabled]
    }
    /// The notification's own button: exactly the bar's, with all its guards.
    func actionFromPage() -> [String: Any] {
        guard noticeOn, !action.isHidden, action.isEnabled else { return status }
        updateAndRestart(); return status
    }
    func laterFromPage() -> [String: Any] {
        guard noticeOn, !later.isHidden, later.isEnabled else { return status }
        laterPressed(); return status
    }
    /// The notification's ×: Later when the bar offers it, otherwise the notice goes away until there is news.
    func dismissFromPage() -> [String: Any] {
        if noticeOn, !later.isHidden, later.isEnabled { laterPressed() } else if noticeOn, !preparing { hideNotice() }
        return status
    }
    @objc private func laterPressed() {
        hideNotice()
        guard ready != nil, let record = readyRecord, record.build == version else { return }
        saveReady(WizardReadyUpdate.later(record, now: WizardUpdateDeadlines.now))
    }

    // MARK: Updates can't wait forever (try-wizard#128; rules in Shared/ReadyUpdate.swift, on for every Mac)

    /// The ready update's record (build, ready since, Later until, critical), kept beside ui.json so it outlives a quit.
    static var readyFile: URL { WizardUpdate.dir.appendingPathComponent("ready.json") }
    private var readyRecord: WizardReadyUpdate.Record? { WizardReadyUpdate.Record.read(WizardUpdate.json(Self.readyFile)) }
    private func saveReady(_ record: WizardReadyUpdate.Record) { try? WizardUpdate.write(record.json, Self.readyFile) }
    /// The update Sparkle found is marked `<sparkle:criticalUpdate>`.
    private var incomingCritical = false
    private var installingOnQuit = false
    private var quitAsked = false
    /// The update is ready: remember since when (the same build keeps its time, a newer one starts over). True when an
    /// unexpired Later keeps the bar hidden.
    private func noteReady() -> Bool {
        let record = WizardReadyUpdate.ready(readyRecord, build: version, critical: incomingCritical, now: WizardUpdateDeadlines.now)
        saveReady(record)
        return WizardReadyUpdate.staysHidden(record, now: WizardUpdateDeadlines.now)
    }
    /// Once a minute: a Later that ran out brings the bar back, once (not on every check).
    private func watchLater() {
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            MainActor.assumeIsolated { WizardUpdater.shared.laterTick() }
        }
    }
    private func laterTick() {
        guard ready != nil, !preparing, !installingOnQuit, let record = readyRecord, record.build == version,
              WizardReadyUpdate.showAgain(record, now: WizardUpdateDeadlines.now, barHidden: !noticeOn) else { return }
        saveReady(WizardReadyUpdate.shown(record))
        show("ready", "Update \(version) available — ready to restart")
    }
    /// Quitting with an update ready for 3+ days: true when Wizard asks first (the quit is cancelled and redone after).
    private func offerOnQuit() -> Bool {
        guard !quitAsked, ready != nil,
              WizardReadyUpdate.offerOnQuit(readyRecord, readyBuild: version, now: WizardUpdateDeadlines.now) else { return false }
        quitAsked = true
        DispatchQueue.main.async { self.askInstallOnQuit() }
        return true
    }
    private func ask(_ alert: NSAlert, _ done: @escaping (NSApplication.ModalResponse) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.attachedSheet == nil && $0.canBecomeMain }) {
            alert.beginSheetModal(for: window, completionHandler: done)
        } else { done(alert.runModal()) }
    }
    private func askInstallOnQuit() {
        guard ready != nil, !preparing else { quitWithoutUpdating(); return }
        let shown = latestVersion.isEmpty ? version : latestVersion
        // A recording, agent work or another candidate's Host: say so at once rather than offer what can't happen.
        if isRecording() || qaBusy { cannotUpdateOnQuit("Something is recording or an agent is working, so Wizard can't update now"); return }
        if HostControl.hasForeignRunner { cannotUpdateOnQuit("Another candidate's Wizard Host is running"); return }
        let alert = NSAlert()
        alert.messageText = WizardReadyUpdate.quitTitle(shown)
        alert.informativeText = WizardReadyUpdate.quitText
        alert.addButton(withTitle: WizardReadyUpdate.installAndQuit)      // default (Return)
        alert.addButton(withTitle: WizardReadyUpdate.quitWithoutUpdating)
        ask(alert) { [weak self] answer in
            guard let self else { return }
            guard answer == .alertFirstButtonReturn else { self.quitWithoutUpdating(); return }
            // Update and restart, with all its guards; installApproved quits instead of relaunching.
            self.installingOnQuit = true
            self.updateAndRestart()
        }
    }
    /// A guard said no: tell the owner why, then quit as today (the prepared update is cancelled, the old build stays).
    private func cannotUpdateOnQuit(_ reason: String) {
        installingOnQuit = false
        let alert = NSAlert()
        alert.messageText = WizardReadyUpdate.cannotTitle
        alert.informativeText = WizardReadyUpdate.cannotText(reason)
        alert.addButton(withTitle: WizardReadyUpdate.quitWithoutUpdating)
        ask(alert) { [weak self] _ in self?.quitWithoutUpdating() }
    }
    private func quitWithoutUpdating() {
        installingOnQuit = false
        DispatchQueue.main.async { NSApp.terminate(nil) }   // shouldTerminate cancels the prepared install, as before
    }

    // MARK: Hand install: the guest update this app carries and this disk hasn't received (try-wizard#162)

    /// An app dragged in from the DMG over an existing Wizard has no Sparkle journal and no fresh-install marker, so
    /// its guest update never ran. Written before an automatic try, so a failed one is offered, never looped.
    static var handInstallMarker: URL { WizardUpdate.dir.appendingPathComponent("hand-install.json") }
    static let finishText = "Finish updating Wizard (about a minute)"
    private func bundledGuestDecision() -> (WizardBundledGuestUpdate.Decision, WizardRelease?) {
        guard let release = try? WizardRelease.read(Bundle.main.bundleURL) else { return (.received, nil) }
        let carries = release.guestPatch == "mac-stack-v1" && FileManager.default.fileExists(
            atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/GuestUpdate/runtime-bom.json").path)
        let decision = WizardBundledGuestUpdate.decide(releaseID: release.releaseID, carriesGuest: carries,
            diskIdentity: WizardDiskIdentity.read(WizardShared.osDir.appendingPathComponent("disk.img")),
            receipt: WizardUpdate.json(WizardUpdate.dir.appendingPathComponent("guest-receipt.json")),
            journal: WizardUpdate.json(WizardUpdate.journal), marker: WizardUpdate.json(Self.handInstallMarker))
        return (decision, release)
    }
    /// Called on every local start after the legacy and fresh-install checks. True while the update runs (the
    /// window waits; onGuestFinished calls begin() again). With the Host already running, something recording, or
    /// a try that already failed, Wizard starts as usual and the bar offers "Finish updating Wizard".
    func admitBundledGuestUpdate() -> Bool {
        guard Store.active?.kind == .thisMac, WizardShared.osInstalled else { return false }
        if activatingGuest { return true }
        guard !preparing, !handoverActive else { return false }
        let (decision, release) = bundledGuestDecision()
        guard decision != .received, let release else { return false }
        if decision == .applyNow, !HostControl.isRunning, !HostControl.hasForeignRunner, !isRecording(), !qaBusy {
            return applyBundledGuest(release, automatic: true)
        }
        offerBundledGuest()
        return false
    }
    private func offerBundledGuest(_ text: String = WizardUpdater.finishText) {
        // Keep a failure the owner hasn't read yet (e.g. a fresh-install try), and add the way forward to it.
        if phase == "failed", noticeOn, !message.isEmpty { show("guest-pending", "\(message) \(text).", button: "Finish updating"); return }
        show("guest-pending", text, button: "Finish updating")
    }
    /// The bar's Finish updating: never during a recording or an unfinished chat; the Host stops WizardOS only when
    /// nothing runs there (the same prepare-update an in-app update uses), then the update runs.
    func finishBundledGuestUpdate() {
        guard !preparing, !activatingGuest, Store.active?.kind == .thisMac, WizardShared.osInstalled else { return }
        let (decision, release) = bundledGuestDecision()
        guard decision != .received, let release else { hideNotice(); return }
        if isRecording() || qaBusy { offerBundledGuest("Recording is on. When it ends: \(Self.finishText)"); return }
        if HostControl.hasForeignRunner { show("busy", "Another candidate's Wizard Host is running — close that candidate, then finish updating"); return }
        preparing = true
        admitWebRestart { [weak self] idle in
            guard let self, self.preparing else { return }
            guard idle, !self.isRecording(), !self.qaBusy else {
                self.preparing = false; self.onFreeze(false)
                self.offerBundledGuest("Let the chat finish or the recording end, then: \(Self.finishText)"); return
            }
            guard HostControl.isRunning else { self.preparing = false; self.applyBundledGuest(release, automatic: false); return }
            WizardUpdate.idle { [weak self] reason in
                guard let self, self.preparing else { return }
                if let reason { self.bundledStopRefused(reason); return }
                guard WizardUpdate.json(WizardShared.statusFile)["hostProtocol"] as? Int == WizardRelease.peer else {
                    self.bundledStopRefused("The running Wizard Host is from another version. Quit Wizard from its menu-bar icon and open it again"); return
                }
                let nonce = UUID().uuidString
                do {
                    try FileManager.default.createDirectory(at: WizardUpdate.dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try WizardUpdate.write(["nonce": nonce, "pid": getpid(), "peer": WizardRelease.peer, "expires": Date().timeIntervalSince1970 + 110,
                                            "appPath": Bundle.main.bundleURL.standardizedFileURL.path], WizardUpdate.request)
                } catch { self.bundledStopRefused(error.localizedDescription); return }
                self.onFreeze(true)
                let text = "Stopping \(WizardOSName.text) safely to finish updating…"
                self.show("stopping", text); self.onActivationStatus(text, false)
                HostControl.send("prepare-update")
                self.waitForBundledStop(nonce, release, Date().addingTimeInterval(105))
            }
        }
    }
    private func waitForBundledStop(_ nonce: String, _ release: WizardRelease, _ deadline: Date) {
        let response = WizardUpdate.json(WizardUpdate.response)
        if response["nonce"] as? String == nonce {
            let state = response["state"] as? String
            if state == "busy" { bundledStopRefused(response["error"] as? String ?? "Wizard is working"); return }
            if state == "failed" { bundledStopRefused(response["error"] as? String ?? "\(WizardOSName.text) could not stop safely"); return }
            if state == "stopped", !HostControl.isRunning {
                try? FileManager.default.removeItem(at: WizardUpdate.request)
                preparing = false; applyBundledGuest(release, automatic: false); return
            }
        }
        guard Date() < deadline else { bundledStopRefused("\(WizardOSName.text) didn't confirm it stopped"); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.waitForBundledStop(nonce, release, deadline) }
    }
    /// Nothing changed on the disk: Wizard carries on as it was and the bar keeps the offer.
    private func bundledStopRefused(_ reason: String) {
        try? FileManager.default.removeItem(at: WizardUpdate.request)
        preparing = false; onFreeze(false)
        if !HostControl.isRunning { onGuestFinished() }   // begin() again: it starts WizardOS (or applies, now it's stopped)
        if phase != "guest-activating", !activatingGuest { offerBundledGuest("\(reason). Then: \(Self.finishText)") }
    }
    /// The same safe path as an in-app update and the fresh-install update: stopped-disk APFS clone, a journal for
    /// this release, apply-guest-update in a maintenance boot, the receipt on success, the clone put back on failure.
    @discardableResult private func applyBundledGuest(_ release: WizardRelease, automatic: Bool) -> Bool {
        let ownership = WizardDiskOwnership()
        do {
            try ownership.acquire()
            try release.validate(Bundle.main.bundleURL)
            guard !HostControl.isRunning, !HostControl.hasForeignRunner, !isRecording(), !qaBusy else {
                throw WizardUpdate.error("Wizard started working; nothing was changed")
            }
            try FileManager.default.createDirectory(at: WizardUpdate.dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try WizardUpdate.write(["releaseID": release.releaseID, "diskIdentity": WizardShared.diskIdentity, "state": "attempted",
                                    "automatic": automatic, "at": Date().timeIntervalSince1970], Self.handInstallMarker)
            leaseFD = open(WizardUpdate.dir.appendingPathComponent("lease").path, O_CREAT | O_RDWR, 0o600)
            guard leaseFD >= 0, flock(leaseFD, LOCK_EX | LOCK_NB) == 0 else { throw WizardUpdate.error("Another update owns this disk") }
            preparing = true; activatingGuest = true; onFreeze(true)
            try WizardGuestActivation.snapshotStoppedDisk()
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
            try WizardUpdate.write(["kind": "hand-install", "phase": "installing", "nonce": UUID().uuidString,
                "diskIdentity": WizardShared.diskIdentity, "dataHome": WizardShared.supportDir.path,
                "appPath": Bundle.main.bundleURL.path, "releaseID": release.releaseID,
                "from": build, "to": build, "guestPatch": true, "applyGuest": true], WizardUpdate.journal)
            ownership.release()
            WizardGuestActivation.shared.onProgress = { [weak self] raw in
                let text = WizardGuestUpdateNotice.progress(raw)
                self?.show("guest-activating", text)
                self?.onActivationStatus(text == WizardGuestUpdateNotice.rollingBack ? text : "Finishing the update of \(WizardOSName.text) on this Mac (about a minute)…", false)
            }
            WizardGuestActivation.shared.onDone = { [weak self] error in
                guard let self else { return }
                self.activatingGuest = false; self.releaseLease()
                if error == nil { WizardRollbackCleanup.start() }
                self.onGuestFinished()
                if let error {
                    let rolledBack = WizardUpdate.json(WizardUpdate.journal)["phase"] as? String == "guest-rolled-back"
                    NSLog("Wizard: bundled guest update did not go in: %@", error)
                    self.show("guest-pending", WizardGuestUpdateNotice.finishFailed(error, rolledBack: rolledBack, osName: WizardOSName.text)
                              + " " + Self.finishText + " again later.", button: "Try again")
                } else {
                    self.show("installed", "Wizard finished updating — build \(build)")
                }
            }
            WizardGuestActivation.shared.activate()
            return true
        } catch {
            ownership.release(); activatingGuest = false; releaseLease()
            NSLog("Wizard: bundled guest update deferred: %@", error.localizedDescription)
            offerBundledGuest("\(error.localizedDescription). \(Self.finishText)")
            return false
        }
    }

    // MARK: WizardOS updates (Host/OSUpdates.swift runs them; this shows them and says when Wizard is recording)

    private var osUpdatesDir: URL { WizardShared.supportDir.appendingPathComponent("os-updates", isDirectory: true) }
    private var osUpdateSeen = ""
    func watchOSUpdates() {
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated { WizardUpdater.shared.osUpdateTick() }
        }
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in
            MainActor.assumeIsolated { WizardUpdater.shared.writeActivity() }
        }
        writeActivity()
    }
    /// The Host's Automatic update waits while Wizard records (a meeting or a voice take).
    private func writeActivity() {
        try? FileManager.default.createDirectory(at: osUpdatesDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let a: [String: Any] = ["pid": getpid(), "at": Date().timeIntervalSince1970, "recording": isRecording()]
        if let d = try? JSONSerialization.data(withJSONObject: a) {
            try? d.write(to: osUpdatesDir.appendingPathComponent("app-activity.json"), options: .atomic)
        }
    }
    /// WizardOS is updating (Host/OSUpdates.swift journal): the page shows it on every device, so the window adds
    /// no notice of its own, and expected outages (voice status) stay quiet.
    nonisolated static var osUpdating: Bool {
        let j = WizardUpdate.json(WizardShared.supportDir.appendingPathComponent("os-updates/journal.json"))
        return ["stopping", "copying", "booting", "updating", "verifying", "restoring"].contains(j["phase"] as? String ?? "")
    }
    /// The web (core/os-update-flow.js) shows WizardOS update progress and the result on every device, the Mac
    /// window included; the window adds no notice of its own.
    private func osUpdateTick() {}
    private var noticeToken = UUID()
    private func show(_ state: String, _ text: String, retry: Bool = false, button: String? = nil, waiting: String? = nil, quiet: Bool = false) {
        phase = state; message = text; label.stringValue = text; waitingFor = waiting
        // quiet: the state is recorded (ui.json, status) but no banner shows. A fresh Mac's first setup has its own
        // single progress bar on the setup page; a banner over it only added noise (Miguel, 7 Dec). A quiet state is
        // no notice, so a page that shows notifications (try-wizard#335) gets none either.
        noticeOn = !quiet; applyNotice()
        action.title = button ?? (retry ? "Retry" : "Update and restart")
        action.isEnabled = button != nil && !preparing || retry || ready != nil && !preparing
        // Offer the button only when it can do something (a ready update, a retry, finishing an update), not greyed
        // out under news.
        action.isHidden = !(button != nil || retry || ready != nil)
        later.isEnabled = !preparing
        later.isHidden = !WizardReadyUpdate.showsLater(critical: incomingCritical, phase: state)   // try-wizard#128
        try? WizardUpdate.write(snapshot, WizardUpdate.dir.appendingPathComponent("ui.json"))
        // Good news needs no answer: let it go by itself unless something newer replaced it.
        let token = UUID(); noticeToken = token
        if state == "installed" || state == "current" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, self.noticeToken == token, !self.preparing else { return }
                self.hideNotice()
            }
        }
        publishStatus()
    }
    var snapshot: [String: Any] {
        let installed = NSDictionary(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String ?? "unconfirmed"
        return ["pid": getpid(), "appPath": Bundle.main.bundleURL.path, "phase": phase, "message": message, "version": version, "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "", "installedBundleBuild": installed, "ready": ready != nil, "restartAuthorized": restartAuthorized, "dataHome": WizardShared.supportDir.path, "hostRunning": HostControl.isRunning, "recording": isRecording(), "visible": !view.isHidden, "critical": incomingCritical]
    }
    func shouldTerminate() -> NSApplication.TerminateReply {
        if restartAuthorized { return .terminateNow }
        // Sparkle otherwise installs a prepared update on an ordinary quit, outside the Host lease.
        // Cancel the pending installation first; never treat Later as permission to install on quit.
        if preparing { return .terminateCancel }
        if offerOnQuit() { return .terminateCancel }   // try-wizard#128: ready for 3+ days, ask first
        if let reply = ready { ordinaryQuitPending = true; ready = nil; reply(.skip); return .terminateCancel }
        if let cancel { ordinaryQuitPending = true; self.cancel = nil; cancel(); return .terminateCancel }
        return .terminateNow
    }
    @objc func updateAndRestart() {
        if phase == "manual", manual != nil, ready == nil { _ = openManualDownload(); return }   // try-wizard#126
        if phase == "host-recovery" { _ = retryHostHandover(); return }
        if phase == "guest-pending" && ready == nil { finishBundledGuestUpdate(); return }   // try-wizard#162
        if ready == nil { checkForUpdates(); return }
        guard !preparing else { return }
        if isRecording() || qaBusy { waitThenRetry("Recording or agent work is active — updates when it finishes"); return }
        if HostControl.hasForeignRunner {
            if installingOnQuit { cannotUpdateOnQuit("Another candidate's Wizard Host is running"); return }
            show("busy", "Another candidate's Wizard Host is running — close that candidate before updating"); return
        }
        plannedGuestActivation = incomingGuest && Store.active?.kind == .thisMac && WizardShared.osInstalled
        preparing = true
        admitWebRestart { [weak self] idle in
            guard let self, self.preparing else { return }
            guard idle, !self.isRecording(), !self.qaBusy else {
                self.preparing = false; self.onFreeze(false)
                self.waitThenRetry("Finish recording or let the chat finish loading — updates when it's done")
                return
            }
            self.onFreeze(true)
            self.prepareIdleHost()
        }
    }
    private func prepareIdleHost() {
        WizardUpdate.idle { [weak self] reason in
            guard let self else { return }
            if let reason { self.preparing = false; self.onFreeze(false); self.waitThenRetry(reason); return }
            do {
                try FileManager.default.createDirectory(at: WizardUpdate.dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                self.leaseFD = open(WizardUpdate.dir.appendingPathComponent("lease").path, O_CREAT | O_RDWR, 0o600)
                guard self.leaseFD >= 0, flock(self.leaseFD, LOCK_EX | LOCK_NB) == 0 else { throw WizardUpdate.error("Another update is already active") }
                let prior = WizardUpdate.dir.appendingPathComponent("previous.app")
                try? FileManager.default.removeItem(at: prior)
                try WizardUpdate.run("/usr/bin/ditto", [Bundle.main.bundleURL.path, prior.path])
                let nonce = UUID().uuidString
                self.stoppedHost = HostControl.isRunning
                try WizardUpdate.write(["nonce": nonce, "pid": getpid(), "peer": WizardRelease.peer, "expires": Date().timeIntervalSince1970 + 110, "appPath": Bundle.main.bundleURL.standardizedFileURL.path], WizardUpdate.request)
                try WizardUpdate.write(["nonce": nonce, "from": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "", "to": self.version, "releaseID": self.incomingReleaseID, "guestPatch": self.incomingGuest, "applyGuest": self.plannedGuestActivation, "phase": "prepared", "appPath": Bundle.main.bundleURL.path, "restartHost": self.stoppedHost, "dataHome": WizardShared.supportDir.path, "previous": prior.path], WizardUpdate.journal)
                if !self.stoppedHost { self.install(); return }
                guard WizardUpdate.json(WizardShared.statusFile)["hostProtocol"] as? Int == WizardRelease.peer else { throw WizardUpdate.error("Installed Host needs the updater bootstrap first") }
                HostControl.send("prepare-update")
                self.show("stopping", "Stopping local \(WizardOSName.text) safely before restarting…")
                self.waitForHost(nonce: nonce, deadline: Date().addingTimeInterval(105))
            } catch { self.fail(error.localizedDescription) }
        }
    }
    private func waitForHost(nonce: String, deadline: Date) {
        let response = WizardUpdate.json(WizardUpdate.response)
        if response["nonce"] as? String == nonce {
            let state = response["state"] as? String
            if state == "busy" { deferBusy(response["error"] as? String ?? "Wizard is busy — updates when it finishes"); return }
            if state == "failed" { fail(response["error"] as? String ?? "Host could not stop safely"); return }
            if state == "stopped", !HostControl.isRunning { install(); return }
        }
        guard Date() < deadline else { fail("Host shutdown was not confirmed — prior app remains installed"); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.waitForHost(nonce: nonce, deadline: deadline) }
    }
    private func install() {
        guard !isRecording(), !qaBusy, ready != nil else { fail("Activity started; restart deferred"); return }
        admitWebRestart { [weak self] idle in
            guard let self, self.preparing else { return }
            guard idle, !self.isRecording(), !self.qaBusy else { self.fail("Recording started or its state is unknown; restart deferred"); return }
            self.installApproved()
        }
    }
    private func installApproved() {
        guard !isRecording(), !qaBusy, let reply = ready else { fail("Activity started; restart deferred"); return }
        do {
            if plannedGuestActivation { try WizardGuestActivation.snapshotStoppedDisk() }
        } catch { fail(error.localizedDescription); return }
        restartAuthorized = true; ready = nil; cancel = nil
        var journal = WizardUpdate.json(WizardUpdate.journal); journal["phase"] = "installing"
        do { try WizardUpdate.write(journal, WizardUpdate.journal) } catch { restartAuthorized = false; ready = reply; fail(error.localizedDescription); return }
        if installingOnQuit {
            // Install and quit (try-wizard#128): no reply, so Sparkle installs the prepared update once Wizard has quit
            // (SPUUserDriver: "If the application terminates on its own, Sparkle will attempt to automatically install
            // the update") and doesn't relaunch it. WizardOS was stopped above; the next launch finishes the journal.
            show("installing", "Installing update and quitting…")
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return
        }
        show("installing", "Installing update and restarting…")
        reply(.install)
    }
    private func releaseLease() {
        try? FileManager.default.removeItem(at: WizardUpdate.request)
        if leaseFD >= 0 { flock(leaseFD, LOCK_UN); close(leaseFD); leaseFD = -1 }
        preparing = false; onFreeze(false)
    }
    /// The Host refused to stop WizardOS because Wizard is working (try-wizard#154): nothing failed, so put things
    /// back the way fail() does but say it updates when the work finishes, and try again by itself.
    private func deferBusy(_ text: String) {
        restartAuthorized = false; releaseLease()
        var journal = WizardUpdate.json(WizardUpdate.journal)
        if journal["phase"] as? String == "prepared" { journal["phase"] = "install-failed"; try? WizardUpdate.write(journal, WizardUpdate.journal) }
        if stoppedHost && !HostControl.isRunning { HostControl.ensureRunning() }
        waitThenRetry(text)
    }
    /// "Wizard is working on …, updates when it finishes": the owner already chose Update and restart, so it is
    /// asked again every 30 s while the update is still ready, for up to 6 hours (WAM's Update when they finish).
    private var waitingSince: Date?
    private var waitToken = UUID()
    static let busyRetryEvery: TimeInterval = 30
    static let busyRetryFor: TimeInterval = 6 * 3600
    private func waitThenRetry(_ text: String) {
        if installingOnQuit { cannotUpdateOnQuit(text); return }   // quitting: say why, don't wait
        show("busy", text, waiting: isRecording() ? "recording" : "work")
        let since = waitingSince ?? Date(); waitingSince = since
        guard Date().timeIntervalSince(since) < Self.busyRetryFor else { waitingSince = nil; return }
        let token = UUID(); waitToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyRetryEvery) { [weak self] in
            guard let self, self.waitToken == token, self.phase == "busy", self.ready != nil, !self.preparing else { return }
            self.updateAndRestart()
        }
    }
    private func fail(_ text: String) {
        restartAuthorized = false; releaseLease()
        var journal = WizardUpdate.json(WizardUpdate.journal)
        if journal["phase"] as? String == "prepared" || journal["phase"] as? String == "installing" { journal["phase"] = "install-failed"; try? WizardUpdate.write(journal, WizardUpdate.journal) }
        if stoppedHost && !HostControl.isRunning { HostControl.ensureRunning() }
        if installingOnQuit { cannotUpdateOnQuit(text); return }
        show("failed", "Update failed — \(text). Previous installed app or retained recovery bundle remains available.", retry: ready == nil)
    }
    private func recoverActivation() {
        var journal = WizardUpdate.json(WizardUpdate.journal)
        guard journal["dataHome"] as? String == WizardShared.supportDir.path else { return }
        if journal["phase"] as? String == "guest-activating" {
            activatingGuest = true; preparing = true; onFreeze(true)
            WizardGuestActivation.shared.onProgress = { [weak self] text in
                self?.show("recovering", text); self?.onActivationStatus(text, false)
            }
            WizardGuestActivation.shared.onDone = { [weak self] error in
                guard let self else { return }
                self.activatingGuest = false; self.releaseLease(); self.onGuestFinished()
                self.show("failed", error ?? "Interrupted update recovered; prior guest restored")
            }
            WizardGuestActivation.shared.recoverInterruptedActivation()
            return
        }
        guard journal["phase"] as? String == "installing" else {
            if ["prepared", "install-failed", "guest-activated", "guest-rolled-back"].contains(journal["phase"] as? String ?? "") { releaseLease() }
            if journal["phase"] as? String == "guest-activated" { WizardRollbackCleanup.start() }
            return
        }
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        guard current != journal["from"] as? String else { releaseLease(); show("failed", "Previous app preserved — installation did not complete", retry: true); return }
        do {
            let release = try WizardRelease.read(Bundle.main.bundleURL); try release.validate(Bundle.main.bundleURL)
            guard current == journal["to"] as? String, release.releaseID == journal["releaseID"] as? String,
                  (release.guestPatch != nil) == journal["guestPatch"] as? Bool else { throw WizardUpdate.error("Installed release does not match the approved transaction") }
            if release.guestPatch != nil, journal["applyGuest"] as? Bool == true {
                activatingGuest = true; preparing = true; onFreeze(true)
                WizardGuestActivation.shared.onProgress = { [weak self] text in self?.show("guest-activating", WizardGuestUpdateNotice.progress(text)) }
                WizardGuestActivation.shared.onDone = { [weak self] error in
                    guard let self else { return }
                    self.activatingGuest = false; self.releaseLease(); self.onGuestFinished()
                    if let error { NSLog("Wizard: app update's guest part did not go in: %@", error) }
                    self.show(error == nil ? "installed" : "failed", error.map { WizardGuestUpdateNotice.appUpdateFailed($0, osName: WizardOSName.text) } ?? "Wizard and local software updated — build \(current)")
                    if error == nil { WizardRollbackCleanup.start() }
                }
                WizardGuestActivation.shared.activate()
                return
            }
            releaseLease()
            if journal["restartHost"] as? Bool == true {
                show("activating", "Wizard updated; starting \(WizardOSName.text)…")
                confirmNativeHost(build: current)
            } else {
                journal["phase"] = "native-activated"; journal["installedBuild"] = current
                try WizardUpdate.write(journal, WizardUpdate.journal)
                show("installed", "Wizard updated — build \(current)")
            }
        } catch { releaseLease(); show("failed", "The update couldn't be checked. Quit Wizard and open it again. Your data is safe.", retry: false) }
    }

    // MARK: The update state for the page (try-wizard#126; rules in Shared/AppUpdateStatus.swift)

    /// Called with the status object each time it changes (main.swift sends it to the trusted page as
    /// `wizard:app-update`).
    var onStatus: ([String: Any]) -> Void = { _ in }
    private var latestVersion = ""
    private var progress: Double?
    private var waitingFor: String?
    private var lastStatus: Data?
    /// A release that can't install itself and needs the new download (an information-only Sparkle item).
    private(set) var manual: WizardAppUpdateStatus.ManualRecord?
    /// Kept beside ui.json so it outlives a quit, until the installed build reaches it.
    static var manualFile: URL { WizardUpdate.dir.appendingPathComponent("manual.json") }
    private var installedBuild: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }

    var status: [String: Any] {
        let pagePhase = WizardAppUpdateStatus.phase(phase, ready: ready != nil, manual: manual != nil)
        let latest: (version: String, build: String)? = pagePhase == "manual"
            ? manual.map { ($0.version, $0.build) } : (version.isEmpty ? nil : (latestVersion, version))
        return WizardAppUpdateStatus.object(
            installedVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            installedBuild: installedBuild, phase: pagePhase, latest: latest, progress: progress,
            checkedAt: updater?.lastUpdateCheckDate, waitingFor: waitingFor, manualURL: manual?.url, error: message,
            notice: notice, urgent: incomingCritical)   // try-wizard#128
    }
    private func publishStatus() {
        let current = status
        // Download progress moves the bar on every chunk; the page hears only real changes (progress in 1% steps).
        guard let data = try? JSONSerialization.data(withJSONObject: current, options: [.sortedKeys]), data != lastStatus else { return }
        lastStatus = data
        onStatus(current)
    }
    /// The hourly check finds the same release again: after Later the bar stays away (the page still says manual);
    /// a check the owner asked for, or a different release, shows it again.
    private func rememberManual(_ item: SUAppcastItem, asked: Bool) {
        let link = item.infoURL?.absoluteString
        if let link, !WizardAppUpdateStatus.allowsDownload(link) {
            NSLog("Wizard: the feed's download page %@ is not an aiwizards.com page; offering %@ instead", link, WizardAppUpdateStatus.defaultDownloadURL)
        }
        let record = WizardAppUpdateStatus.ManualRecord(version: item.displayVersionString, build: item.versionString,
                                                        url: WizardAppUpdateStatus.manualURL(link: link))
        let known = manual == record
        manual = record
        try? FileManager.default.createDirectory(at: WizardUpdate.dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? WizardUpdate.write(record.json, Self.manualFile)
        if known, !asked, !noticeOn { phase = "manual"; message = WizardAppUpdateStatus.manualText(record.version); publishStatus(); return }
        showManual()
    }
    private func loadManual() {
        let stored = WizardUpdate.json(Self.manualFile)
        guard !stored.isEmpty else { return }
        guard let record = WizardAppUpdateStatus.ManualRecord.read(stored, installedBuild: installedBuild) else { clearManual(); return }
        manual = record
        showManual()
    }
    private func clearManual() {
        manual = nil
        try? FileManager.default.removeItem(at: Self.manualFile)
    }
    private func showManual() {
        guard let manual else { return }
        show("manual", WizardAppUpdateStatus.manualText(manual.version), button: "Download")
    }
    /// nil when the browser opened the download page, else why not.
    func openManualDownload() -> String? {
        guard let page = manual?.url else { return "No Wizard for Mac release needs a new download." }
        guard WizardAppUpdateStatus.allowsDownload(page), let url = URL(string: page) else {
            return "That download page is not on aiwizards.com, so Wizard didn't open it."
        }
        return NSWorkspace.shared.open(url) ? nil : "The browser didn't open."
    }
    /// `updates.check`: the menu's Check for Updates…; answers the status once Sparkle has taken the check.
    func checkFromPage(_ done: @escaping ([String: Any]) -> Void) {
        checkForUpdates()
        DispatchQueue.main.async { done(self.status) }
    }
    /// `updates.install`: the bar's Update and restart, with all its guards. Refuses at once, in plain words, when
    /// it can't start now; nothing is scheduled then.
    func installFromPage() -> [String: Any] {
        let finish = phase == "guest-pending" && ready == nil
        if let reason = WizardAppUpdateStatus.installRefusal(ready: ready != nil, finishPending: finish,
                preparing: preparing || activatingGuest, recording: isRecording(), work: qaBusy,
                foreignHost: HostControl.hasForeignRunner) {
            return ["started": false, "reason": reason]
        }
        updateAndRestart()
        return ["started": true]
    }
    /// `updates.download`: opens the remembered download page (aiwizards.com only).
    func downloadFromPage() -> [String: Any] {
        if let reason = openManualDownload() { return ["opened": false, "reason": reason] }
        return ["opened": true, "url": manual?.url ?? ""]
    }

    // MARK: New Host after an app update (try-wizard#127; decisions in Shared/HostHandover.swift)

    private var handover = WizardHostHandover(startedAt: Date())
    private var handoverBuild = ""
    /// The updater is bringing up the new Host: the window waits for it instead of launching or starting one itself.
    private(set) var handoverActive = false
    /// Called with the plain recovery text when the new Host did not come up, and with nil when it came up after
    /// that (or after the updater had to replace an old Host), so the window can show or leave its own message.
    var onHostHandover: (String?) -> Void = { _ in }

    private func confirmNativeHost(build: String) {
        handoverBuild = build
        handover = WizardHostHandover(startedAt: Date())
        guard !handoverActive else { return }
        handoverActive = true
        stepNativeHost()
    }
    /// Retry from the bar or the window. False when no update handover is waiting for one.
    @discardableResult func retryHostHandover() -> Bool {
        guard !handoverBuild.isEmpty, phase == "host-recovery" || handoverActive else { return false }
        show("activating", "Starting \(WizardOSName.text)…")
        confirmNativeHost(build: handoverBuild)
        return true
    }
    private func stepNativeHost() {
        guard handoverActive else { return }
        let step = handover.next(status: WizardUpdate.json(WizardShared.statusFile), build: handoverBuild,
            peer: WizardRelease.peer, dataHome: WizardShared.supportDir.path, now: Date(),
            pidAlive: { kill($0, 0) == 0 },
            isHostProcess: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier == WizardShared.hostBundleID },
            anyHostRunning: !NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.hostBundleID).isEmpty)
        switch step {
        case .wait: break
        case .activated: finishHandover(); return
        case .probe:
            WizardShared.probeReady { ok in DispatchQueue.main.async {
                if ok { self.finishHandover() } else { self.scheduleHandoverStep() }
            } }
            return
        case .startOS: HostControl.send("start")
        case .stopOldHost(let pid):
            // A normal quit: the old Host stops WizardOS cleanly first (applicationShouldTerminate). Never forced.
            NSLog("Wizard: an older Wizard Host (pid %d) still runs after the update; asking it to quit", pid)
            NSRunningApplication(processIdentifier: pid)?.terminate()
            show("activating", "Restarting \(WizardOSName.text) with the new version…")
        case .launchHost: HostControl.ensureRunning()
        case .stalled:
            show("host-recovery", WizardHostHandover.troubleText, retry: true)
            onHostHandover(WizardHostHandover.troubleText)
        case .gaveUp:
            handoverActive = false
            show("host-recovery", WizardHostHandover.troubleText, retry: true)
            onHostHandover(WizardHostHandover.troubleText)
            return
        }
        scheduleHandoverStep()
    }
    private func scheduleHandoverStep() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.stepNativeHost() }
    }
    private func finishHandover() {
        handoverActive = false
        nativeActivated(handoverBuild)
        if handover.intervened { onHostHandover(nil) }
    }
    private func nativeActivated(_ build: String) {
        var journal = WizardUpdate.json(WizardUpdate.journal); journal["phase"] = "native-activated"; journal["installedBuild"] = build; journal["hostBuild"] = build
        do { try WizardUpdate.write(journal, WizardUpdate.journal); show("installed", "Wizard and local Host updated — build \(build)") }
        catch { show("failed", "Installed Host verified; activation receipt could not be saved") }
    }
    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        let properties = item.propertiesDictionary
        guard let text = properties["wizard:contract"] as? String, let data = text.data(using: .utf8),
              let contract = try? JSONDecoder().decode(WizardRelease.self, from: data),
              contract.schema == 1, contract.arch == "arm64", contract.minimumPeer <= WizardRelease.peer,
              contract.hostProtocol == WizardRelease.peer, contract.build == item.versionString,
              !contract.releaseID.isEmpty, item.installationType == "application" else { throw WizardUpdate.error("Incompatible release contract — prior app preserved") }
        try contract.validateMetadata()
        incomingGuest = contract.guestPatch != nil
        incomingReleaseID = contract.releaseID
    }
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) { if (error as NSError).code != 1001 { show("failed", "Update access unavailable or validation failed — \(error.localizedDescription)", retry: true) } }
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) { reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false)) }
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) { cancel = cancellation; show("checking", "Checking for updates…") }
    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        version = item.versionString; latestVersion = item.displayVersionString
        if item.isInformationOnlyUpdate { rememberManual(item, asked: state.userInitiated); reply(.dismiss); return }   // try-wizard#126
        incomingCritical = item.isCriticalUpdate   // try-wizard#128
        // A newer release that installs itself replaces a remembered one that needed a new download.
        if let manual, !WizardAppUpdateStatus.isOlder(item.versionString, than: manual.build) { clearManual() }
        show("available", "Update \(item.displayVersionString) available — downloading…")
        // Automatic download; the ready callback below keeps restart under deliberate user control.
        reply(.install)
    }
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}
    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        cancel = nil
        // Nothing installs itself, but a release that needs a new download is still waiting: keep saying so.
        if manual != nil { showManual() } else { show("current", "No compatible newer update is available", retry: true) }
        acknowledgement()
    }
    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) { cancel = nil; ready = nil; fail(error.localizedDescription); acknowledgement() }
    func showDownloadInitiated(cancellation: @escaping () -> Void) { cancel = cancellation; expected = 0; received = 0; progress = 0; show("downloading", "Update available — downloading…") }
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) { expected = expectedContentLength }
    func showDownloadDidReceiveData(ofLength length: UInt64) { received += length; progress = expected > 0 ? min(1, Double(received) / Double(expected)) : nil; show("downloading", expected > 0 ? "Update available — downloading \(min(100, Int(Double(received) / Double(expected) * 100)))%" : "Update available — downloading…") }
    func showDownloadDidStartExtractingUpdate() { cancel = nil; progress = nil; show("verifying", "Verifying and preparing update…") }
    func showExtractionReceivedProgress(_ progress: Double) { self.progress = progress; show("verifying", "Preparing update \(Int(progress * 100))%") }
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        cancel = nil; ready = reply; waitingSince = nil
        let hidden = noteReady()   // try-wizard#128
        show("ready", "Update \(version) available — ready to restart")
        if hidden { hideNotice() }   // Later until tomorrow outlives a relaunch
    }
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        show("installing", "Installing update and restarting…")
        // Installation handoff is confirmed. Quit ourselves after the deliberate
        // restart lease, rather than depending on a helper's cross-app quit event.
        if restartAuthorized && !applicationTerminated { DispatchQueue.main.async { NSApp.terminate(nil) } }
    }
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func dismissUpdateInstallation() {
        cancel = nil; ready = nil
        if !restartAuthorized { releaseLease() }
        if ordinaryQuitPending { ordinaryQuitPending = false; DispatchQueue.main.async { NSApp.terminate(nil) } }
    }
}
