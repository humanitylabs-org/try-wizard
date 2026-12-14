import AppKit
import CoreGraphics
import Darwin
import IOKit.ps

/// WizardOS updates on a Mac. The App Manager in the VM keeps the owner's choice (Automatic / Ask me, channel) but
/// starts nothing by itself here (the guest's /etc/wizard/updates-by-host). The Mac starts every update, and only
/// after a copy of the VM disk:
///
///   check -> freeze the guest's disk + pause -> clone disk.img (APFS, instant) -> resume + thaw (about a second; an
///   older guest: stop -> clone -> start) -> `wam updates --apply[-if-auto]` -> wait for the installer
///   -> installed == target and the window answers -> keep the copy a day, then delete it
///   anything else -> stop -> put the copy back -> start, and say so in one line.
///
/// Ask me (the default) never updates by itself: the owner sees "WizardOS x is ready" on every device and taps
/// Update now (confirmed there), or updates any time from Settings or this menu.
/// Automatic (the owner's choice in Settings): only at night (01:00-05:00 Mac time), when the App Manager says
/// Automatic would install now (channel, promotion, the agent not working), the Mac is on power, untouched for 15
/// minutes and not recording; then a 5-minute heads-up on every device (Update now / Not tonight), cancelled if
/// anyone comes to the Mac. Update now runs the same steps at once.
/// For testers (the For testers channel, `latest`) on Automatic: the team's own Macs stay on the newest build, so the
/// night, power and idle rules don't apply. A new release installs as soon as Wizard isn't working on anything the
/// update would stop and nothing is recording, after the same heads-up (Update now / Not now; Not now waits 3 hours).
/// The disk copy, the wait for running work and one Automatic try per release stay.
/// The journal (os-updates/journal.json) survives a Host restart, so an interrupted update is finished or undone
/// on the next launch. Wizard.app reads it to show progress and the result.
final class OSUpdates {
    static var dir: URL { WizardShared.supportDir.appendingPathComponent("os-updates", isDirectory: true) }
    static var journalURL: URL { dir.appendingPathComponent("journal.json") }
    static var copyURL: URL { dir.appendingPathComponent("disk-before-update.img") }
    static var activityURL: URL { dir.appendingPathComponent("app-activity.json") }
    static var diskURL: URL { WizardShared.osDir.appendingPathComponent("disk.img") }

    static let idleNeeded: TimeInterval = 15 * 60
    static let keepCopy: TimeInterval = 24 * 3600
    static let installLimit: TimeInterval = 90 * 60
    static let windowLimit: TimeInterval = 10 * 60
    /// The copy shares every block with disk.img until the update writes; the update rewrites a few GB of images.
    static let freeNeeded: Int64 = 12_000_000_000
    static let active: Set<String> = ["stopping", "copying", "booting", "updating", "verifying", "restoring"]

    private let vm: VMController
    /// The Host's own update work (a Wizard.app update or guest patch) that must not overlap this one.
    var otherWork: () -> Bool = { false }
    var onChange: () -> Void = {}
    private(set) var busy = false
    private var lastAutoCheck = Date.distantPast
    private var activity: NSObjectProtocol?
    private var timer: Timer?

    init(vm: VMController) { self.vm = vm }

    // MARK: journal

    static func journal() -> [String: Any] { WizardUpdate.json(journalURL) }
    private func save(_ changes: [String: Any]) {
        var j = Self.journal()
        for (k, v) in changes { j[k] = v }
        j["updatedAt"] = Date().timeIntervalSince1970
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: Self.journalURL, options: .atomic)
        }
        onChange()
    }
    /// `phaseAt`: when this phase began (updatedAt moves on every save), so the window can say how long is left at
    /// first setup (WizardFirstInstall.osUpdateLeft).
    private func phase(_ p: String) { log("WizardOS update: \(p)"); save(["phase": p, "phaseAt": Date().timeIntervalSince1970]) }

    /// Every device shows the update from the App Manager's `host_update` (wizard-ctl update-phase writes it in the
    /// guest). Only possible while WizardOS runs; the web keeps the last step it saw while it is away.
    private func tellGuest(phase p: String, result: String = "-", reason: String? = nil) {
        let j = Self.journal()
        guard let id = (j["id"] as? String)?.prefix(36), let target = j["target"] as? String,
              target.range(of: #"^[0-9A-Za-z][0-9A-Za-z.+-]{0,40}$"#, options: .regularExpression) != nil else { return }
        vm.control("update-phase \(id) \(p) \(target) \(result) \(Self.reasonCode(reason))") { _ in }
    }
    /// A short code for the reason (the web words it); the full text stays in host.log.
    static func reasonCode(_ r: String?) -> String {
        guard let r = r?.lowercased() else { return "-" }
        // Specific installer refusals first, so the owner sees why rather than "the installer stopped with an error".
        // The App Manager checkout check (wizard-app-manager get.sh: "... has local changes; a pinned install would
        // run them") is what a developer overlay on the VM trips.
        let map: [(String, String)] = [("has local changes", "localchanges"),
            ("installer said", "installer"), ("installer stopped", "interrupted"),
            ("part of the update", "drift"), ("reports", "version"), ("window didn", "window"), ("still running after", "timeout"),
            ("stopped during", "stopped"), ("stopped answering", "noanswer"), ("shut down cleanly", "shutdown"),
            ("free space", "space"), ("couldn't copy", "copy"), ("already up to date", "current"),
            ("already running", "running"), ("didn't answer", "noanswer"), ("didn't start", "notstarted"),
            ("did not start", "notstarted"), ("quit", "quit")]
        return map.first { r.contains($0.0) }?.1 ?? "other"
    }

    /// One line for the menu bar while an update runs.
    var statusText: String? {
        let j = Self.journal()
        guard busy, let p = j["phase"] as? String, Self.active.contains(p) else { return nil }
        let to = (j["target"] as? String).map { " to \($0)" } ?? ""
        return p == "restoring" ? "\(WizardOSName.text) update didn't finish — restoring the copy…" : "Updating \(WizardOSName.text)\(to)…"
    }

    // MARK: start-up

    /// Before the first boot: an update cut short while putting the copy back must finish that first.
    func prepareBoot() {
        let j = Self.journal()
        guard j["phase"] as? String == "restoring" else { return }
        if FileManager.default.fileExists(atPath: Self.copyURL.path) {
            if rename(Self.copyURL.path, Self.diskURL.path) == 0 {
                log("WizardOS update: put the copy back after a restart")
                finish(result: "restored", reason: (j["reason"] as? String) ?? "The update did not finish.")
            } else {
                log("WizardOS update: could not put the copy back (\(String(cString: strerror(errno))))")
            }
        } else {
            finish(result: "restored", reason: (j["reason"] as? String) ?? "The update did not finish.")
        }
    }

    func start() {
        if Self.qaAnyTime { log("WizardOS update: TEST MODE qaAutoUpdateAnyTime is on (Automatic at any hour, no idle wait)") }
        resume()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.tick() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.tick() }
    }

    private func resume() {
        let j = Self.journal()
        switch j["phase"] as? String {
        case "stopping", "copying", "booting":
            // Nothing was installed yet: the disk is the one from before.
            try? FileManager.default.removeItem(at: Self.copyURL)
            finish(result: "skipped", reason: "Wizard stopped before the update started; nothing changed.")
        case "updating", "verifying":
            busy = true; begin()
            log("WizardOS update: resuming after a Host restart")
            whenRunning(limit: Self.windowLimit) { [weak self] ok in
                guard let self else { return }
                guard ok else { self.restore("\(WizardOSName.text) did not start again during the update."); return }
                self.monitor(started: (j["updateStartedAt"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date())
            }
        default: break
        }
    }

    // MARK: the checks

    private var blocked: String? {
        if busy { return "an update is running" }
        if otherWork() { return "Wizard is updating itself" }
        if vm.state != .running { return "\(WizardOSName.text) is not running" }
        if WizardShared.coldBootstrapToken != nil || WizardShared.guestUpdatePayload != nil { return "an upgrade is open" }
        let done: Set<String> = ["guest-activated", "guest-rolled-back", "install-failed", "native-activated"]
        if let p = WizardUpdate.json(WizardUpdate.journal)["phase"] as? String, !done.contains(p) { return "an upgrade is open" }
        return nil
    }

    private func tick() {
        dropOldCopy()
        guard blocked == nil else { return }
        joinTestersOnce()
        if firstSetupUpdateOnce() { return }
        // What the owner said from any device: Update now (Settings, confirmed there) or Not tonight (the heads-up).
        vm.control("update-inbox") { [weak self] data in
            guard let self, self.blocked == nil else { return }
            let inbox = Self.object(data) ?? [:]
            if let req = inbox["request"] as? [String: Any], Self.expired(req) {
                log("WizardOS update: an Update now request expired before it could start; dropped")
                self.vm.control("update-request-clear") { _ in }
            } else if let req = inbox["request"] as? [String: Any], let target = req["target"] as? String {
                if req["when_idle"] as? Bool == true {
                    // Update when they finish: start once nothing the update would stop is running (WAM waiting_for,
                    // which on a Mac counts everything: the disk copy restarts WizardOS).
                    self.vm.control("update-status", timeout: 120) { [weak self] data in
                        guard let self, self.blocked == nil, let st = Self.object(data), st["error"] == nil else { return }
                        let waiting = (st["waiting_for"] as? [[String: Any]]) ?? []
                        if !waiting.isEmpty {
                            let names = waiting.compactMap { $0["name"] as? String }.joined(separator: ", ")
                            if names != self.lastWaitingLog { log("WizardOS update: waiting for \(names)"); self.lastWaitingLog = names }
                            return
                        }
                        self.lastWaitingLog = nil
                        log("WizardOS update: Wizard finished; updating to \(target) as asked")
                        self.clearHeadsUp()
                        self.run(kind: "manual", target: target)
                    }
                    return
                }
                log("WizardOS update: Update now requested for \(target)")
                self.clearHeadsUp()
                self.run(kind: "manual", target: target)
                return
            }
            if inbox["postponed"] is [String: Any] {
                self.vm.control("update-postpone-clear") { _ in }
                if self.tester {
                    self.postponedUntil = Date().addingTimeInterval(Self.testerPostpone)
                    if self.headsUp != nil { log("WizardOS update: Not now (For testers: next try in 3 hours)") }
                } else {
                    self.postponedNight = Self.nightKey(Date())
                    if self.headsUp != nil { log("WizardOS update: Not tonight") }
                }
                self.clearHeadsUp()
            }
            if self.headsUp != nil { self.headsUpTick() } else { self.autoTick() }
        }
    }

    // MARK: Testers' Macs follow the For testers channel (Miguel, 8 Dec 2026)

    /// Set only by the tester installer (`curl -fsSL https://aiwizards.com/mac | bash -s reset beta` writes
    /// `defaults write org.humanitylabs.wizard.mvp testersChannel -bool YES`). Every other Mac never has it.
    static var testersChannel: Bool {
        (UserDefaults(suiteName: WizardShared.appBundleID) ?? .standard).bool(forKey: "testersChannel")
    }
    /// Once per Wizard: the guest follows the For testers (`latest`) channel unless its owner already chose one
    /// (wizard-ctl testers-channel). Done when the guest answers with its channel; an older guest that doesn't
    /// know the command is asked again on the next tick.
    private func joinTestersOnce() {
        guard Self.testersChannel, Self.journal()["testersChannel"] == nil else { return }
        vm.control("testers-channel", timeout: 60) { [weak self] data in
            guard let self, let st = Self.object(data), let c = st["channel"] as? String else { return }
            log("WizardOS update: tester install, channel \(c)")
            self.save(["testersChannel": c, "channel": c])
        }
    }

    /// Every fresh install's first setup (Miguel, 8 Dec 2026; was mac.sh beta only): Wizard.app writes
    /// first-setup-update.json {"state": "wanted"} after the disk is installed and holds the setup page (where the phone
    /// joins) until this says "done". The newest WizardOS of the guest's channel (For everyone; For testers on a tester
    /// install) installs now, through the same disk copy as Update now, so setup runs on it. Any failure or timeout:
    /// "done", and setup goes on with the WizardOS on the disk. No file: nothing happens here.
    static var firstSetupURL: URL { dir.appendingPathComponent("first-setup-update.json") }
    private var firstSetupAsked = false
    private func setFirstSetup(_ state: String, extra: [String: Any] = [:]) {
        var f = WizardUpdate.json(Self.firstSetupURL)
        guard f["state"] != nil else { return }
        f["state"] = state
        for (k, v) in extra { f[k] = v }
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let d = try? JSONSerialization.data(withJSONObject: f) { try? d.write(to: Self.firstSetupURL, options: .atomic) }
    }
    /// The update is over (or not needed): before setup goes on, WizardOS's own setup page must be the one the guest
    /// serves (try-wizard#376: a fresh Mac kept the disk's old copy, with its phone step). `wizard-ctl setup-page` runs
    /// `wam setup-page`, or on an App Manager too old for it installs the copy the For everyone release pins; the
    /// guest's wizard-setup-start then switches to it. "page" keeps Wizard.app holding setup meanwhile; any answer or
    /// none (an older guest, offline) ends in "done".
    private var setupPageAsked = false
    private func finishFirstSetup(_ why: String) {
        guard !setupPageAsked else { return }
        setupPageAsked = true
        setFirstSetup("page")
        whenRunning(limit: Self.windowLimit) { [weak self] ok in
            guard let self else { return }
            guard ok else { self.setupPageAsked = false; self.setFirstSetup("done"); return }
            // Right after an update's restart the guest may not answer yet: asked up to 6 times, 20 s apart.
            func ask(_ left: Int) {
                self.vm.control("setup-page", timeout: 600) { [weak self] data in
                    guard let self else { return }
                    if data == nil, left > 1 { DispatchQueue.main.asyncAfter(deadline: .now() + 20) { ask(left - 1) }; return }
                    let said = data.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "no answer"
                    log("WizardOS update: first setup (\(why)), setup page: \(said.prefix(300))")
                    self.setupPageAsked = false
                    self.setFirstSetup("done")
                }
            }
            ask(6)
        }
    }

    /// True while it owns the tick (waiting for the check).
    private func firstSetupUpdateOnce() -> Bool {
        let f = WizardUpdate.json(Self.firstSetupURL)
        if f["state"] as? String == "page" { if !setupPageAsked { finishFirstSetup("again") }; return true }
        guard f["state"] as? String == "wanted" else { return false }
        // The clock starts when the guest first answers here (tick runs only once WizardOS is up and no upgrade is
        // open), so a slow first boot or the bundled guest update never eats the window.
        let now = Date().timeIntervalSince1970
        guard let seen = f["seen"] as? Double else { setFirstSetup("wanted", extra: ["seen": now]); return true }
        if now - seen > 10 * 60 { log("WizardOS update: first setup, no answer in 10 min; setup goes on"); finishFirstSetup("no answer"); return true }
        // A tester install (marker) gives its channel switch up to 2 minutes first, then checks whatever channel it has.
        if Self.testersChannel, Self.journal()["testersChannel"] == nil, now - seen < 2 * 60 { return true }
        guard !firstSetupAsked else { return true }
        firstSetupAsked = true
        // Not `update-check`: that is Automatic's question and a fresh box is on Ask me, so it never named a release
        // and setup stayed on the disk's WizardOS (Miguel's Mac, 8 Dec: 0.3.707 with 0.3.710's setup page shown).
        // The target is the release whose setup page this install showed (`release`, resolved once by Wizard.app),
        // else the channel's current release; never older than what is installed.
        let shown = (f["release"] as? String).flatMap { Self.isVersion($0) ? $0 : nil }
        vm.control("update-status", timeout: 120) { [weak self] data in
            guard let self else { return }
            self.firstSetupAsked = false
            guard let st = Self.object(data), st["error"] == nil else { return }   // asked again on the next tick
            let installed = st["installed"] as? String ?? ""
            let channel = (st["latest"] as? String).flatMap { Self.isVersion($0) ? $0 : nil }
            guard self.blocked == nil, st["installing"] as? Bool != true,
                  let target = Self.firstSetupTarget(shown: shown, channel: channel, installed: installed) else {
                log("WizardOS update: first setup, nothing newer than \(installed) (setup page \(shown ?? "-"), channel \(channel ?? "-"))")
                self.finishFirstSetup("up to date"); return
            }
            log("WizardOS update: first setup, updating \(installed) to \(target) before setup (setup page \(shown ?? "-"))")
            self.setFirstSetup("running", extra: ["target": target])
            self.run(kind: "first-setup", target: target)
            if !self.busy { self.finishFirstSetup("update did not start") }
        }
        return true
    }

    /// The release a fresh install's first setup updates to: the one whose setup page it showed, else the channel's;
    /// nil when that is not newer than the installed one (never backwards).
    static func firstSetupTarget(shown: String?, channel: String?, installed: String) -> String? {
        guard let want = shown ?? channel, isVersion(want) else { return nil }
        return installed.isEmpty || newer(want, than: installed) ? want : nil
    }

    // MARK: Automatic: only at night, only on Automatic, with a 5-minute heads-up

    /// Automatic updates start between 01:00 and 05:00 Mac time (the heads-up and the update both inside it).
    static let nightStart = 1, nightEnd = 5
    static let headsUpLead: TimeInterval = 5 * 60
    static var autoEveryAtNight: TimeInterval { qaAnyTime ? 60 : 10 * 60 }
    /// Internal testing only (never on an owner's Mac):
    /// `defaults write org.humanitylabs.wizard.mvp.host qaAutoUpdateAnyTime -bool YES` lets Automatic start at any
    /// hour without the 15 idle minutes, checking every minute, and the heads-up is not cancelled by someone using
    /// the Mac (they answer it in the pop-up). Everything else (Automatic only, the heads-up, the copy) is unchanged.
    static var qaAnyTime: Bool { UserDefaults.standard.bool(forKey: "qaAutoUpdateAnyTime") }
    static func atNight(_ d: Date) -> Bool {
        if qaAnyTime { return true }
        let h = Calendar.current.component(.hour, from: d)
        return h >= nightStart && h < nightEnd
    }
    /// One key per night (the date the night's evening began), for Not tonight.
    static func nightKey(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d.addingTimeInterval(-12 * 3600))
    }
    private var postponedNight: String? {
        get { Self.journal()["postponedNight"] as? String }
        set { save(["postponedNight": newValue ?? NSNull()]) }
    }
    private var headsUp: (target: String, at: Date, since: Date, tester: Bool)?
    private var lastWaitingLog: String?
    private var lastSkipLog: String?

    // MARK: For testers: any hour, as soon as Wizard is free

    /// For testers checks every 5 minutes (a new For testers release is cut at most every 30 minutes).
    static let testerEvery: TimeInterval = 5 * 60
    /// Not now on the heads-up waits this long (wizard-app-manager TESTER_POSTPONE_HOURS words it).
    static let testerPostpone: TimeInterval = 3 * 3600
    /// The box's channel as the App Manager last reported it (journal, so it survives a Host restart).
    private var tester: Bool {
        get { Self.journal()["channel"] as? String == "latest" }
    }
    private func noteChannel(_ st: [String: Any]) {
        guard let c = st["channel"] as? String, c != Self.journal()["channel"] as? String else { return }
        save(["channel": c])
    }
    private var postponedUntil: Date? {
        get { (Self.journal()["postponedUntil"] as? Double).map { Date(timeIntervalSince1970: $0) } }
        set { save(["postponedUntil": newValue.map { $0.timeIntervalSince1970 } ?? NSNull()]) }
    }
    /// `a` is a later release than `b` (major.minor.patch, numbers only; a test-build suffix doesn't count).
    static func newer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int]? {
            let core = v.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
            let n = core.split(separator: ".").map { Int($0) }
            guard n.count == 3, !n.contains(where: { $0 == nil }) else { return nil }
            return n.map { $0 ?? 0 }
        }
        guard let x = parts(a), let y = parts(b) else { return false }
        for i in 0..<3 where x[i] != y[i] { return x[i] > y[i] }
        return false
    }

    /// An Update now the Host couldn't act on for this long (a Wizard.app upgrade open, WizardOS stopped) has
    /// expired: it is dropped instead of starting hours later, and the App Manager stops reporting it as pending
    /// (wizard-app-manager updates.HOST_REQUEST_TTL; #696 review 4b). Update when they finish (when_idle) waits by design.
    static let requestTTL: TimeInterval = 15 * 60
    static func expired(_ req: [String: Any], now: Date = Date()) -> Bool {
        guard req["when_idle"] as? Bool != true, let at = req["requested_at"] as? String,
              let t = ISO8601DateFormatter().date(from: at) else { return false }
        return now.timeIntervalSince(t) > requestTTL
    }

    /// A release version, or a private test build of one (`0.3.241-mac.1`); nothing else reaches wizard-ctl.
    static func isVersion(_ v: String) -> Bool {
        v.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]{1,24})?$"#, options: .regularExpression) != nil
    }

    /// When Automatic may look: For testers any hour unless they said Not now; everyone else only at night.
    private func mayCheck(_ now: Date, tester: Bool) -> Bool {
        if tester { return (postponedUntil.map { now >= $0 } ?? true) }
        return Self.atNight(now) && Self.atNight(now.addingTimeInterval(Self.headsUpLead + 60))
            && postponedNight != Self.nightKey(now)
    }

    private func skipLog(_ s: String) {
        guard s != lastSkipLog else { return }
        lastSkipLog = s; log("WizardOS update: \(s)")
    }

    private func autoTick() {
        let now = Date()
        // For testers looks every 5 minutes. Everyone else only matters at night, but the channel is only known from
        // the App Manager, so a box outside the night still asks every 30 minutes (nothing starts; it notices a
        // switch to For testers).
        let every = Self.qaAnyTime ? 60 : (tester ? Self.testerEvery : Self.atNight(now) ? Self.autoEveryAtNight : 30 * 60)
        guard now.timeIntervalSince(lastAutoCheck) >= every else { return }
        lastAutoCheck = now
        if tester, let until = postponedUntil, now < until { return }   // they said Not now
        vm.control("update-check", timeout: 120) { [weak self] data in
            guard let self, self.blocked == nil, self.headsUp == nil, let st = Self.object(data) else { return }
            self.noteChannel(st)
            let tester = self.tester
            guard self.mayCheck(Date(), tester: tester) else { return }
            if !tester, let why = Self.notNow() { self.skipLog("not now (\(why))"); return }
            // Ask me never updates by itself: only an owner who chose Automatic gets an automatic update.
            guard st["mode"] as? String == "auto", st["due"] as? Bool == true, let target = st["latest"] as? String,
                  Self.isVersion(target) else {
                if let skipped = st["skipped"] as? String { self.skipLog("Automatic skipped (\(skipped))") }
                return
            }
            if let failed = Self.journal()["failedTarget"] as? String, failed == target { return }   // one try per release
            if let why = tester ? (Self.appRecording ? "recording" : nil) : Self.notNow() { self.skipLog("not now (\(why))"); return }
            self.lastSkipLog = nil
            self.startHeadsUp(target, tester: tester)
        }
    }

    /// Every device shows "WizardOS updates in 5 minutes · Update now · Not tonight" (the App Manager's
    /// host_headsup); the Mac starts the update when the time is up and nobody said no.
    private func startHeadsUp(_ target: String, tester: Bool) {
        let at = Date().addingTimeInterval(Self.headsUpLead)
        headsUp = (target, at, Date(), tester)
        log("WizardOS update: heads-up, Automatic installs \(target) at \(at)\(tester ? " (For testers)" : "")")
        vm.control("update-headsup \(Int(at.timeIntervalSince1970)) \(target)") { _ in }
        // Check every 15 s from here, not only on the minute.
        for i in 1...Int(Self.headsUpLead / 15) + 2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 15) { [weak self] in
                guard let self, self.headsUp != nil, !self.busy else { return }
                self.tick()
            }
        }
    }

    private func clearHeadsUp() {
        guard headsUp != nil else { return }
        headsUp = nil
        vm.control("update-headsup-clear") { _ in }
    }

    private func headsUpTick() {
        guard let h = headsUp else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if h.tester ? Self.appRecording
                    : ((!Self.qaAnyTime && idle < Date().timeIntervalSince(h.since)) || Self.appRecording || !Self.onACPower) {
            // Someone came to the Mac (or it started recording, or left power): not now; maybe later tonight.
            // For testers only a recording stops it: they answer the heads-up themselves (Not now).
            log("WizardOS update: heads-up cancelled (\(Self.appRecording ? "recording" : "the Mac is in use"))")
            clearHeadsUp(); lastAutoCheck = Date(); return
        }
        guard Date() >= h.at else { return }
        vm.control("update-check", timeout: 120) { [weak self] data in
            guard let self, let cur = self.headsUp, cur.target == h.target else { return }
            let st = Self.object(data) ?? [:]
            guard self.blocked == nil, st["mode"] as? String == "auto", st["due"] as? Bool == true,
                  st["latest"] as? String == h.target else {
                log("WizardOS update: heads-up ended without an update (\(st["skipped"] as? String ?? "no longer due"))")
                self.clearHeadsUp(); return
            }
            self.headsUp = nil   // `wam updates --apply-if-auto` clears the guest's heads-up when it starts
            self.run(kind: "auto", target: h.target)
        }
    }

    /// Automatic waits for a Mac nobody is using: on power, untouched for 15 minutes, not recording.
    static func notNow() -> String? {
        if !onACPower { return "on battery" }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if idle < idleNeeded && !qaAnyTime { return "in use" }
        if appRecording { return "recording" }
        return nil
    }

    static var onACPower: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return (type as String) == kIOPMACPowerKey
    }

    /// Wizard.app writes app-activity.json every 20 s while it runs (meeting or voice recording).
    static var appRecording: Bool {
        let a = WizardUpdate.json(activityURL)
        guard let pid = a["pid"] as? Int32, kill(pid, 0) == 0,
              let at = a["at"] as? Double, Date().timeIntervalSince1970 - at < 90 else { return false }
        return a["recording"] as? Bool ?? true
    }

    private static func object(_ data: Data?) -> [String: Any]? {
        guard let data, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return o
    }

    // MARK: Update now from the Host menu (shown while Wizard.app is closed)

    func updateNowFromMenu() {
        if let why = blocked { alert("\(WizardOSName.text) can't update right now", "\(why.prefix(1).uppercased())\(why.dropFirst()).") ; return }
        vm.control("update-status", timeout: 120) { [weak self] data in
            guard let self else { return }
            guard let st = Self.object(data), st["error"] == nil else {
                self.alert("Couldn't check for a \(WizardOSName.text) update", "The App Manager in \(WizardOSName.text) didn't answer. Try again in a minute.")
                return
            }
            let installed = st["installed"] as? String ?? "unknown"
            guard st["update_available"] as? Bool == true, st["installing"] as? Bool != true,
                  let target = st["latest"] as? String else {
                self.alert("\(WizardOSName.text) is up to date", "This Wizard runs \(installed).")
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "Update \(WizardOSName.text) to \(target)?"
            a.informativeText = "Wizard saves a copy of \(WizardOSName.text) first and puts it back if the update fails. \(WizardOSName.text) restarts once and is away for 10–20 minutes. You can also update any time in Settings."
            a.addButton(withTitle: "Update"); a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn { self.run(kind: "manual", target: target) }
        }
    }

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }

    // MARK: the run

    private func run(kind: String, target: String) {
        guard blocked == nil else { return }
        if let free = VMController.freeBytes(), free < Self.freeNeeded {
            let reason = String(format: "Not enough free space on this Mac to keep a copy of \(WizardOSName.text) during the update (%.0f GB free, needs %.0f GB).",
                                Double(free) / 1e9, Double(Self.freeNeeded) / 1e9)
            log("WizardOS update: \(reason)")
            save(["id": UUID().uuidString, "kind": kind, "target": target, "startedAt": Date().timeIntervalSince1970])
            if kind == "manual" { vm.control("update-request-clear") { _ in } }
            // finish() tells every device how it ended (host_update done/skipped), so the device that tapped Update
            // now stops waiting with its sends paused (wizard-app-manager#696 review 4a).
            finish(result: "skipped", reason: reason)
            return
        }
        busy = true; begin()
        let old = Self.journal()
        var fresh: [String: Any] = ["id": UUID().uuidString, "kind": kind, "target": target,
                                    "startedAt": Date().timeIntervalSince1970]
        if let f = old["failedTarget"] { fresh["failedTarget"] = f }
        if let c = old["channel"] { fresh["channel"] = c }
        if let t = old["testersChannel"] { fresh["testersChannel"] = t }
        try? FileManager.default.removeItem(at: Self.journalURL)
        save(fresh)
        vm.control("update-status", timeout: 120) { [weak self] data in
            guard let self else { return }
            let st = Self.object(data) ?? [:]
            if let installed = st["installed"] as? String { self.save(["from": installed]) }
            // The request is taken now, whatever happens next (an App Manager without request_host_apply's
            // clean-up must not start this again after it finishes). Wait until the guest confirms it is gone before
            // the VM stops for the copy: a request still on the copied disk comes back with a restore and starts the
            // same update again (wizard-app-manager#696 review 4c).
            guard kind == "manual" else { self.backUp(kind: kind, st); return }
            self.vm.control("update-request-clear") { [weak self] data in
                guard let self else { return }
                guard let o = Self.object(data), o["error"] == nil else {
                    self.finish(result: "skipped", reason: "The update didn't start: Wizard couldn't take the request.")
                    return
                }
                self.backUp(kind: kind, st)
            }
        }
    }

    private func backUp(kind: String, _ st: [String: Any]) {
        guard st["update_available"] as? Bool == true, st["installing"] as? Bool != true else {
            self.finish(result: "skipped", reason: st["installing"] as? Bool == true
                        ? "An update is already running in \(WizardOSName.text)."
                        : st.isEmpty ? "The App Manager in \(WizardOSName.text) didn't answer." : "\(WizardOSName.text) is already up to date.")
            return
        }
        tellGuest(phase: "stopping")   // every device: "Backing up"
        liveBackup(kind: kind)
    }

    // MARK: the copy

    /// The copy without a shutdown (about a second; nothing restarts): the guest flushes and freezes its filesystem
    /// (`wizard-ctl freeze`, with its own thaw watchdog), the VM pauses, disk.img is flushed and cloned, then the VM
    /// resumes and the guest thaws. Measured on the dev VM: frozen 1.2 s without the pause (10 clones booted clean, intact
    /// databases), 3.3 s with it on a real update. Anything unexpected (an older guest without `freeze`, a failed freeze or pause): resume, thaw, and
    /// take the stop-based copy instead.
    static let freezeWatchdog = 30
    private func liveBackup(kind: String) {
        if otherWork() { finish(result: "skipped", reason: "Wizard quit before the update started; nothing changed."); return }
        phase("copying")
        let started = Date()
        let fallBack: (String) -> Void = { [weak self] why in
            log("WizardOS update: backup without a shutdown didn't work (\(why)); stopping WizardOS for the copy")
            self?.stopAndCopy(kind: kind)
        }
        vm.control("freeze \(Self.freezeWatchdog)", timeout: 30) { [weak self] data in
            guard let self else { return }
            guard Self.object(data)?["frozen"] as? Bool == true else {
                // An older guest ("unknown"), a failed freeze or no answer: make sure nothing stays frozen.
                let said = data.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
                self.vm.control("thaw", timeout: 15) { _ in fallBack(said.map { "the guest said \($0.prefix(80))" } ?? "no answer") }
                return
            }
            let frozenAt = Date()
            self.vm.pause { [weak self] paused in
                guard let self else { return }
                var copied = false, why = "the VM didn't pause"
                if paused {
                    try? FileManager.default.removeItem(at: Self.copyURL)   // the copy kept from the last update
                    let fd = open(Self.diskURL.path, O_RDONLY)
                    if fd >= 0 { _ = fcntl(fd, F_FULLFSYNC); close(fd) }
                    if clonefile(Self.diskURL.path, Self.copyURL.path, 0) == 0 { copied = true }
                    else { why = "couldn't copy the disk (\(String(cString: strerror(errno))))" }
                }
                let thawAndGo = { [weak self] in
                    guard let self else { return }
                    self.vm.control("thaw", timeout: 30) { [weak self] data in
                        guard let self else { return }
                        let thawed = Self.object(data)?["thawed"] as? Bool == true
                        log(String(format: "WizardOS update: %@ in %.1fs (disk frozen %.1fs)%@",
                                   copied ? "disk copied without a shutdown" : "no copy", Date().timeIntervalSince(started),
                                   Date().timeIntervalSince(frozenAt), thawed ? "" : "; no answer to thaw, the guest's watchdog thaws it"))
                        if copied { self.install(kind: kind) }
                        else { try? FileManager.default.removeItem(at: Self.copyURL); fallBack(why) }
                    }
                }
                guard paused else { thawAndGo(); return }
                self.vm.resume { [weak self] ok in
                    guard let self else { return }
                    if ok { thawAndGo(); return }
                    // A VM that won't resume can't be updated: restart it on the unchanged disk.
                    try? FileManager.default.removeItem(at: Self.copyURL)
                    self.vm.stop(forceOnTimeout: true, completion: { [weak self] in
                        self?.vm.start()
                        self?.finish(result: "failed", reason: "\(WizardOSName.text) didn't continue after the copy, so it was restarted; nothing was updated.")
                    })
                }
            }
        }
    }

    /// The stop-based copy (an older guest, or the live copy didn't work): clean stop, clone, start.
    private func stopAndCopy(kind: String) {
        phase("stopping")
        vm.stop(forceOnTimeout: false, onTimeout: { [weak self] in
            // WizardOS didn't shut down cleanly: no copy of a disk that may be mid-write, no update.
            self?.abandon("\(WizardOSName.text) didn't shut down cleanly, so nothing was updated.")
        }) { [weak self] in self?.copyAndBoot(kind: kind) }
    }

    private func copyAndBoot(kind: String) {
        if otherWork() {   // Wizard is quitting: leave WizardOS stopped on its unchanged disk
            finish(result: "skipped", reason: "Wizard quit before the update started; nothing changed.")
            return
        }
        phase("copying")
        let started = Date()
        try? FileManager.default.removeItem(at: Self.copyURL)   // the copy kept from the last update
        guard clonefile(Self.diskURL.path, Self.copyURL.path, 0) == 0 else {
            let why = String(cString: strerror(errno))
            vm.start()
            abandon("Couldn't copy \(WizardOSName.text) before the update (\(why)), so nothing was updated.")
            return
        }
        log(String(format: "WizardOS update: disk copied in %.1fs", Date().timeIntervalSince(started)))
        phase("booting")
        vm.start()
        whenRunning(limit: Self.windowLimit) { [weak self] ok in
            guard let self else { return }
            guard ok else {
                // The copy is the same disk; putting it back changes nothing. Leave WizardOS as it is.
                try? FileManager.default.removeItem(at: Self.copyURL)
                self.finish(result: "failed", reason: "\(WizardOSName.text) did not start after the copy; nothing was updated.")
                return
            }
            self.install(kind: kind)
        }
    }

    /// The copy is taken and WizardOS runs: start the install the owner (or Automatic) chose before the copy.
    private func install(kind: String) {
        phase("updating")
        save(["updateStartedAt": Date().timeIntervalSince1970])
        // First setup installs exactly its target (wizard-ctl update-to); a guest without update-to answers "unknown"
        // and gets Update now (the channel's release) instead.
        let target = Self.journal()["target"] as? String ?? ""
        let command = kind == "auto" ? "update-auto" : kind == "first-setup" && Self.isVersion(target) ? "update-to \(target)" : "update-now"
        vm.control(command, timeout: 900) { [weak self] data in
            guard let self else { return }
            if command.hasPrefix("update-to"),
               data.map({ String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }) == "unknown" {
                log("WizardOS update: this guest has no update-to; Update now instead")
                self.vm.control("update-now", timeout: 600) { [weak self] data in self?.started(Self.object(data) ?? [:]) }
                return
            }
            self.started(Self.object(data) ?? [:])
        }
    }

    private func started(_ res: [String: Any]) {
        guard res["started"] as? Bool == true else {
            try? FileManager.default.removeItem(at: Self.copyURL)
            let why = (res["error"] as? String) ?? (res["note"] as? String) ?? (res["skipped"] as? String)
                ?? (res["update_available"] as? Bool == false ? "already up to date" : "the App Manager didn't start it")
            finish(result: "skipped", reason: "The update didn't start: \(why).")
            return
        }
        if let quick = res["quick"] as? Bool { save(["quick": quick]) }
        tellGuest(phase: "updating")
        monitor(started: Date())
    }

    /// Poll the App Manager until the installer is done; then read back what is installed and served.
    private func monitor(started: Date) {
        var misses = 0
        var lastSeen = Date()
        func poll() {
            if Date().timeIntervalSince(started) > Self.installLimit {
                restore("The update was still running after \(Int(Self.installLimit / 60)) minutes."); return
            }
            if vm.state == .error || vm.state == .stopped || vm.state == .notInstalled {
                restore("\(WizardOSName.text) stopped during the update."); return
            }
            vm.control("update-status", timeout: 120) { [weak self] data in
                guard let self else { return }
                guard let st = Self.object(data), st["error"] == nil else {
                    misses += 1
                    if Date().timeIntervalSince(lastSeen) > Self.windowLimit {
                        self.restore("\(WizardOSName.text) stopped answering during the update."); return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: poll); return
                }
                misses = 0; lastSeen = Date()
                if st["installing"] as? Bool == true {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: poll); return
                }
                self.verify(st)
            }
        }
        poll()
    }

    private func verify(_ st: [String: Any]) {
        phase("verifying")
        tellGuest(phase: "verifying")
        let target = Self.journal()["target"] as? String
        let installed = st["installed"] as? String
        // `wam updates --apply` installs the channel's newest release: one cut during the stop/copy/boot lands
        // instead of `target`. That is a good update, not a reason to put the copy back (#696 review 4d).
        // The journal keeps `target` (every device matches the result to the update it watched by id or target).
        let landed = installed != nil && (installed == target || Self.newer(installed ?? "", than: target ?? ""))
        if landed && installed != target {
            log("WizardOS update: \(installed ?? "?") installed (newer than \(target ?? "?"), cut during the copy)")
        }
        if st["failed"] as? Bool == true || st["interrupted"] as? Bool == true || !landed {
            let why = (st["failure_reason"] as? String).map { "The installer said: \($0)" }
                ?? (st["interrupted"] as? Bool == true ? "The installer stopped before it finished." : nil)
                ?? "\(WizardOSName.text) reports \(installed ?? "no installed release") instead of \(target ?? "the new release")."
            restore(why); return
        }
        // On a Mac the install must be exactly the release: a "drift" read-back (e.g. an image that couldn't be pulled,
        // so the old one kept running) is a half-applied update, not a success. Older App Managers send no receipt.
        if let receipt = st["receipt"] as? String, receipt != "pinned" {
            restore("Part of the update didn't install (the install read back as \(receipt)).")
            return
        }
        // The window must answer on the new release, not only the installer's read-back.
        let deadline = Date().addingTimeInterval(5 * 60)
        func probe() {
            var req = URLRequest(url: WizardShared.localUXHealthURL); req.timeoutInterval = 5
            req.cachePolicy = .reloadIgnoringLocalCacheData
            URLSession.shared.dataTask(with: req) { [weak self] _, resp, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if (resp as? HTTPURLResponse)?.statusCode == 200 {
                        log("WizardOS update: \(installed ?? "?") installed and answering")
                        self.save(["copyKeptUntil": Date().addingTimeInterval(Self.keepCopy).timeIntervalSince1970,
                                   "failedTarget": NSNull()])
                        self.finish(result: "ok", reason: nil)
                    } else if Date() > deadline {
                        self.restore("Wizard \(installed ?? "") was installed, but the Wizard window didn't answer.")
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: probe)
                    }
                }
            }.resume()
        }
        probe()
    }

    /// The update failed: keep the installer's log on the Mac, stop, put the copy back, start.
    private func restore(_ reason: String) {
        log("WizardOS update failed: \(reason)")
        save(["reason": reason, "failedTarget": Self.journal()["target"] ?? NSNull()])
        func putBack() {
            // A stop already under way (WizardOS shutting itself down) must finish first.
            if vm.state == .stopping || vm.state == .starting {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { putBack() }; return
            }
            self.phase("restoring")
            self.vm.stop(forceOnTimeout: true, completion: { [weak self] in
                guard let self else { return }
                guard rename(Self.copyURL.path, Self.diskURL.path) == 0 else {
                    let why = String(cString: strerror(errno))
                    log("WizardOS update: could not put the copy back (\(why)); copy kept at \(Self.copyURL.path)")
                    self.vm.start()
                    self.finish(result: "failed", reason: "\(reason) The copy could not be put back (\(why)); it is kept.")
                    return
                }
                log("WizardOS update: copy put back")
                self.vm.start()
                self.finish(result: "restored", reason: reason)
            })
        }
        guard vm.state == .running else { putBack(); return }
        tellGuest(phase: "restoring")
        vm.control("update-log", timeout: 30) { data in
            if let data {
                let f = WizardShared.logsDir.appendingPathComponent("wizard-os-update-failed.log")
                try? data.write(to: f, options: .atomic)
            }
            putBack()
        }
    }

    /// Nothing was installed (the run stopped before the copy or before the update started).
    private func abandon(_ reason: String) {
        log("WizardOS update: \(reason)")
        try? FileManager.default.removeItem(at: Self.copyURL)
        if vm.state == .stopped { vm.start() }
        else if vm.state == .stopping {
            // A late clean stop after the timeout: start again once it is down.
            func wait(_ n: Int) {
                if vm.state == .stopped { vm.start(); return }
                if n > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { wait(n - 1) } }
            }
            wait(60)
        }
        finish(result: "failed", reason: reason)
    }

    private func finish(result: String, reason: String?) {
        var changes: [String: Any] = ["phase": "done", "result": result, "finishedAt": Date().timeIntervalSince1970]
        changes["reason"] = reason ?? NSNull()
        save(changes)
        log("WizardOS update finished: \(result)\(reason.map { " — \($0)" } ?? "")")
        // Tell every device how it ended, once WizardOS runs again (after a restore: on the copy).
        whenRunning(limit: Self.windowLimit) { [weak self] ok in
            if ok { self?.tellGuest(phase: "done", result: result, reason: reason) }
        }
        busy = false
        if WizardUpdate.json(Self.firstSetupURL)["state"] as? String == "running" { finishFirstSetup("update \(result)") }
        end()
        onChange()
    }

    private func dropOldCopy() {
        guard !busy, FileManager.default.fileExists(atPath: Self.copyURL.path) else { return }
        let j = Self.journal()
        let until = j["copyKeptUntil"] as? Double ?? 0
        if j["phase"] as? String == "done", Date().timeIntervalSince1970 > until {
            try? FileManager.default.removeItem(at: Self.copyURL)
            log("WizardOS update: dropped the copy from before the last update")
            save(["copyKeptUntil": NSNull()])
        }
    }

    private func whenRunning(limit: TimeInterval, _ done: @escaping (Bool) -> Void) {
        let deadline = Date().addingTimeInterval(limit)
        func check() {
            if vm.state == .running { done(true); return }
            if vm.state == .error || Date() > deadline { done(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: check)
        }
        check()
    }

    /// Keep the Mac awake (not the display) while WizardOS updates.
    private func begin() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                                                         reason: "Updating \(WizardOSName.text)")
    }
    private func end() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
    }
}
