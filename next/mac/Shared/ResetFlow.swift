import AppKit

/// Reset WizardOS… (try-wizard#249): the switch, the two-step confirmation and the erase, shared by the WizardOS app
/// (its app menu) and Wizard Host (its menu-bar menu). The rules (what is erased, what never is, when to refuse) are
/// in Shared/ResetPlan.swift.
///
/// On for everyone (try-wizard#249 show-and-tell): the item shows in both menus with no switch to flip.
enum WizardReset {
    /// The Host's answer to the app's `reset` command: {state: stopping|refused, error}.
    static var responseFile: URL { WizardShared.supportDir.appendingPathComponent("reset-response.json") }
    /// Set while a reset runs in the app: nothing may start Wizard Host again.
    static var active = false

    enum Choice { case cancel, backUp, erase(trash: Bool) }

    /// The plan for this Mac right now: resolved paths, the folders as they are.
    static func currentPlan() -> WizardResetPlan.Plan { WizardResetPlan.plan(currentFacts()) }
    /// Uninstall WizardOS…: Reset's plan plus the old Wizard data folder (the aiwizards.com/mac uninstall list).
    static func currentUninstallPlan() -> WizardResetPlan.Plan { WizardResetPlan.uninstallPlan(currentFacts()) }

    static func currentFacts() -> WizardResetPlan.Facts {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let support = WizardShared.supportDir.resolvingSymlinksInPath()
        var entries: [String: [String]] = [:]
        for folder in WizardResetPlan.libraryFolders {
            let dir = home.appendingPathComponent("Library", isDirectory: true).appendingPathComponent(folder, isDirectory: true)
            entries[folder] = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        }
        let facts = WizardResetPlan.Facts(
            home: home, supportDir: support,
            filesFolder: WizardShared.filesFolder?.resolvingSymlinksInPath(),
            supportEntries: (try? fm.contentsOfDirectory(atPath: support.path)) ?? [],
            libraryEntries: entries)
        return facts
    }

    /// Starts the detached eraser; it waits for `pids` to exit first. False = it couldn't start (nothing erased).
    static func launchEraser(_ plan: WizardResetPlan.Plan, waitFor pids: [pid_t]) -> Bool {
        for kept in plan.keep { NSLog("Wizard reset: keeping \(kept.path.path) (\(kept.reason))") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", WizardResetPlan.helperScript, "wizard-reset", pids.map { String($0) }.joined(separator: " ")]
            + plan.delete.map(\.path)
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); return true } catch { NSLog("Wizard reset: couldn't start the eraser: \(error)"); return false }
    }

    /// Moves the WizardOS app to the Trash (Finder's Put Back still works). False = it stays where it is.
    @discardableResult
    static func trashApp(_ app: URL) -> Bool {
        guard app.pathExtension == "app", !app.path.contains("/.Trash/") else { return false }
        do { try FileManager.default.trashItem(at: app, resultingItemURL: nil); return true }
        catch { NSLog("Wizard reset: couldn't move \(app.path) to the Trash: \(error)"); return false }
    }

    /// Uninstall: moves every copy of the app the aiwizards.com/mac uninstall removes (and the Dock launchers) to
    /// the Trash. Returns what stayed (couldn't be moved, e.g. a copy in /Applications this user can't change).
    @discardableResult
    static func trashForUninstall(running: URL) -> [URL] {
        let fm = FileManager.default
        var left: [URL] = []
        for url in WizardResetPlan.uninstallTrash(home: fm.homeDirectoryForCurrentUser, running: running)
        where fm.fileExists(atPath: url.path) {
            do { try fm.trashItem(at: url, resultingItemURL: nil) }
            catch { NSLog("Wizard uninstall: couldn't move \(url.path) to the Trash: \(error)"); left.append(url) }
        }
        return left
    }

    /// Uninstall WizardOS…, right under Reset WizardOS… (both last in the menu, no shortcut).
    @MainActor static func addUninstallMenuItem(to menu: NSMenu, target: AnyObject, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: "Uninstall \(WizardOSName.text)…", action: action, keyEquivalent: "")
        item.target = target
        menu.addItem(item)
        return item
    }

    /// The one clear confirmation: what goes, what stays. Cancel is the default (Return and Esc never uninstall).
    @MainActor static func confirmUninstall(window: NSWindow?, localWizard: Bool, done: @escaping (Bool) -> Void) {
        let name = WizardOSName.text
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = "Uninstall \(name) from this Mac?"
        a.informativeText = WizardResetPlan.uninstallWarning(
            localWizard: localWizard, filesFolder: WizardShared.activeSharedFolder.map { ($0.path as NSString).abbreviatingWithTildeInPath })
        let cancel = a.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let go = a.addButton(withTitle: "Uninstall")
        go.hasDestructiveAction = true
        go.keyEquivalent = ""
        uninstallAlert = a
        let finish = { (r: NSApplication.ModalResponse) in uninstallAlert = nil; done(r == .alertSecondButtonReturn) }
        if let window { a.beginSheetModal(for: window) { finish($0) } }
        else { NSApp.activate(ignoringOtherApps: true); finish(a.runModal()) }
    }
    /// The Uninstall alert on screen now (QA hooks).
    @MainActor static var uninstallAlert: NSAlert?

    @MainActor static func tell(_ title: String, _ text: String, window: NSWindow?) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.addButton(withTitle: "OK")
        if let window { a.beginSheetModal(for: window, completionHandler: nil) } else { NSApp.activate(ignoringOtherApps: true); a.runModal() }
    }

    /// The menu item, last in the menu below its own separator.
    @MainActor static func addMenuItem(to menu: NSMenu, target: AnyObject, action: Selector) -> NSMenuItem {
        let gap = NSMenuItem.separator()
        let item = NSMenuItem(title: "Reset \(WizardOSName.text)…", action: action, keyEquivalent: "")
        item.target = target
        menu.addItem(gap); menu.addItem(item)
        return item
    }

    @MainActor private static var flow: WizardResetConfirmation?

    /// Step 1 (what goes, what stays; Back Up First; Also move to the Trash) and step 2 (type RESET). Cancel is the
    /// default everywhere: Return and Esc never erase anything. `window` = sheets on that window, nil = alert windows.
    @MainActor static func confirm(window: NSWindow?, localWizard: Bool, offerBackUp: Bool, backUpNote: String? = nil,
                        done: @escaping (Choice) -> Void) {
        guard flow == nil else { return }
        let f = WizardResetConfirmation(window: window, localWizard: localWizard, offerBackUp: offerBackUp, backUpNote: backUpNote)
        flow = f
        f.start { choice in flow = nil; done(choice) }
    }
    /// The alert on screen now (QA hooks drive it like a person would).
    @MainActor static var current: NSAlert? { flow?.alert }
    @MainActor static var currentField: NSTextField? { flow?.field }
    @MainActor static func fieldChanged() { flow?.sync() }
}

@MainActor
final class WizardResetConfirmation: NSObject, NSTextFieldDelegate {
    let window: NSWindow?
    let localWizard: Bool
    let offerBackUp: Bool
    let backUpNote: String?
    private(set) var alert: NSAlert?
    private(set) var field: NSTextField?
    private var erase: NSButton?

    init(window: NSWindow?, localWizard: Bool, offerBackUp: Bool, backUpNote: String?) {
        self.window = window; self.localWizard = localWizard; self.offerBackUp = offerBackUp; self.backUpNote = backUpNote
    }

    private var keys: Any?

    /// Return, Enter and Esc always mean Cancel here, also while the RESET field has the keyboard (a text field
    /// otherwise eats Return, and a first button titled Cancel loses NSAlert's own Esc).
    private func show(_ a: NSAlert, _ done: @escaping (NSApplication.ModalResponse) -> Void) {
        alert = a
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak a] e in
            guard let a, e.window === a.window, [36, 76, 53].contains(e.keyCode) else { return e }
            a.buttons.first?.performClick(nil)
            return nil
        }
        let finish = { (r: NSApplication.ModalResponse) in
            if let k = self.keys { NSEvent.removeMonitor(k); self.keys = nil }
            self.alert = nil
            done(r)
        }
        if let window { a.beginSheetModal(for: window) { r in finish(r) } }
        else { NSApp.activate(ignoringOtherApps: true); finish(a.runModal()) }
    }

    func start(_ done: @escaping (WizardReset.Choice) -> Void) {
        let name = WizardOSName.text
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = "Reset \(name) on this Mac?"
        var text = WizardResetPlan.warning(localWizard: localWizard,
                                           filesFolder: WizardShared.activeSharedFolder.map { ($0.path as NSString).abbreviatingWithTildeInPath })
        if offerBackUp { text += "\n\nBack up first if you may want this Wizard again." + (backUpNote.map { " " + $0 } ?? "") }
        a.informativeText = text
        // First button = default (Return); a button titled Cancel also answers Esc.
        let cancel = a.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let go = a.addButton(withTitle: "Continue…")
        go.hasDestructiveAction = true
        go.keyEquivalent = ""
        if offerBackUp { a.addButton(withTitle: "Back Up First…").keyEquivalent = "" }
        let trash = NSButton(checkboxWithTitle: "Also move \(name) to the Trash", target: nil, action: nil)
        trash.state = .off
        trash.frame = NSRect(x: 0, y: 0, width: 320, height: 22)
        a.accessoryView = trash
        show(a) { r in
            switch r {
            case .alertSecondButtonReturn: self.step2(trash: trash.state == .on, done)
            case .alertThirdButtonReturn: done(.backUp)
            default: done(.cancel)
            }
        }
    }

    private func step2(trash: Bool, _ done: @escaping (WizardReset.Choice) -> Void) {
        let name = WizardOSName.text
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = "Type \(WizardResetPlan.word) to erase \(name)"
        a.informativeText = (localWizard ? "This erases the Wizard on this Mac and all of \(name)'s data on this Mac."
                                         : "This erases all of \(name)'s data on this Mac.")
            + (trash ? " \(name) then moves to the Trash." : " \(name) then quits.")
        let cancel = a.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let go = a.addButton(withTitle: "Erase and reset")
        go.hasDestructiveAction = true
        go.keyEquivalent = ""
        go.isEnabled = false
        erase = go
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        f.placeholderString = WizardResetPlan.word
        f.delegate = self
        field = f
        a.accessoryView = f
        a.window.initialFirstResponder = f
        show(a) { r in
            let typed = f.stringValue
            self.field = nil; self.erase = nil
            done(r == .alertSecondButtonReturn && WizardResetPlan.confirms(typed) ? .erase(trash: trash) : .cancel)
        }
    }

    func sync() { erase?.isEnabled = WizardResetPlan.confirms(field?.stringValue ?? "") }
    func controlTextDidChange(_ obj: Notification) { sync() }
}
