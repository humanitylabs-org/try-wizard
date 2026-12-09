import Foundation

/// One progress bar for a fresh Mac install, from Install to the first setup page (try-wizard#328).
///
/// The wait has five stages: the download, the unpack (which now runs while later parts still download), the check of
/// the unpacked files, the first upgrade (the bundled guest update on the new disk) and the first start. Before this,
/// each stage drew its own bar from 0 (or a spinner), the unpack and the check showed no time and the upgrade showed
/// only a spinner, so the person saw 100 % and then waited again with no sense of how long.
///
/// Times left come from what this Mac measures (download and unpack speed, hash speed); the upgrade and start stages
/// have no byte count, so they use typical times and, once past them, keep a short honest remainder instead of
/// claiming done. The fraction never goes backwards.
public final class WizardFirstInstall {
    public enum Stage: Int, Comparable, CaseIterable {
        case download, unpack, check, upgrade, start
        public static func < (a: Stage, b: Stage) -> Bool { a.rawValue < b.rawValue }
        public var name: String {
            switch self {
            case .download: return "download"
            case .unpack: return "unpack"
            case .check: return "check"
            case .upgrade: return "upgrade"
            case .start: return "start"
            }
        }
    }

    /// Typical speeds and times before this Mac has measured its own (Apple Silicon, 0.6.0 disk).
    public struct Typical {
        public var downloadRate: Double = 6e6        // bytes/s, ~50 Mbit/s
        public var unpackRate: Double = 25e6         // compressed bytes/s through tar + xz
        public var checkRate: Double = 1.5e9         // bytes/s, CryptoKit SHA-256 over a sparse disk image
        // On the long side on purpose: a stage that ends early makes the bar jump ahead, one that runs late makes it
        // crawl. Each real install logs how long its stages took (logs/first-install.json), so these can be tuned.
        public var upgradeSeconds: Double = 240      // bundled guest update on a fresh disk
        public var startSeconds: Double = 90         // first boot until the setup page answers
        /// Near the end of a timed stage the time left stops counting down to zero and fades out over about this long
        /// instead, so a late stage keeps the bar moving and never claims it is done.
        public var overrunSeconds: Double = 60
        public init() {}
    }

    public let started: Date
    public var typical: Typical
    public private(set) var stage: Stage = .download
    public private(set) var stageStarted: Date
    /// When each stage began (for the log of how long a real install took).
    public private(set) var began: [Stage: Date] = [:]

    public private(set) var archiveBytes: Int64 = 0
    public private(set) var installBytes: Int64 = 0
    /// Largest single part; the unpack trails the download by about one part.
    public private(set) var partBytes: Int64 = 0
    public private(set) var downloaded: Int64 = 0
    public private(set) var downloadDone = false
    public private(set) var unpacked: Int64 = 0
    public private(set) var checked: Int64 = 0

    private var downloadRate = Rate()
    private var unpackRate = Rate()
    private var checkRate = Rate()
    /// A wait this install does not measure itself: the Host's first-setup WizardOS update (OSUpdates), seconds it
    /// still needs by its phases (`osUpdateLeft`), set by the window while that update holds setup; 0 otherwise. It
    /// counts on top of the stages, so the bar keeps an honest slope instead of sitting at the end for ten minutes.
    public var heldSeconds: Double = 0
    /// The upgrade stage won't run (try-wizard#390: the disk already carries this app's guest code, or there is no
    /// bundled update to apply): it is no longer budgeted, and the log says `upgradeNote` ("skipped", "not run")
    /// instead of a time. A feed-based guess before the download; the window's decision after the unpack has the last word.
    public private(set) var upgradeSkipped = false
    public private(set) var upgradeNote = "skipped"
    private var lastFraction = 0.0
    private var lastAt: Date?
    private var shownLeft: Double?
    private var shownAt: Date?

    public init(now: Date = Date(), typical: Typical = Typical()) {
        started = now; stageStarted = now; self.typical = typical; began[.download] = now
    }

    /// The feed's sizes (or the picked file's): what is fetched, and what it unpacks into.
    public func sizes(archive: Int64, install: Int64, part: Int64) {
        archiveBytes = max(0, archive); installBytes = max(0, install); partBytes = max(0, min(part, archive))
    }

    /// A picked file has nothing to download.
    public func skipDownload(now: Date = Date()) {
        downloaded = archiveBytes; downloadDone = true
        enter(.unpack, now: now)
    }

    public func download(_ bytes: Int64, now: Date = Date()) {
        downloadRate.add(bytes, now: now); downloaded = max(downloaded, bytes)
    }

    public func downloadFinished(now: Date = Date()) {
        downloadDone = true; downloaded = max(downloaded, archiveBytes)
        if stage == .download { enter(.unpack, now: now) }
    }

    /// `busySeconds`: time tar has spent taking bytes so far. While the unpack waits for the next part, its speed is
    /// the download's; measured on busy time it stays the speed this Mac unpacks at.
    public func unpack(_ bytes: Int64, busySeconds: Double, now: Date = Date()) {
        unpackRate.add(bytes, now: Date(timeIntervalSinceReferenceDate: busySeconds)); unpacked = max(unpacked, bytes)
    }

    public func check(_ bytes: Int64, total: Int64, now: Date = Date()) {
        if total > 0 { installBytes = total }
        enter(.check, now: now)
        checkRate.add(bytes, now: now); checked = max(checked, bytes)
    }

    public func skipUpgrade(_ skip: Bool = true, note: String = "skipped") {
        guard stage < .upgrade || !skip else { return }   // an upgrade already running is not skipped any more
        upgradeSkipped = skip; upgradeNote = note
    }

    /// Stages only move forward: a late message from an earlier stage changes nothing.
    public func enter(_ s: Stage, now: Date = Date()) {
        guard s > stage else { return }
        stage = s; stageStarted = now
        for later in Stage.allCases where later > .download && later <= s && began[later] == nil { began[later] = now }
    }

    /// Seconds still to wait, every stage still ahead included.
    public func remaining(now: Date = Date()) -> Double {
        // A stall counts, but never below a tenth of the typical speed: "About 900 min left" helps nobody.
        func speed(_ r: Rate, _ t: Double) -> Double { r.perSecond.map { max($0, t / 10) } ?? t }
        let dlRate = speed(downloadRate, typical.downloadRate)
        let upRate = speed(unpackRate, typical.unpackRate)
        let ckRate = speed(checkRate, typical.checkRate)
        var left = 0.0
        if stage <= .unpack {
            let dlLeft = downloadDone ? 0 : Double(max(0, archiveBytes - downloaded)) / dlRate
            let upLeft = Double(max(0, archiveBytes - unpacked)) / upRate
            // The unpack can't end before the download has, plus the last part's own unpack.
            let tail = Double(min(partBytes > 0 ? partBytes : archiveBytes, max(0, archiveBytes - unpacked))) / upRate
            left += max(upLeft, dlLeft + tail)
        }
        if stage <= .check {
            left += Double(max(0, installBytes - (stage == .check ? checked : 0))) / ckRate
        }
        if stage <= .upgrade, !upgradeSkipped {
            left += stage == .upgrade ? timed(typical.upgradeSeconds, now.timeIntervalSince(stageStarted)) : typical.upgradeSeconds
        }
        left += stage == .start ? timed(typical.startSeconds, now.timeIntervalSince(stageStarted)) : typical.startSeconds
        return left + max(0, heldSeconds)
    }

    /// The Host's first-setup WizardOS update (os-updates/journal.json), by its phases: how long it typically takes
    /// from here, the WizardOS restart after it included. Only its phases are known (no byte count); each is on the
    /// long side, like the stages. Measured: the live copy takes seconds, a release update 5-10 minutes (0.3.707 ->
    /// 0.3.716 on 8 Dec sat past 10), "quick" releases (no new images) 2-3. nil: no update is running (the journal
    /// is at another phase, or there is none).
    public static let osUpdatePhases: [(name: String, seconds: Double)] = [
        ("stopping", 60), ("copying", 30), ("booting", 90), ("updating", 600), ("verifying", 60)]
    public static let osUpdateQuickSeconds = 180.0
    public static func osUpdateLeft(journal: [String: Any], now: Date = Date(), typical: Typical = Typical()) -> Double? {
        guard let phase = journal["phase"] as? String,
              let i = osUpdatePhases.firstIndex(where: { $0.name == phase }) else { return nil }
        let at = (journal["phaseAt"] as? Double) ?? (journal["updatedAt"] as? Double) ?? now.timeIntervalSince1970
        let elapsed = max(0, now.timeIntervalSince1970 - at)
        func seconds(_ j: Int) -> Double {
            osUpdatePhases[j].name == "updating" && journal["quick"] as? Bool == true ? osUpdateQuickSeconds : osUpdatePhases[j].seconds
        }
        let probe = WizardFirstInstall(now: now, typical: typical)
        var left = probe.timed(seconds(i), elapsed)
        for j in (i + 1)..<osUpdatePhases.count { left += seconds(j) }
        return left + typical.startSeconds
    }

    /// Time left in a stage known only by its typical length: counts down, then (in its last `overrunSeconds`) fades
    /// out smoothly, never reaching zero while the stage still runs.
    func timed(_ typicalSeconds: Double, _ elapsed: Double) -> Double {
        let fade = min(typical.overrunSeconds, typicalSeconds)
        let knee = typicalSeconds - fade
        return elapsed <= knee ? typicalSeconds - elapsed : fade * exp(-(elapsed - knee) / fade)
    }

    /// The time left as shown: follows `remaining` with a ~15 s lag, so one slow chunk or a burst doesn't make the
    /// text jump from 8 to 16 minutes and back (seen on a real 0.6.0 install).
    public func shownRemaining(now: Date = Date()) -> Double {
        let raw = remaining(now: now)
        guard let prev = shownLeft, let at = shownAt else { shownLeft = raw; shownAt = now; return raw }
        let dt = max(0, now.timeIntervalSince(at))
        let predicted = max(0, prev - dt)
        let next = predicted + (raw - predicted) * min(1, dt / 15)
        shownLeft = next; shownAt = now
        return next
    }

    /// 0...1 across the whole wait: waited time over waited + still to wait. When the estimate grows (a slow disk, a
    /// stage past its typical time), the bar doesn't stop: it goes on at the pace that reaches the end when the new
    /// estimate says. It never goes back and never shows done (the setup page replaces it).
    public func fraction(now: Date = Date()) -> Double {
        let waited = max(0, now.timeIntervalSince(started))
        let left = shownRemaining(now: now)
        let byTime = waited + left > 0 ? waited / (waited + left) : 0
        let dt = lastAt.map { max(0, now.timeIntervalSince($0)) } ?? 0
        let pace = lastFraction + (0.999 - lastFraction) * min(1, dt / max(left, typical.overrunSeconds))
        lastFraction = min(0.999, max(lastFraction, byTime, pace))
        lastAt = now
        return lastFraction
    }

    /// The rule (Miguel, 9 Dec 2026; the setup page's waiting screen says the same): above 5 minutes "A few minutes
    /// left" (an early estimate is rough, a number would be a promise); at 5 minutes or less "About N min left";
    /// under a minute "Almost done".
    public static func timeLeft(_ seconds: Double) -> String {
        if seconds < 60 { return "Almost done" }
        if seconds > 5 * 60 { return "A few minutes left" }
        return "About \(max(1, Int((seconds / 60).rounded()))) min left"
    }

    /// What the person reads under the stage line.
    public func timeLeftText(now: Date = Date()) -> String { Self.timeLeft(shownRemaining(now: now)) }

    /// How long each stage took so far, for the log: ["download": 312, ...] in whole seconds.
    public func durations(now: Date = Date()) -> [String: Int] {
        var out: [String: Int] = [:]
        let order = Stage.allCases.filter { began[$0] != nil }
        for (i, s) in order.enumerated() {
            let end = i + 1 < order.count ? began[order[i + 1]]! : now
            out[s.name] = Int(end.timeIntervalSince(began[s]!).rounded())
        }
        out["total"] = Int(now.timeIntervalSince(started).rounded())
        return out
    }

    /// What logs/first-install.json and the log line record: seconds per stage, and "skipped" for an upgrade that
    /// didn't run (try-wizard#390), so the next speed decision uses real numbers.
    public func stageLog(now: Date = Date()) -> [String: Any] {
        var out: [String: Any] = durations(now: now)
        if upgradeSkipped { out["upgrade"] = upgradeNote }
        return out
    }

    /// Bytes per second over the last ~10 s of samples, so a slow start or a short stall doesn't fix the estimate.
    struct Rate {
        private var samples: [(Date, Int64)] = []
        mutating func add(_ bytes: Int64, now: Date) {
            if let last = samples.last, bytes < last.1 { samples.removeAll() }   // a retry started the count again
            samples.append((now, bytes))
            while let first = samples.first, now.timeIntervalSince(first.0) > 10, samples.count > 2 { samples.removeFirst() }
        }
        var perSecond: Double? {
            guard let a = samples.first, let b = samples.last else { return nil }
            let t = b.0.timeIntervalSince(a.0)
            guard t >= 2 else { return nil }
            return Double(max(0, b.1 - a.1)) / t
        }
    }
}
