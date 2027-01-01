import AVFoundation
import AppKit
import CoreLocation
import CryptoKit
import ServiceManagement
import WebKit

// Wizard: the native front end. Opens instantly and connects to a WizardOS back end,
// either on this Mac (run by the Wizard Host menu-bar service) or on another computer.

// MARK: - Back-end connections

struct Backend: Codable, Equatable {
    enum Kind: String, Codable { case thisMac, remote }
    var kind: Kind
    var name: String
    var url: String   // remote: base URL of that computer's Wizard
}

enum Store {
    static let d = UserDefaults.standard
    static var backends: [Backend] {
        get { (d.data(forKey: "backends")).flatMap { try? JSONDecoder().decode([Backend].self, from: $0) } ?? [] }
        set { d.set(try? JSONEncoder().encode(newValue), forKey: "backends") }
    }
    static var activeIndex: Int {
        get { d.integer(forKey: "activeBackend") }
        set { d.set(newValue, forKey: "activeBackend") }
    }
    static var active: Backend? {
        let b = backends
        return b.indices.contains(activeIndex) ? b[activeIndex] : b.first
    }
    static var osFeedURL: URL {
        // Public download feed on Cloudflare R2 (downloads.aiwizards.com); parts are cached at Cloudflare's edge.
        // QA and testers can point a build elsewhere with `defaults write org.humanitylabs.wizard.mvp osFeedURL <url>`.
        // A fresh install is seeded with the tester feed (Shared/InstallChannel.swift, the one switch), like mac.sh.
        URL(string: WizardInstallChannel.feed(override: d.string(forKey: WizardInstallChannel.feedKey)))!
    }
    /// A fresh install (DMG or curl) follows the same disk feed and WizardOS channel as `curl … | bash`: writes
    /// osFeedURL + testersChannel unless either is already set (mac.sh, `stable`, QA) or a Wizard already exists here.
    static func seedInstallChannel() {
        let fresh = !WizardShared.osInstalled && backends.isEmpty
        let seed = WizardInstallChannel.seed(fresh: fresh, hasFeed: d.object(forKey: WizardInstallChannel.feedKey) != nil,
                                             hasTesters: d.object(forKey: WizardInstallChannel.testersKey) != nil)
        guard !seed.isEmpty else { return }
        for (k, v) in seed { d.set(v, forKey: k) }
        NSLog("Wizard: fresh install; using \(WizardInstallChannel.testersFeed) and the For testers channel")
    }
    static let downloadsBase = "https://downloads.aiwizards.com/"
    static var downloadsPage: URL { URL(string: downloadsBase + "index.html")!
    }
}

// MARK: - WizardOS installer (download on demand)

final class OSInstaller: NSObject {
    var onProgress: ((String, Double?) -> Void)?
    var onDone: ((Error?) -> Void)?
    /// The version the feed offers, once it has been read (the Get WizardOS screen names that file).
    private(set) var feedVersion: String?
    private var tar: Process?
    /// The Wizard disk in place when this install began (nil: none), so the window can tell a brand-new Wizard
    /// from a reinstall that kept the existing disk (try-wizard#266).
    private var diskBefore: String?
    static var diskURL: URL { WizardShared.osDir.appendingPathComponent("disk.img") }
    /// After a successful install: true when a new disk is in place (a first install, or a different stack that set
    /// the old disk aside), false when the existing Wizard's disk was kept.
    var installedNewDisk: Bool {
        guard let now = WizardDiskIdentity.read(Self.diskURL) else { return false }
        return now != diskBefore
    }
    /// A Wizard disk was in place when this install began (a reinstall may keep it).
    var hadDiskBefore: Bool { diskBefore != nil }
    /// The identity of the disk this install unpacked, set only when that disk is the one now in place (nil when the
    /// existing disk was kept). Only then does os/manifest.json describe the disk that will boot (try-wizard#390).
    private(set) var unpackedDisk: String?
    private var tarIn: FileHandle?
    private var tarErr: Pipe?
    /// The finished download (try-wizard#177): removed once WizardOS is in place, kept for Try Again otherwise.
    private var download: WizardOSDownload?
    private var downloadFolder: URL?
    /// The one bar across the whole first install (try-wizard#328): the window owns it, the installer feeds it.
    var progress: WizardFirstInstall?
    /// The feed as read, before the download starts (try-wizard#390: the window reads which guest code the disk carries).
    var onFeed: (([String: Any]) -> Void)?

    /// A feed names one archive, or the same archive split into ordered parts (each small enough for Cloudflare to
    /// cache at its edge). `sha256` is always the hash of the whole archive; each part also carries its own hash.
    struct Part: Decodable { let url: String; let bytes: Int64?; let sha256: String }
    /// Apps WizardOS fetches by itself right after first launch (voice), so the space they take is never a surprise.
    struct Background: Decodable { let label: String; let bytes: Int64?; let installBytes: Int64? }
    struct Feed: Decodable {
        let version: String; let url: String?; let sha256: String; let bytes: Int64?; let installBytes: Int64?
        let parts: [Part]?
        let background: [Background]?
        /// Everything WizardOS will take on this Mac once the background downloads finish.
        var totalInstallBytes: Int64 { (installBytes ?? (11 << 30)) + (background ?? []).reduce(0) { $0 + ($1.installBytes ?? 0) } }
    }

    static func gb(_ b: Int64) -> String { String(format: "%.1f GB", Double(b) / 1e9) }

    /// "WizardOS will use about 6.4 GB on this Mac: 1.1 GB to download now, then 1.3 GB for voice in the background."
    static func sizeNote(_ f: Feed) -> String {
        // Short (try-wizard#327): what it takes on disk, what downloads now, what follows later.
        var s = "Uses about \(gb(f.totalInstallBytes))"
        if let b = f.bytes { s += ", \(gb(b)) to download" }
        let extra = (f.background ?? []).filter { ($0.bytes ?? 0) > 0 }
        if !extra.isEmpty {
            s += ", then " + extra.map { "\(gb($0.bytes ?? 0)) for \($0.label)" }.joined(separator: " and ") + " later"
        }
        return s + "."
    }

    /// Read the feed only to say how much space WizardOS needs (shown before anything downloads).
    func fetchSizeNote(_ done: @escaping (String?) -> Void) {
        fetchFeed { done($0.map(Self.sizeNote)) }
    }
    func fetchFeed(_ done: @escaping (Feed?) -> Void) {
        var req = URLRequest(url: Store.osFeedURL); req.timeoutInterval = 6
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let f = data.flatMap { (resp as? HTTPURLResponse)?.statusCode == 200 ? try? JSONDecoder().decode(Feed.self, from: $0) : nil }
            DispatchQueue.main.async { done(f) }
        }.resume()
    }
    /// What the download itself weighs (the archive, or the sum of its parts); it stays on this Mac until unpacked.
    static func archiveBytes(_ feed: Feed) -> Int64 { feed.bytes ?? (feed.parts ?? []).reduce(Int64(0)) { $0 + ($1.bytes ?? 0) } }
    /// Set while an install runs; cleared just before onDone fires.
    private(set) var busy = false

    static var staging: URL { WizardShared.supportDir.appendingPathComponent("os-staging", isDirectory: true) }
    /// The archive is downloaded here first and unpacked from these files (try-wizard#177).
    static var downloads: URL { WizardShared.supportDir.appendingPathComponent("os-download", isDirectory: true) }

    /// macOS extraction can allocate more than the Linux factory disk's used blocks.
    /// Full-stack QA needs at least 16 GiB available for staging and recovery.
    static func checkFreeSpace(install: Int64) throws {
        // The same rule "Ready to install WizardOS" quotes before anything downloads (Shared/InstallReady.swift).
        let need = WizardInstallReady.freeSpaceNeeded(install: install)
        // Check the volume receiving staging, including an explicitly relocated support directory.
        let destination = WizardShared.supportDir.resolvingSymlinksInPath()
        let probe = FileManager.default.fileExists(atPath: destination.path) ? destination : destination.deletingLastPathComponent()
        let values = try probe
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let free = values.volumeAvailableCapacityForImportantUsage else {
            throw error("Couldn't check free disk space for \(WizardOSName.text). Try again before installing.")
        }
        guard free < need else { return }
        throw error(String(format: "\(WizardOSName.text) needs about %.0f GB of free space on this Mac (%.0f GB free now). Free up some space and try again.",
                           Double(need) / 1e9, Double(free) / 1e9))
    }

    /// Install from a local wizard-os-*.tar.xz (or its ordered parts); integrity comes from the per-file hashes in
    /// its manifest. The app reads the file itself and streams it into tar, so the read happens in the process the
    /// user chose the file in. Files on external drives need macOS's "Removable Volumes" permission; if macOS holds
    /// the read waiting for that answer, say so instead of sitting on "Checking…" forever.
    func install(from file: URL) { install(from: [file]) }

    func install(from files: [URL]) {
        // One install at a time: the download and file paths share tar and the staging folder.
        guard !busy else { onProgress?("\(WizardOSName.text) is already being set up…", nil); return }
        let files = files.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard let first = files.first else { return }
        if let problem = Self.partsProblem(files) { onDone?(Self.error(problem)); return }
        diskBefore = WizardDiskIdentity.read(Self.diskURL); unpackedDisk = nil
        onProgress?("Setting up \(WizardOSName.text) from \(files.count == 1 ? first.lastPathComponent : "\(files.count) files")…", nil)
        do {
            // Reject insufficient capacity before creating staging or touching the current OS.
            try Self.checkFreeSpace(install: 0)
        } catch { onDone?(error); return }
        busy = true
        downloadFolder = nil
        let total = files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        progress?.sizes(archive: total, install: 11 << 30, part: total)
        progress?.skipDownload()
        let parts = PartQueue()
        files.forEach(parts.add); parts.close(nil)
        _ = unpack(parts, total: total, picked: first)
    }

    /// The archive's files in order, as they become ready: a download hands on each part once it is checked, so tar
    /// unpacks it while the next part downloads (try-wizard#328). Before, the unpack only began at 100 %.
    final class PartQueue {
        private let c = NSCondition()
        private var files: [URL] = []
        private var closed = false
        private var failure: Error?
        func add(_ file: URL) { c.lock(); files.append(file); c.broadcast(); c.unlock() }
        /// No more files: the list is complete (nil) or the download failed (its error).
        func close(_ error: Error?) { c.lock(); closed = true; failure = error; c.broadcast(); c.unlock() }
        /// Blocks until file `i` is ready (.file), every file has come (.end), or the download failed (.failed).
        enum Next { case file(URL), end, failed(Error) }
        func wait(_ i: Int) -> Next {
            c.lock(); defer { c.unlock() }
            while i >= files.count && !closed { c.wait() }
            if let failure { return .failed(failure) }
            return i < files.count ? .file(files[i]) : .end
        }
    }

    /// Stream the archive's files, in order and as each becomes ready, into tar; then check the manifest and move the OS
    /// into place. `picked`: the file the person chose (macOS may hold its read for a permission answer). False when
    /// tar couldn't start (onDone has the reason).
    private func unpack(_ parts: PartQueue, total: Int64, picked first: URL?) -> Bool {
        // try-wizard#339: decode xz on every core here and hand tar plain tar; nil (no threaded liblzma) = tar -xJ.
        let xz = WizardXZ()
        if let xz { NSLog("Wizard: unpacking WizardOS with %d threads (liblzma %@)", xz.threads, xz.version) }
        else { NSLog("Wizard: no threaded xz decoder on this Mac; tar decodes on one core") }
        do { try startTar(plain: xz != nil) } catch { busy = false; onDone?(error); return false }
        // The read state decides whether the permission notice may show: only while still waiting to open the file.
        enum ReadState { case waiting, reading, finished }
        let lock = NSLock(); var state = ReadState.waiting
        func set(_ s: ReadState) { lock.lock(); state = s; lock.unlock() }
        DispatchQueue.global(qos: .userInitiated).async {
            if let first {
                let where_ = Self.locationKind(first)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.permissionWait) { [self] in
                    lock.lock(); let st = state; lock.unlock()
                    guard st == .waiting else { return }
                    self.onProgress?(Self.permissionMessage(volume: where_.name, kind: where_.kind), nil)
                }
            }
            var failure: Error?
            var tarStopped = false   // tar refused input: completeTar reports tar's own error
            var done: Int64 = 0
            var busySeconds = 0.0    // time tar spent taking bytes, not waiting for the next part
            var last = Date.distantPast
            var index = 0
            reading: while failure == nil, !tarStopped {
                let file: URL
                switch parts.wait(index) {
                case .end: break reading
                case .failed(let error): failure = error; break reading
                case .file(let ready): file = ready; index += 1
                }
                let h: FileHandle
                do { h = try FileHandle(forReadingFrom: file) }   // blocks here while macOS asks for drive access
                catch {
                    failure = Self.error("Couldn't read \(file.lastPathComponent): \(error.localizedDescription)")
                    break
                }
                set(.reading)
                defer { try? h.close() }
                do {
                    while true {
                        // FileHandle bridges autoreleased NSData. Drain per chunk,
                        // not at the end of a multi-GB background install.
                        let began = Date()
                        let count: Int = try autoreleasepool {
                            guard let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty else { return 0 }
                            do {
                                if let xz {
                                    try xz.decode(chunk) { plain in
                                        try self.tarIn?.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: plain.baseAddress!),
                                                                               count: plain.count, deallocator: .none))
                                    }
                                } else { try self.tarIn?.write(contentsOf: chunk) }
                            }
                            catch let bad as WizardXZ.Failure {
                                failure = Self.error("Unpacking \(WizardOSName.text) failed (\(bad)). Download it again.")
                                return 0
                            }
                            catch { tarStopped = true; return 0 }
                            return chunk.count
                        }
                        busySeconds += Date().timeIntervalSince(began)
                        if count == 0 { break }
                        done += Int64(count)
                        if total > 0, Date().timeIntervalSince(last) > 0.25 {
                            last = Date()
                            let fed = done, busy = busySeconds
                            let mb = Double(done) / 1_048_576, all = Double(total) / 1_048_576
                            DispatchQueue.main.async {
                                self.progress?.unpack(fed, busySeconds: busy)
                                // While parts still download, the download's line speaks for both.
                                guard self.download == nil else { return }
                                self.onProgress?(String(format: "Unpacking \(WizardOSName.text)… %.0f of %.0f MB", mb, all),
                                                 min(1, Double(fed) / Double(total)))
                            }
                        }
                    }
                } catch {
                    failure = Self.error("Couldn't read \(file.lastPathComponent): \(error.localizedDescription)")
                }
            }
            set(.finished)
            // The end of the archive: what the decoder still holds goes to tar (a short archive fails here).
            if failure == nil, !tarStopped, let xz {
                do {
                    try xz.finish { plain in
                        try self.tarIn?.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: plain.baseAddress!),
                                                               count: plain.count, deallocator: .none))
                    }
                } catch let bad as WizardXZ.Failure {
                    failure = Self.error("Unpacking \(WizardOSName.text) failed (\(bad)). Download it again.")
                } catch { tarStopped = true }
            }
            self.completeTar(error: failure)
        }
        return true
    }

    /// Selected files must be one archive, or the ordered parts of one archive (name.part00, name.part01, … with no
    /// gaps). A lone part other than part00 is a missing part too.
    static func partsProblem(_ files: [URL]) -> String? {
        let partRE = #"\.part[0-9]{2}$"#
        guard files.count > 1 || files.contains(where: { $0.lastPathComponent.range(of: partRE, options: .regularExpression) != nil })
        else { return nil }
        var prefix: String?
        for (i, f) in files.enumerated() {
            let name = f.lastPathComponent
            guard let r = name.range(of: partRE, options: .regularExpression) else {
                return "Choose either one wizard-os-….tar.xz file, or every part of it (….part00, ….part01, …), not a mix."
            }
            let base = String(name[..<r.lowerBound]), num = Int(name[r].dropFirst(5)) ?? -1
            if prefix == nil { prefix = base }
            guard base == prefix else { return "Those parts come from different \(WizardOSName.text) downloads. Choose the parts of one download." }
            guard num == i else { return "Part \(String(format: "%02d", i)) is missing. Choose every part of the download." }
        }
        return nil
    }

    enum LocationKind { case internalDisk, removable, network }
    static func locationKind(_ url: URL) -> (name: String, kind: LocationKind) {
        let v = try? url.resourceValues(forKeys: [.volumeNameKey, .volumeIsInternalKey, .volumeIsLocalKey,
                                                  .volumeIsRemovableKey, .volumeIsEjectableKey])
        let name = v?.volumeName ?? "that drive"
        if v?.volumeIsLocal == false { return (name, .network) }
        if v?.volumeIsInternal == false || v?.volumeIsRemovable == true || v?.volumeIsEjectable == true { return (name, .removable) }
        return (name, .internalDisk)
    }

    static var permissionWait: TimeInterval {
        let v = UserDefaults.standard.double(forKey: "permissionWaitSeconds"); return v > 0 ? v : 8
    }

    static func permissionMessage(volume: String, kind: LocationKind) -> String {
        switch kind {
        case .removable:
            return "Waiting for macOS to let Wizard read files on “\(volume)”. Click Allow if macOS asks, or turn on Wizard in System Settings › Privacy & Security › Files and Folders › Removable Volumes. You can also move the file into your Downloads folder and choose it again."
        case .network:
            return "Waiting for macOS to let Wizard read files on “\(volume)”. Click Allow if macOS asks, or turn on Wizard in System Settings › Privacy & Security › Files and Folders › Network Volumes. You can also copy the file into your Downloads folder and choose it again."
        case .internalDisk:
            return "Waiting for macOS to let Wizard read this file. Click Allow if macOS asks, or move the file into your Downloads folder and choose it again."
        }
    }

    func install() {
        guard !busy else { onProgress?("\(WizardOSName.text) is already being set up…", nil); return }
        busy = true   // held from here: the feed request can take seconds and must not race a file install
        diskBefore = WizardDiskIdentity.read(Self.diskURL); unpackedDisk = nil
        onProgress?("Finding the latest \(WizardOSName.text)…", nil)
        var req = URLRequest(url: Store.osFeedURL); req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async {
                guard let data, (resp as? HTTPURLResponse)?.statusCode == 200,
                      let feed = try? JSONDecoder().decode(Feed.self, from: data),
                      let items = Self.downloadItems(feed) else {
                    self.busy = false
                    self.onDone?(Self.error("Couldn't reach the \(WizardOSName.text) download\(err.map { " (\($0.localizedDescription))" } ?? ""). Check your connection and try again.")); return
                }
                self.feedVersion = feed.version
                self.onFeed?((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
                let archiveBytes = Self.archiveBytes(feed)
                let version = feed.version.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
                let folder = Self.downloads.appendingPathComponent(version.isEmpty ? "latest" : version, isDirectory: true)
                do {
                    // The download is kept on this Mac until it is unpacked, so it needs room as well.
                    try Self.checkFreeSpace(install: feed.totalInstallBytes + archiveBytes)
                } catch { self.busy = false; self.onDone?(error); return }
                // Only one download is kept: an older version's files are of no use any more.
                for old in (try? FileManager.default.contentsOfDirectory(at: Self.downloads, includingPropertiesForKeys: nil)) ?? []
                where old.lastPathComponent != folder.lastPathComponent { try? FileManager.default.removeItem(at: old) }
                self.onProgress?("Downloading \(WizardOSName.text) \(feed.version)… \(Self.sizeNote(feed))", 0)
                self.progress?.sizes(archive: archiveBytes, install: feed.installBytes ?? (11 << 30),
                                     part: items.compactMap(\.bytes).max() ?? archiveBytes)
                let dl = WizardOSDownload(items: items, folder: folder, wholeSHA256: feed.sha256, name: WizardOSName.text)
                var last = Date.distantPast
                dl.onProgress = { received, total in
                    guard Date().timeIntervalSince(last) > 0.25 else { return }
                    last = Date()
                    let all = total > 0 ? total : archiveBytes
                    let mb = Double(received) / 1_048_576, totalMB = Double(all) / 1_048_576
                    DispatchQueue.main.async {
                        guard self.download === dl else { return }
                        self.progress?.download(received)
                        self.onProgress?(String(format: "Downloading and unpacking \(WizardOSName.text) %@… %.0f of %.0f MB", feed.version, mb, totalMB),
                                         all > 0 ? min(1, Double(received) / Double(all)) : nil)
                    }
                }
                dl.onRetry = { part, attempt, why in
                    NSLog("Wizard: WizardOS download part %d failed (%@); trying again (attempt %d of %d)", part, why, attempt, dl.attempts)
                    DispatchQueue.main.async {
                        self.onProgress?("The download was interrupted (\(why)). Trying again, attempt \(attempt) of \(dl.attempts)…", nil)
                    }
                }
                // Each checked part goes to tar while the next downloads (try-wizard#328). The network only ever writes
                // files (try-wizard#177): a slow unpack waits on its own thread, never on the download.
                let parts = PartQueue()
                dl.onPartReady = { _, file in parts.add(file) }
                dl.onDone = { result in
                    DispatchQueue.main.async {
                        guard self.download === dl else { return }   // cancelled after the unpack failed
                        self.download = nil
                        switch result {
                        case .failure(let error):
                            parts.close(error)   // the unpack stops and reports this reason
                        case .success:
                            self.progress?.downloadFinished()
                            self.onProgress?("Unpacking \(WizardOSName.text) \(feed.version)…", nil)
                            parts.close(nil)
                        }
                    }
                }
                self.downloadFolder = folder
                guard self.unpack(parts, total: archiveBytes, picked: nil) else { return }
                self.download = dl
                dl.start()
            }
        }.resume()
    }

    /// The streaming tar that unpacks into the staging folder. `-S` writes runs of zero blocks as holes: the 0.4.0
    /// factory archive stores ~10.6 GiB of zeros as data, which without it took ~16 GB on the Mac instead of ~5.2 GB
    /// (try-wizard#231). The bytes read back the same, so the manifest hashes still match.
    static let tarArguments = ["-xJSf", "-", "-C"]
    /// The same, for plain tar: the app already decoded the xz on every core (WizardXZ, try-wizard#339). Still `-S`.
    static let plainTarArguments = ["-xSf", "-", "-C"]

    private func startTar(plain: Bool) throws {
        let staging = try Self.freshStaging()
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = (plain ? Self.plainTarArguments : Self.tarArguments) + [staging.path]
        let input = Pipe(), err = Pipe()
        p.standardInput = input; p.standardOutput = FileHandle.nullDevice; p.standardError = err
        do { try p.run() } catch { try? FileManager.default.removeItem(at: staging); throw error }
        tar = p; tarIn = input.fileHandleForWriting; tarErr = err
    }

    /// One archive, or its parts in order. Each part has its own hash; the whole archive is checked at the end.
    static func downloadItems(_ feed: Feed) -> [WizardOSDownload.Item]? {
        if let parts = feed.parts, !parts.isEmpty {
            let list = parts.compactMap { p in
                URL(string: p.url, relativeTo: Store.osFeedURL).map { WizardOSDownload.Item(url: $0.absoluteURL, sha256: p.sha256.lowercased(), bytes: p.bytes) }
            }
            return list.count == parts.count ? list : nil
        }
        guard let u = feed.url, let url = URL(string: u, relativeTo: Store.osFeedURL) else { return nil }
        return [WizardOSDownload.Item(url: url.absoluteURL, sha256: "", bytes: feed.bytes)]
    }

    /// Close tar's input and finish: check tar, then move the OS into place. Downloads were hash-checked already.
    private func completeTar(error: Error?) {
        guard let p = tar else { return }
        try? tarIn?.close(); tarIn = nil
        p.waitUntilExit(); tar = nil
        let tarText = String(data: tarErr?.fileHandleForReading.readDataToEndOfFile() ?? Data(), encoding: .utf8) ?? ""
        var result: Error? = error
        if result == nil && p.terminationStatus != 0 { result = Self.error("Unpacking \(WizardOSName.text) failed: \(tarText.suffix(200))") }
        if let result {
            try? FileManager.default.removeItem(at: Self.staging)
            DispatchQueue.main.async {
                // The unpack failed while parts still download: the rest isn't needed (checked parts stay for Try Again).
                self.download?.cancel(); self.download = nil
                self.busy = false; self.onDone?(result)
            }
            return
        }
        DispatchQueue.main.async { self.onProgress?("Checking \(WizardOSName.text)…", nil) }
        DispatchQueue.global(qos: .userInitiated).async {
            var last = Date.distantPast
            let r = Result<String?, Error> { try Self.finish(Self.staging) { done, total in
                // The check reads every unpacked byte (15+ GB): it shows how far it is instead of a bare spinner.
                guard Date().timeIntervalSince(last) > 0.25 else { return }
                last = Date()
                DispatchQueue.main.async {
                    self.progress?.check(done, total: total)
                    self.onProgress?(String(format: "Checking \(WizardOSName.text)… %.1f of %.1f GB", Double(done) / 1e9, Double(total) / 1e9),
                                     total > 0 ? Double(done) / Double(total) : nil)
                }
            } }
            DispatchQueue.main.async {
                // WizardOS is in place: its download is no longer needed. After a failure it stays for Try Again.
                if case .success = r, let folder = self.downloadFolder { try? FileManager.default.removeItem(at: folder) }
                if case .success(let unpacked) = r { self.unpackedDisk = unpacked }
                self.downloadFolder = nil
                self.busy = false
                if case .failure(let e) = r { self.onDone?(e) } else { self.onDone?(nil) }
            }
        }
    }

    static func error(_ s: String) -> NSError { NSError(domain: "Wizard", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }

    @discardableResult
    static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        try p.run(); p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if p.terminationStatus != 0 { throw error("\(URL(fileURLWithPath: tool).lastPathComponent) failed: \(text.suffix(300))") }
        return text
    }

    /// Streaming SHA-256 (CryptoKit): about 5x faster than shasum on multi-GB disk images.
    static func sha256(of url: URL, read: ((Int64) -> Void)? = nil) throws -> String {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        var hasher = SHA256()
        var bytes: Int64 = 0
        while try autoreleasepool(invoking: {
            guard let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            bytes += Int64(chunk.count); read?(bytes)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verifyManifest(in dir: URL, progress: ((Int64, Int64) -> Void)? = nil) throws {
        let bad = error("This file isn't a valid \(WizardOSName.text) image. Download it again from the release page.")
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let imageVersion = m["version"] as? String,
              // 0.3.0/0.4.0: the October disks. Newer: a standard-install WizardOS disk built by os-image.yml
              // (try-wizard#266) on the same Runtipi stack; any other stack can't boot this app's guest updates.
              ["0.3.0", "0.4.0"].contains(imageVersion)
                || (WizardShared.diskVersion(imageVersion, atLeast: [0, 6, 0])
                    && m["stack"] as? String == WizardShared.runtipiStack),
              let files = m["files"] as? [String: String], !files.isEmpty else { throw bad }
        let size = { (rel: String) in Int64((try? dir.appendingPathComponent(rel).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let total = files.keys.reduce(Int64(0)) { $0 + size($1) }
        var checked: Int64 = 0
        for (rel, want) in files {
            guard !rel.contains(".."), FileManager.default.fileExists(atPath: dir.appendingPathComponent(rel).path) else { throw bad }
            let got = try sha256(of: dir.appendingPathComponent(rel)) { progress?(checked + $0, total) }
            guard got == want.lowercased() else { throw bad }
            checked += size(rel)
        }
    }

    static func freshStaging() throws -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging
    }

    /// Check the unpacked image, then move it into place (keeping an existing Wizard's disk). Returns the identity of
    /// the unpacked disk when it is the one now in place, nil when the existing disk was kept (the new manifest.json
    /// moves in either way, so only a non-nil answer lets it speak for the disk; try-wizard#390).
    @discardableResult
    static func finish(_ staging: URL, progress: ((Int64, Int64) -> Void)? = nil) throws -> String? {
        let fm = FileManager.default
        let dest = WizardShared.osDir
        try verifyManifest(in: staging, progress: progress)
        let rootfs = staging.appendingPathComponent("rootfs.img")
        let disk = staging.appendingPathComponent("disk.img")
        try fm.moveItem(at: rootfs, to: disk)
        // Sparse 64 GB disk: only blocks Wizard actually writes take space on the Mac.
        let h = try FileHandle(forWritingTo: disk); try h.truncate(atOffset: 64 << 30); try h.close()
        var unpacked = WizardDiskIdentity.read(disk)
        if fm.fileExists(atPath: dest.path) {
            // Keep the existing disk (the Wizard's memory, chats and installed apps); only replace boot files.
            // A disk from a different stack (0.1/0.2 bundled Hermes vs the Runtipi-based WizardOS) can't boot the new
            // kernel's system, so it's kept beside it as disk-previous.img instead and the new disk is used.
            let old = dest.appendingPathComponent("disk.img")
            func stack(_ dir: URL) -> String {
                let m = (try? Data(contentsOf: dir.appendingPathComponent("manifest.json")))
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                return (m?["stack"] as? String) ?? "bundled-hermes"
            }
            if fm.fileExists(atPath: old.path) {
                if stack(dest) == stack(staging) {
                    try fm.removeItem(at: disk); try fm.moveItem(at: old, to: disk)
                    unpacked = nil   // the existing disk stays: the new manifest doesn't describe it
                } else {
                    let keep = staging.appendingPathComponent("disk-previous.img")
                    try? fm.removeItem(at: keep); try fm.moveItem(at: old, to: keep)
                }
            }
            if let mac = try? Data(contentsOf: dest.appendingPathComponent("mac-address")) {
                try mac.write(to: staging.appendingPathComponent("mac-address"))
            }
            try fm.removeItem(at: dest)
        }
        try fm.moveItem(at: staging, to: dest)
        // A move across volumes would copy (a new identity): then nothing ties the manifest to the disk.
        return unpacked != nil && WizardDiskIdentity.read(dest.appendingPathComponent("disk.img")) == unpacked ? unpacked : nil
    }
}

// MARK: - Wizard Host (back-end service) control

enum HostControl {
    static var embeddedHostURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/Wizard Host.app")
    }

    static var isRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.hostBundleID).contains {
            $0.bundleURL?.resolvingSymlinksInPath() == embeddedHostURL.resolvingSymlinksInPath()
        }
    }
    static var hasForeignRunner: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.hostBundleID).contains {
            $0.bundleURL?.resolvingSymlinksInPath() != embeddedHostURL.resolvingSymlinksInPath()
        }
    }

    /// Internal MVP: start on demand, never register or change daily login services.
    static func ensureRunning() {
        // Reset WizardOS… is erasing this Mac's WizardOS: nothing may start the Host again (try-wizard#249).
        guard !WizardReset.active else { NSLog("Wizard: reset in progress; not launching Wizard Host"); return }
        guard !hasForeignRunner else { NSLog("Wizard: another candidate's Host is running; not launching or controlling it"); return }
        if !isRunning {
            // try-wizard#453: with Run 24/7 on, launchd starts the Host (and restarts it after a crash).
            if WizardShared.alwaysOnOn, WizardAlwaysOnSettings.agent.status == .enabled, WizardAlwaysOnSettings.kickstartHost() {
                NSLog("Wizard: Wizard Host started through launchd (Run 24/7)"); return
            }
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = false; cfg.addsToRecentItems = false
            cfg.arguments = ["--wizard-data-home", WizardShared.supportDir.path]
            NSWorkspace.shared.openApplication(at: embeddedHostURL, configuration: cfg) { _, err in
                if let err { NSLog("Wizard: couldn't launch Wizard Host: \(err)") }
            }
        }
    }

    static func send(_ command: String) {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("org.humanitylabs.wizard.mvp.host.command"), object: command, userInfo: nil, deliverImmediately: true)
    }

    static func waitForLocalWizard(timeout: TimeInterval, tick: @escaping (TimeInterval) -> Void, done: @escaping (Bool) -> Void) {
        let start = Date()
        func poll() {
            WizardShared.probeReady { ok in
                DispatchQueue.main.async {
                    if ok { done(true); return }
                    let elapsed = Date().timeIntervalSince(start)
                    if elapsed > timeout { done(false); return }
                    tick(elapsed)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: poll)
                }
            }
        }
        poll()
    }
}

// MARK: - Native authority

/// A finished download, told to macOS the way Safari and Chrome do: the Dock's Downloads stack bounces and the file
/// is there in Downloads. Finder is never brought in front of Wizard, so saving a file the agent sent feels like the
/// browser instead of yanking the owner out of the chat (Miguel, 1 Dec 2026: "download should work just as well as
/// they do on the browser"). The shell's own toast ("Saved to Downloads") says where it went.
enum WizardDownloadNotice {
    static let dockNotification = Notification.Name("com.apple.DownloadFileFinished")
    static func finished(_ target: URL) {
        DistributedNotificationCenter.default().post(name: dockNotification, object: target.resolvingSymlinksInPath().path)
    }
}

/// Origins are protocol + host + effective port, never a hostname allowlist.
/// Authority comes from the selected backend, not navigation/redirect destinations.
struct NativeOrigin: Hashable {
    let scheme: String
    let host: String
    let port: Int
    init?(scheme: String, host: String, port: Int?) {
        let scheme = scheme.lowercased()
        guard ["http", "https"].contains(scheme), !host.isEmpty else { return nil }
        self.scheme = scheme; self.host = host.lowercased()
        self.port = port == nil || port == 0 ? (scheme == "https" ? 443 : 80) : port!
    }
    init?(_ url: URL) {
        guard let scheme = url.scheme, let host = url.host else { return nil }
        self.init(scheme: scheme, host: host, port: url.port)
    }
    init?(_ origin: WKSecurityOrigin) {
        self.init(scheme: origin.protocol, host: origin.host, port: origin.port)
    }
    var isInstalledApp: Bool { scheme == "http" && host == "localhost" && port == 48023 }
}

// MARK: - Native bridge (window.webkit.messageHandlers.wizardNative)

/// One namespaced page→native channel. Capabilities register a handler under a prefix
/// (e.g. "app.", later "meeting."). Message: {id, method, params}; reply via window.wizardNativeReply(id, result).
final class NativeBridge: NSObject, WKScriptMessageHandler {
    static let name = "wizardNative"
    static let shared = NativeBridge()
    typealias Handler = (_ method: String, _ params: [String: Any], _ reply: @escaping (Any?) -> Void) -> Void
    private var handlers: [String: Handler] = [:]

    override init() {
        super.init()
        register("app.") { method, _, reply in
            switch method {
            case "app.info":
                reply(["version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "",
                       "backend": Store.active?.kind.rawValue ?? "", "capabilities": Array(NativeBridge.shared.handlers.keys)])
            default: reply(nil)
            }
        }
    }

    func register(_ prefix: String, _ handler: @escaping Handler) { handlers[prefix] = handler }

    /// Installed by the owning window; no authority before its selection is known.
    weak var owner: WizardWindowController?
    private(set) var qaMessages: [[String: Any]] = []

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let web = message.webView, let body = message.body as? [String: Any],
              let method = body["method"] as? String else { return }
        // Setup's sign-in window is also asked for by the setup page this app carries (wizard-setup://, App/WizardSignIn.swift).
        let admitted = owner?.web === web && (owner?.allowsNative(message.frameInfo) == true
            || (method.hasPrefix("signin.") && owner?.allowsSetupSignIn(message.frameInfo) == true))
        // The committed main document that sent this message. A reply is delivered only while that same document is
        // still the one on screen: a reload or same-origin navigation in between drops it (wizard-os issue 387).
        let generation = owner?.documentGeneration
        if UserDefaults.standard.bool(forKey: "QAHooks") {
            qaMessages.append(["method": method, "mainFrame": message.frameInfo.isMainFrame, "generation": generation ?? 0,
                               "origin": "\(message.frameInfo.securityOrigin.protocol)://\(message.frameInfo.securityOrigin.host):\(message.frameInfo.securityOrigin.port)",
                               "admitted": admitted])
            if qaMessages.count > 200 { qaMessages.removeFirst() }
        }
        if UserDefaults.standard.bool(forKey: "QAHooks"), method == "qa.media-policy" {
            // Diagnostic only: real WK frame/origin, same production delegate.
            // Does not acquire a device or bypass native macOS consent.
            owner?.webView(web, requestMediaCapturePermissionFor: message.frameInfo.securityOrigin,
                           initiatedByFrame: message.frameInfo, type: .microphone) { _ in }
        }
        guard admitted else { return }
        if method == "chrome.regions" {
            owner?.updateDragRegions(body["params"] as? [String: Any] ?? [:]); return
        }
        let id = body["id"] ?? NSNull()
        var params = body["params"] as? [String: Any] ?? [:]
        let so = message.frameInfo.securityOrigin
        let caller = NativeOrigin(so)
        params["_origin"] = "\(so.protocol)://\(so.host)\(so.port != 0 ? ":\(so.port)" : "")"
        guard let handler = handlers.first(where: { method.hasPrefix($0.key) })?.value else { return }
        handler(method, params) { [weak self] result in
            let payload = (try? JSONSerialization.data(withJSONObject: ["id": id, "result": result ?? NSNull()], options: [.fragmentsAllowed]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "null"
            DispatchQueue.main.async {
                // A navigation while work is in flight must not leak its result.
                guard self?.owner?.web === web, self?.owner?.isTrustedDocument == true,
                      generation != nil, self?.owner?.documentGeneration == generation,
                      web.url.flatMap(NativeOrigin.init) == caller else { return }
                web.evaluateJavaScript("window.wizardNativeReply && window.wizardNativeReply(\(payload))")
            }
        }
    }
}

// MARK: - Local voice presentation

// Presentation: Shared/LocalVoiceBar.swift (LocalVoiceStatus, WizardLocalVoiceBar; try-wizard#267).

// MARK: - Native title-bar dragging

/// A hit-test-only overlay. Controls and everything below the header fall through
/// to WebKit; blank header space never receives a web text-selection mouseDown.
/// Which points drag is Shared/DragRegions.swift (try-wizard#160).
final class WizardDragView: NSView {
    weak var owner: WizardWindowController?
    var regions = WizardDragRegions.Regions()
    var header: CGRect { regions.header }
    var controls: [CGRect] { regions.controls }
    /// The window buttons' corner, where they are now (WizardWindowButtons).
    var buttonCorner = WizardDragRegions.buttonCorner
    private(set) var dragCount = 0
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let owner, owner.window?.styleMask.contains(.fullScreen) == false else { return nil }
        let p = convert(point, from: superview)
        // Keep the native traffic lights and their hover target untouched.
        if p.x < buttonCorner.width && p.y < buttonCorner.height { return nil }
        if !owner.overlay.isHidden { return p.y < 28 ? self : nil }
        guard owner.isTrustedDocument,
              WizardDragRegions.drags(regions, at: p, pageZoom: owner.web.pageZoom, viewSize: bounds.size,
                                      buttons: buttonCorner) else { return nil }
        return self
    }
    override func mouseDown(with event: NSEvent) {
        guard event.type == .leftMouseDown else { return }
        guard let window else { return }
        // A double-click on blank bar space does what the owner chose in System Settings ›
        // Desktop & Dock › "Double-click a window's title bar to", like a native title bar.
        if event.clickCount == 2, WizardTitleBarDoubleClick.isOn {
            WizardTitleBarDoubleClick.perform(on: window); return
        }
        dragCount += 1
        window.makeKeyAndOrderFront(nil)
        let start = window.convertPoint(toScreen: event.locationInWindow)
        let frame = window.frame
        // AppKit tracking consumes real mouse events, including off-window up.
        // Unlike a web gesture this never begins a selection or DOM click.
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            let screen = window.convertPoint(toScreen: next.locationInWindow)
            window.setFrameOrigin(NSPoint(x: frame.minX + screen.x - start.x,
                                          y: frame.minY + screen.y - start.y))
        }
    }
    static let script = WizardDragRegions.script
}

/// After Bring My Hermes, the AI runs only through Wizard's own Claude/ChatGPT connections (James, 31 Oct,
/// try-wizard#51). When the importer says neither is connected (`ai_connected: false`), the result dialog asks the
/// owner to connect one and opens that app. An older guest sends no `ai_connected`, so nothing new shows.
/// Off by default: `defaults write org.humanitylabs.wizard.mvp ImportConnectPrompt -bool YES` turns it on.
enum WizardImportConnectPrompt {
    static let key = "ImportConnectPrompt"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }
    static let title = "Your Hermes is in"
    static let line = "Connect Claude or ChatGPT so it can answer."
    static let choices: [(String, String)] = [("Connect Claude", "wizard-claude"), ("Connect ChatGPT", "wizard-chatgpt")]

    static func needed(_ result: [String: Any]?) -> Bool {
        guard isOn, let connected = result?["ai_connected"] as? Bool else { return false }
        return connected == false
    }

    /// The app behind the button the owner pressed; "Later" (the last button) opens nothing.
    static func appId(for response: NSApplication.ModalResponse) -> String? {
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard index >= 0, index < choices.count else { return nil }
        return choices[index].1
    }

    /// Opens the installed connection app, else its App Store page (wizard-ux `window.WizOpenApp`).
    static func openScript(_ appId: String) -> String {
        guard choices.contains(where: { $0.1 == appId }) else { return "false" }
        return "(() => { const o = window.WizOpenApp; if (typeof o !== 'function') return false; " +
            "return o('\(appId)') || o('app-store', '/wizard-os-home/store/index.html?app=\(appId)'); })()"
    }
}

/// Mac app updates can't wait forever (try-wizard#128; rules in Shared/ReadyUpdate.swift). Later hides the bar until
/// tomorrow, an update ready for 3 days is offered when the owner quits, and a critical release has no Later.
/// On for every Mac since James's yes; the old `UpdateDeadlines` switch is gone and its stored value is cleared at launch.
/// QA: `defaults write org.humanitylabs.wizard.mvp UpdateDeadlinesClockOffset -float 86400` moves its clock a day on.
enum WizardUpdateDeadlines {
    static var now: Date { Date().addingTimeInterval(UserDefaults.standard.double(forKey: "UpdateDeadlinesClockOffset")) }
}

/// Standard first on a fresh Mac (try-wizard#171, pair of wizard-ux#1800; on for everyone since James's yes): the front
/// door opens without `?private_first=1`, as on Linux: a fresh Wizard's brain step takes Claude or ChatGPT and private
/// AI is offered after, in the Welcome. Private first (try-wizard#134) still runs when the box asks for it (guest env
/// WIZARD_PRIVATE_FIRST=1 or the box's own `wizard/private-first-setup` switch), and a setup that already asked keeps
/// it. The old `PrivateFirstSetup` and `StandardFirstSetup` switches are gone; their stored values are cleared at launch.
enum WizardPrivateFirstSetup {
    /// The front door address the window opens on This Mac.
    static var setupURL: URL { URL(string: "http://127.0.0.1:\(WizardShared.setupPort)/")! }
}

/// Maps may use the Mac's location (try-wizard#135, part of wizard-ux#1629). WebKit asks the app before any page
/// gets `navigator.geolocation`; without an answer it is always denied. The app answers only for
/// the Wizard's own shell page and the Wizard's own addresses, shows macOS's own location prompt first and grants
/// only if the owner accepts (decisions in Shared/AppLocation.swift). The shell's `wizard/app-location` switch decides
/// which app frame may ask at all (only an app that declared `permissions: [geolocation]`, today Maps).
/// On for every Mac (try-wizard#135 approved); the old `AppLocation` switch is gone.
enum WizardAppLocation {
    /// Installed apps on This Mac open from their own address (`localhost`, same port as the shell).
    static var thisMacAppsOrigin: NativeOrigin? { NativeOrigin(scheme: "http", host: "localhost", port: Int(WizardShared.uxPort)) }
}

// Music and Podcasts show in Control Center's Now Playing and answer the media keys / AirPods buttons (try-wizard#142,
// the Mac part of wizard-ux#1661): title, artist/show, artwork and progress; play/pause, skip back 15 / forward 30 for
// Podcasts, next/previous for Music, all routed to the playing app's own page. Clicking Now Playing brings Wizard
// forward on that app. Only those two apps (Shared/NowPlaying.swift); the class is App/WizardNowPlaying.swift.
// On for every Mac (try-wizard#142 approved); the old `NowPlaying` switch is gone and its stored value is cleared at
// launch.

/// Shows macOS's location prompt (once; macOS remembers the answer) and reports the owner's choice.
final class WizardLocationConsent: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var waiting: [(WizardAppLocationRule.Access) -> Void] = []
    private var timeout: Timer?

    override init() {
        super.init()
        manager.delegate = self
    }

    var access: WizardAppLocationRule.Access { WizardAppLocationRule.Access(rawStatus: manager.authorizationStatus.rawValue) }

    func ask(_ done: @escaping (WizardAppLocationRule.Access) -> Void) {
        waiting.append(done)
        guard waiting.count == 1 else { return }
        manager.requestWhenInUseAuthorization()
        // A prompt nobody answers is a no, so the page never hangs.
        timeout = Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { [weak self] _ in self?.finish(.notAsked) }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let now = access
        guard now != .notAsked, !waiting.isEmpty else { return }
        finish(now)
    }

    private func finish(_ access: WizardAppLocationRule.Access) {
        timeout?.invalidate(); timeout = nil
        let done = waiting; waiting = []
        done.forEach { $0(access) }
    }
}

/// Installs updated from builds before 0.8.0 still live in `Wizard MVP.app` (Sparkle keeps the old file name), so the
/// Dock, Cmd-Tab and Finder say "Wizard MVP" (try-wizard#124). At launch, while nothing holds the old path, the app
/// renames itself to WizardOS.app and reopens from there. Data folder, bundle id and settings don't move.
enum WizardBundleRelaunch {
    /// True when the app renamed itself and is about to reopen: the caller must not start anything.
    @MainActor static func renameAndRelaunchIfNeeded() -> Bool {
        let bundle = Bundle.main.bundleURL
        let me = getpid()
        let facts = WizardBundleName.Facts(
            bundle: bundle,
            hostRunning: !NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.hostBundleID).isEmpty,
            otherAppRunning: NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.appBundleID)
                .contains { $0.processIdentifier != me },
            updatePhase: WizardUpdate.json(WizardUpdate.journal)["phase"] as? String)
        let fm = FileManager.default
        guard let target = WizardBundleName.renameTarget(facts, exists: { fm.fileExists(atPath: $0) },
                                                        writable: { fm.isWritableFile(atPath: $0) }) else { return false }
        guard WizardBundleName.rename(bundle, to: target) else {
            NSLog("Wizard: couldn't rename \(bundle.path) to \(target.lastPathComponent); keeping the old name")
            return false
        }
        // Reopen from the new path once this process has gone, so only one copy ever runs.
        guard reopen(target, after: [me]) else {
            // Can't reopen: put the app back where it was and carry on under the old name.
            NSLog("Wizard: couldn't reopen as \(target.lastPathComponent); keeping the old name")
            if !WizardBundleName.rename(target, to: bundle) { NSLog("Wizard: couldn't move the app back to \(bundle.path)") }
            return false
        }
        NSLog("Wizard: renamed \(bundle.lastPathComponent) to \(target.lastPathComponent); reopening")
        exit(0)
    }

    /// Opens `target` once every process in `pids` (this one included) has gone, so only one copy ever runs, and tries
    /// again when macOS refuses (WizardInstallLocation.reopenScript, try-wizard#488). False when that can't be arranged.
    static func reopen(_ target: URL, after pids: [Int32]) -> Bool {
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
        reopen.arguments = ["-c", WizardInstallLocation.reopenScript, "wizard-reopen", target.path] + pids.map { String($0) }
        do { try reopen.run(); return true } catch {
            NSLog("Wizard: couldn't start the reopen of \(target.path): \(error)")
            return false
        }
    }

    /// One copy only (Miguel, 18 Dec 2026; Jan, 21 Dec 2026): a launch from /Applications or ~/Applications retires
    /// every OLDER WizardOS (same bundle id, WizardOS.app or the October MVP's Wizard MVP.app) in either Applications
    /// folder, so Spotlight, the Dock and Launch Services can't open an old copy (rules: WizardInstallLocation.homeCopies).
    /// Copies are found at the known names and through Launch Services; anything outside the two Applications folders
    /// (Downloads, a mounted DMG) is never touched. Anything still running from an old copy (its window or its Wizard
    /// Host), or from a copy already in the Trash, is asked to quit normally (the Host stops WizardOS cleanly), and this
    /// copy reopens once they are gone; then the old copies go to the Trash (Put Back works) and their Dock icons point
    /// here. Same data folder, settings and Wizard: nothing else moves. A newer copy is opened instead of this older one.
    /// True when the app is about to reopen: start nothing.
    static let retryKey = "HomeCopyRetireAskedAt"
    @MainActor static func retireHomeCopiesIfNeeded() -> Bool {
        let bundle = Bundle.main.bundleURL
        let me = getpid()
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var found = WizardInstallLocation.homeCopyCandidates(home: home).filter { fm.fileExists(atPath: $0.path) }
        found += NSWorkspace.shared.urlsForApplications(withBundleIdentifier: WizardShared.appBundleID)
            .filter { WizardInstallLocation.applicationsFolder(of: $0, home: home) != nil }
        var copies: [URL: Int] = [:]
        for url in found {
            let key = url.standardizedFileURL
            guard copies[key] == nil, fm.fileExists(atPath: key.path),
                  Bundle(url: key)?.bundleIdentifier == WizardShared.appBundleID else { continue }
            copies[key] = WizardInstallLocation.build(of: key) ?? 0
        }
        let facts = WizardInstallLocation.HomeCopyFacts(
            bundle: bundle, home: home, build: WizardInstallLocation.build(of: bundle) ?? 0, copies: copies,
            updatePhase: WizardUpdate.json(WizardUpdate.journal)["phase"] as? String)
        let decision = WizardInstallLocation.homeCopies(facts)
        if case .open(let newer) = decision {
            guard reopen(newer, after: [me]) else { return false }
            NSLog("Wizard: \(newer.path) is newer than \(bundle.path); opening it instead")
            exit(0)
        }
        var old: [URL] = []
        if case .retire(let list) = decision { old = list }
        let ours = bundle.standardizedFileURL.path
        let updating = WizardInstallLocation.updateInFlightPhases.contains(facts.updatePhase ?? "")
        let running = (NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.appBundleID)
            + NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.hostBundleID))
            .filter { r in
                guard r.processIdentifier != me, let u = r.bundleURL, !u.standardizedFileURL.path.hasPrefix(ours + "/") else { return false }
                return WizardInstallLocation.runsFrom(u, old)
                    || (!updating && WizardInstallLocation.isStaleRunner(u, home: home, exists: { fm.fileExists(atPath: $0) }))
            }
        if !running.isEmpty {
            // Asked once in the last 10 minutes and it still runs (e.g. a backup kept it open): carry on as two
            // copies this time; the next launch tries again.
            let asked = UserDefaults.standard.double(forKey: retryKey)
            if asked > 0, Date().timeIntervalSince1970 - asked < 600 {
                NSLog("Wizard: an older WizardOS still runs; keeping it for now")
                return false
            }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: retryKey)
            let pids = running.map(\.processIdentifier)
            running.forEach { $0.terminate() }
            guard reopen(bundle, after: pids + [me]) else { return false }
            NSLog("Wizard: asked an older WizardOS to quit (pids \(pids.map { String($0) }.joined(separator: ","))); reopening from \(bundle.path)")
            exit(0)
        }
        UserDefaults.standard.removeObject(forKey: retryKey)
        for url in old {
            var out: NSURL?
            do {
                try fm.trashItem(at: url, resultingItemURL: &out)
                WizardDockApps.shared.replaceInDock(url, with: bundle)
                NSLog("Wizard: moved the older \(url.path) to the Trash; WizardOS now lives in \(bundle.path)")
            } catch {
                NSLog("Wizard: couldn't move \(url.path) to the Trash: \(error)")
            }
        }
        return false
    }

    /// The original path of a translocated bundle (Security's SecTranslocateCreateOriginalPathForURL, macOS 10.12+;
    /// looked up at run time because it is not in the public headers). Nil when not translocated or unknown.
    static func translocationOriginal(_ url: URL) -> URL? {
        guard url.path.contains("/AppTranslocation/"),
              let h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
              let sym = dlsym(h, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        typealias Original = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        return unsafeBitCast(sym, to: Original.self)(url as CFURL, nil)?.takeRetainedValue() as URL?
    }

    /// try-wizard#250: opened from the DMG (or the translocated copy of a download), WizardOS installs itself into
    /// ~/Applications and reopens from there, because some Macs never start an ad-hoc app in /Applications. True when
    /// the app is about to reopen from ~/Applications: the caller must not start anything.
    @MainActor static func installAndRelaunchIfNeeded() -> Bool {
        let bundle = Bundle.main.bundleURL
        let me = getpid()
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Drag to Applications: a quarantined /Applications copy Gatekeeper translocated (not a person's Finder drag)
        // is reopened where it lives, approved, so one copy stays in /Applications (and retires ~/Applications).
        if let original = WizardInstallLocation.translocatedFromApplications(
                bundle: bundle, original: translocationOriginal(bundle),
                systemApplications: URL(fileURLWithPath: "/Applications", isDirectory: true)),
           !NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.appBundleID).contains(where: { $0.processIdentifier != me }),
           WizardBoundedProcess.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", original.path], timeout: 30).status == 0,
           reopen(original, after: [me]) {
            NSLog("Wizard: translocated copy of \(original.path); approved it and reopening from there")
            exit(0)
        }
        let target = WizardInstallLocation.target(home: home)
        let facts = WizardInstallLocation.Facts(
            bundle: bundle, home: home,
            build: WizardInstallLocation.build(of: bundle) ?? Int.max,
            installedBuild: WizardInstallLocation.build(of: target),
            readOnlyVolume: (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false,
            otherAppRunning: NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.appBundleID)
                .contains { $0.processIdentifier != me },
            hostRunning: !NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.hostBundleID).isEmpty,
            updatePhase: WizardUpdate.json(WizardUpdate.journal)["phase"] as? String)
        switch WizardInstallLocation.decide(facts) {
        case .stay:
            return false
        case .open(let installed):
            guard reopen(installed, after: [me]) else { return false }
            NSLog("Wizard: \(installed.path) is already installed (build \(facts.installedBuild ?? 0)); opening it instead of \(bundle.path)")
            exit(0)
        case .install(let dest):
            let fm = FileManager.default
            let ok = WizardInstallLocation.install(
                bundle, to: dest, pid: me,
                copy: { WizardBoundedProcess.run("/usr/bin/ditto", [$0.path, $1.path], timeout: 120).status == 0 },
                clearQuarantine: { WizardBoundedProcess.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", $0.path], timeout: 30).status == 0 },
                trash: { old in
                    var out: NSURL?
                    do { try fm.trashItem(at: old, resultingItemURL: &out) } catch { return nil }
                    return out as URL?
                })
            guard ok else {
                NSLog("Wizard: couldn't install into \(dest.path); running from \(bundle.path)")
                return false
            }
            guard reopen(dest, after: [me]) else {
                NSLog("Wizard: installed \(dest.path) but couldn't reopen it; running from \(bundle.path)")
                return false
            }
            NSLog("Wizard: installed into \(dest.path); reopening from there")
            exit(0)
        }
    }
}

/// Double-click on the blank top bar, read from the system title-bar setting (issue #19).
/// Off by default: `defaults write org.humanitylabs.wizard.mvp TitleBarDoubleClick -bool YES` turns it on.
enum WizardTitleBarDoubleClick {
    static let key = "TitleBarDoubleClick"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }

    enum Action: Equatable { case zoom, minimize, none }

    /// `AppleActionOnDoubleClick` is "Fill", "Maximize" (Zoom), "Minimize" or "None"; older systems
    /// only set `AppleMiniaturizeOnDoubleClick`. Unset means the macOS default, which zooms.
    static func action(for value: String?, legacyMinimize: Bool) -> Action {
        switch value ?? "" {
        case "Minimize": return .minimize
        case "None": return .none
        case "Fill", "Maximize": return .zoom
        default: return legacyMinimize ? .minimize : .zoom
        }
    }

    static func perform(on window: NSWindow) {
        let defaults = UserDefaults.standard
        switch action(for: defaults.string(forKey: "AppleActionOnDoubleClick"),
                      legacyMinimize: defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick")) {
        case .zoom: window.performZoom(nil)
        case .minimize: window.performMiniaturize(nil)
        case .none: break
        }
    }
}

/// How much room the window buttons take at the top left, told to the page (issue #19, try-wizard#319).
/// Wizard UX reserves `--wz-titlebar-left` (where the buttons end, plus `gap`) and `--wz-titlebar-top` (how far down
/// they reach, plus the same gap). Both are page (CSS) px, so they follow page zoom, and both are 0 in full screen,
/// where the buttons are hidden. Always on for Wizard pages: the double-click keeps its own `TitleBarDoubleClick` switch.
enum WizardTitleBarInset {
    static let gap: CGFloat = 12
    static func cssLeft(buttonsMaxX: CGFloat, pageZoom: CGFloat, fullScreen: Bool) -> Int {
        if fullScreen || buttonsMaxX <= 0 { return 0 }
        let zoom = pageZoom > 0 ? pageZoom : 1
        return Int(((buttonsMaxX + gap) / zoom).rounded(.up))
    }
    /// `buttonsMinY` is the buttons' lowest edge in window coordinates (origin bottom left), so the distance from the
    /// window's top edge is `windowHeight - buttonsMinY`.
    static func cssTop(buttonsMinY: CGFloat, windowHeight: CGFloat, pageZoom: CGFloat, fullScreen: Bool) -> Int {
        let reach = windowHeight - buttonsMinY
        if fullScreen || windowHeight <= 0 || reach <= 0 { return 0 }
        let zoom = pageZoom > 0 ? pageZoom : 1
        return Int(((reach + gap) / zoom).rounded(.up))
    }
    static func script(left: Int, top: Int) -> String {
        "document.documentElement.style.setProperty('--wz-titlebar-left','\(left)px');" +
        "document.documentElement.style.setProperty('--wz-titlebar-top','\(top)px')"
    }
}

/// Setup finished: the Wizard opens filling the screen's visible area (zoomed, not a separate full-screen Space), the
/// first time only (Miguel, sprint mode). Setup itself keeps the window's size. After that the owner's own size is kept:
/// the window's frame autosave ("WizardMainWindow") stores every resize, and this never runs again on this Mac.
enum WizardWindowFill {
    static let doneKey = "WizardFilledScreenAfterSetup"
    static func afterSetup(_ window: NSWindow) {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)
        guard !window.styleMask.contains(.fullScreen), let screen = window.screen ?? NSScreen.main else { return }
        window.setFrame(screen.visibleFrame, display: true, animate: true)
        window.saveFrame(usingName: "WizardMainWindow")
    }
}

// MARK: - Zoom

/// Page zoom for the main window (View › Zoom In / Zoom Out / Actual Size), kept across launches.
enum WizardZoom {
    static let key = "WizardPageZoom"
    static let steps: [CGFloat] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2]
    static var saved: CGFloat {
        get {
            let v = CGFloat(UserDefaults.standard.double(forKey: key))
            return v >= steps.first! && v <= steps.last! ? v : 1
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: key) }
    }
    /// A new WizardOS disk starts at Actual Size (try-wizard#266). The saved zoom lives in the app's settings, which
    /// outlive deleting the app and its WizardOS folder, so without this a Mac zoomed in once opened every new Wizard
    /// zoomed in. Zooming again afterwards is kept as before.
    @MainActor static func resetForFreshInstall(_ web: WKWebView) {
        UserDefaults.standard.removeObject(forKey: key)
        web.pageZoom = 1
    }
    /// The next step above (by > 0) or below (by < 0) the current zoom, clamped to the ends.
    static func step(from current: CGFloat, by: Int) -> CGFloat {
        if by > 0 { return steps.first { $0 > current + 0.001 } ?? steps.last! }
        return steps.last { $0 < current - 0.001 } ?? steps.first!
    }
}

// MARK: - Window

final class WizardWindowController: NSWindowController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let web: WKWebView
    let dragView = WizardDragView()
    private var dragMonitor: Any?
    private(set) var qaMedia: [[String: Any]] = []
    let overlay = WizardScreenOverlay()
    let title = NSTextField(wrappingLabelWithString: "")
    let subtitle = NSTextField(wrappingLabelWithString: "")
    let progress = NSProgressIndicator()
    let stack = NSStackView()
    var buttons: [NSButton] = []
    /// Optional small muted line under the buttons ("what happens next") and a quieter footer below it (Jan's
    /// welcome screen, 21 Dec 2026); both are rebuilt by every showOverlay call.
    let note = NSTextField(wrappingLabelWithString: "")
    var footer: NSStackView?
    var footerButton: NSButton?
    /// Robert's onboarding screens 01 and 02 (27 Dec 2026): their gradient, the line ending in a link, the mark.
    enum OverlayLook { case standard, onboarding }
    let backdrop = WizardOnboardingBackdrop()
    var linkRow: NSStackView?
    private var stackCenterY: NSLayoutConstraint?
    private var stackTop: NSLayoutConstraint?
    private var stackPreferredWidth: NSLayoutConstraint?
    var loadedAt: Date?
    let installer = OSInstaller()
    private let voiceBar = NSView()
    private let voiceLabel = NSTextField(labelWithString: "")
    private let voiceProgress = NSProgressIndicator()
    private let voiceRetry = NSButton(title: "Retry", target: nil, action: nil)
    private var voiceHeight: NSLayoutConstraint!
    private var voiceTimer: Timer?
    private var voiceTask: URLSessionDataTask?
    private var voiceGeneration = UUID()
    // Backend-session lifetime is independent of a status request/retry.
    private var voiceConnectionGeneration = UUID()
    private var voiceRetryPending = false
    private var qaVoiceOrigin: URL?
    private var voiceProgressQA: Any {
        if voiceProgress.isHidden { return NSNull() }
        return voiceProgress.isIndeterminate ? "indeterminate" : voiceProgress.doubleValue
    }
    var localVoiceQAState: [String: Any] {
        ["visible": !voiceBar.isHidden, "summary": voiceLabel.stringValue,
         "retryEnabled": voiceRetry.isEnabled && !voiceRetry.isHidden, "retryVisible": !voiceRetry.isHidden,
         "progress": voiceProgressQA,
         "retryPending": voiceRetryPending,
         "polling": voiceTimer != nil, "height": voiceHeight?.constant ?? 0,
         "connectionGeneration": voiceConnectionGeneration.uuidString,
         "webHeight": web.bounds.height, "contentHeight": window?.contentView?.bounds.height ?? 0]
    }

    init() {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = UserDefaults.standard.bool(forKey: "QAHooks") && UserDefaults.standard.bool(forKey: "QAWebStorage") ? .nonPersistent() : .default()
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")
        cfg.userContentController.add(NativeBridge.shared, name: NativeBridge.name)
        // window.wizardNative.meetings etc. — present only inside Wizard.app; pages fall back to web APIs elsewhere.
        cfg.userContentController.addUserScript(WKUserScript(source: MeetingBridge.adapterJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController.addUserScript(WKUserScript(source: WizardDragView.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // The shell's Add to home screen, answered with a Dock icon per app (try-wizard#147). After the meeting adapter.
        cfg.userContentController.addUserScript(WKUserScript(source: WizardDockApps.portJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // Music and Podcasts in Now Playing (try-wizard#142, on for everyone).
        WizardNowPlayingCenter.install(into: cfg.userContentController)
        // QA hooks only (the Fresh Mac check, try-wizard#468): what each app pane itself shows; nothing on an owner's Mac.
        WizardQAFrames.install(into: cfg.userContentController)
        // Connect brain's Claude/ChatGPT sign-in opens in a window of this app and its code is filled in
        // (App/WizardSignIn.swift, NativeBridge "signin."); the setup page looks for this flag.
        cfg.userContentController.addUserScript(WKUserScript(source: "window.wizardSignInWindow = 1", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // The setup page this app carries, answered by the app while WizardOS still installs (try-wizard#341).
        cfg.setURLSchemeHandler(WizardSetupSchemeHandler.shared, forURLScheme: WizardEarlySetup.scheme)
        web = WKWebView(frame: .zero, configuration: cfg)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Wizard"
        window.titlebarAppearsTransparent = true
        // Wizard's own top bar is the title bar. A visible system title draws "Wizard" after the window buttons,
        // on top of the bar's Home button; hidden, it still names the window in Mission Control and the Window menu.
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 380, height: 560)
        window.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.06, blue: 0.08, alpha: 1)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setFrameAutosaveName("WizardMainWindow")
        if !window.setFrameUsingName("WizardMainWindow") { window.center() }
        super.init(window: window)
        NativeBridge.shared.owner = self
        WizardNowPlayingCenter.shared.owner = self
        WizardSignIn.shared.owner = self
        NativeBridge.shared.register("signin.") { method, params, reply in
            WizardSignIn.shared.handle(method, params); reply(nil)
        }
        // files.save: the shell's Save button (photo viewer, file cards) hands over the bytes it holds (try-wizard#139).
        NativeBridge.shared.register("files.") { [weak self] method, params, reply in
            guard method == "files.save", let self else { reply(["status": "failed", "error": "unsupported"]); return }
            self.saveFromPage(params, reply: reply)
        }
        // dock.message: the shell's home-screen port (status, pin, pinned, refresh), see App/WizardDockApps.swift.
        NativeBridge.shared.register("dock.") { method, params, reply in
            guard method == "dock.message", let data = params["data"] as? String else { reply(nil); return }
            WizardDockApps.shared.answer(data, reply: reply)
        }
        WizardDockApps.shared.install(window: window)
        // updates.*: the Mac app's own update state for the page (try-wizard#126; on for every Mac, the old `AppUpdates`
        // switch is gone). Every change also reaches the trusted page as `wizard:app-update` (sendAppUpdate).
        NativeBridge.shared.register("updates.") { method, params, reply in
            let updater = WizardUpdater.shared
            switch method {
            case "updates.status": reply(updater.status)
            // The page shows the notice as a notification (wizard-ux core/notify.js): the update card steps aside.
            case "updates.notices": updater.pageNotices = (params["on"] as? Bool) == true; reply(updater.status)
            case "updates.action": reply(updater.actionFromPage())
            case "updates.later": reply(updater.laterFromPage())
            case "updates.dismiss": reply(updater.dismissFromPage())
            case "updates.check": updater.checkFromPage { reply($0) }
            case "updates.install": reply(updater.installFromPage())
            case "updates.download": reply(updater.downloadFromPage())
            default: reply(nil)
            }
        }
        WizardUpdater.shared.onStatus = { [weak self] status in self?.sendAppUpdate(status) }
        dragView.owner = self
        window.isMovableByWindowBackground = false

        web.navigationDelegate = self
        web.uiDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        web.customUserAgent = nil
        web.allowsBackForwardNavigationGestures = false
        web.pageZoom = WizardZoom.saved

        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = window.backgroundColor.cgColor
        window.contentView = root
        voiceBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(voiceBar)
        voiceHeight = voiceBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([voiceBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                                     voiceBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                                     voiceBar.bottomAnchor.constraint(equalTo: root.bottomAnchor), voiceHeight])
        voiceBar.isHidden = true
        // A slim strip (try-wizard#267): one short line, a small real progress bar, Retry only after a failure.
        voiceLabel.font = .systemFont(ofSize: 11)
        voiceLabel.textColor = .secondaryLabelColor
        voiceLabel.lineBreakMode = .byTruncatingTail
        voiceLabel.maximumNumberOfLines = 1
        voiceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        voiceProgress.style = .bar
        voiceProgress.controlSize = .small
        voiceProgress.minValue = 0; voiceProgress.maxValue = 1
        voiceProgress.isDisplayedWhenStopped = true
        voiceRetry.target = self; voiceRetry.action = #selector(retryLocalVoice)
        voiceRetry.bezelStyle = .rounded
        voiceRetry.controlSize = .small
        voiceRetry.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        voiceRetry.isHidden = true
        for v in [voiceLabel, voiceProgress, voiceRetry] { v.translatesAutoresizingMaskIntoConstraints = false; voiceBar.addSubview(v) }
        NSLayoutConstraint.activate([voiceLabel.leadingAnchor.constraint(equalTo: voiceBar.leadingAnchor, constant: 12),
                                     voiceLabel.centerYAnchor.constraint(equalTo: voiceBar.centerYAnchor),
                                     voiceProgress.leadingAnchor.constraint(equalTo: voiceLabel.trailingAnchor, constant: 10),
                                     voiceProgress.centerYAnchor.constraint(equalTo: voiceBar.centerYAnchor),
                                     voiceProgress.widthAnchor.constraint(equalToConstant: 120),
                                     voiceProgress.trailingAnchor.constraint(lessThanOrEqualTo: voiceRetry.leadingAnchor, constant: -10),
                                     voiceRetry.trailingAnchor.constraint(equalTo: voiceBar.trailingAnchor, constant: -10),
                                     voiceRetry.centerYAnchor.constraint(equalTo: voiceBar.centerYAnchor)])
        for v in [web, overlay] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
            NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                                         v.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                                         v.topAnchor.constraint(equalTo: root.topAnchor),
                                         v.bottomAnchor.constraint(equalTo: voiceBar.topAnchor)])
        }
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = window.backgroundColor.cgColor
        buildOverlay()
        dragView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(dragView)
        NSLayoutConstraint.activate([dragView.leadingAnchor.constraint(equalTo: web.leadingAnchor),
                                     dragView.trailingAnchor.constraint(equalTo: web.trailingAnchor),
                                     dragView.topAnchor.constraint(equalTo: web.topAnchor),
                                     dragView.bottomAnchor.constraint(equalTo: web.bottomAnchor)])
        // Last, so the update card lies over the page and the app's own screens (try-wizard#482).
        let card = WizardUpdater.shared.view
        overlay.onCover = { [weak self] in card.pageCovered = $0; self?.placeWindowButtons() }
        card.pageCovered = !overlay.isHidden
        // The encryption card (try-wizard#494) sits under the update card, or in its place while that one is hidden.
        let encryption = WizardEncryptionNotice.shared
        card.onExtent = { encryption.card.pageBarHeight = max(card.pageBarHeight, $0) }
        encryption.card.onExtent = { [weak self] bottom in
            self?.stackTop?.constant = max(24, (bottom > 0 ? bottom : card.bottomEdge) + 12)
        }
        WizardUpdater.shared.attach(to: root)
        encryption.attach(to: root)
        // WKWebView / transparent native chrome can win ordinary view routing.
        // Intercept only this window's authenticated blank header mouseDown;
        // controls, desktop content and other windows retain normal AppKit input.
        dragMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            let point = self.dragView.convert(event.locationInWindow, from: nil)
            let parentPoint = self.dragView.convert(point, to: self.dragView.superview)
            guard self.dragView.hitTest(parentPoint) != nil else { return event }
            self.dragView.mouseDown(with: event)
            return nil
        }
    }
    deinit { if let dragMonitor { NSEvent.removeMonitor(dragMonitor) } }
    required init?(coder: NSCoder) { fatalError() }

    private func buildOverlay() {
        let mark = NSImageView(image: WizardBrand.image())
        mark.identifier = NSUserInterfaceItemIdentifier("wizard-brand-hat")
        mark.imageScaling = .scaleProportionallyUpOrDown
        mark.widthAnchor.constraint(equalToConstant: 52).isActive = true
        mark.heightAnchor.constraint(equalToConstant: 62).isActive = true
        title.font = .systemFont(ofSize: 24, weight: .semibold)
        title.textColor = .white
        title.alignment = .center
        subtitle.font = .systemFont(ofSize: 14)
        subtitle.textColor = NSColor(white: 0.72, alpha: 1)
        subtitle.alignment = .center
        title.maximumNumberOfLines = 0
        subtitle.maximumNumberOfLines = 0
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitle.lineBreakMode = .byWordWrapping
        progress.style = .bar
        progress.isIndeterminate = true
        progress.controlSize = .small
        progress.widthAnchor.constraint(equalToConstant: 280).isActive = true
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        [mark, title, subtitle, progress].forEach { stack.addArrangedSubview($0) }
        stack.setCustomSpacing(6, after: title)
        // Long paths and download notes must stay readable at the minimum window
        // size. Scroll only when needed rather than clipping the explanation.
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let document = NSView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        backdrop.frame = overlay.bounds
        backdrop.autoresizingMask = [.width, .height]
        backdrop.isHidden = true
        overlay.addSubview(backdrop)
        overlay.addSubview(scroll)
        document.addSubview(stack)
        let preferredWidth = stack.widthAnchor.constraint(equalToConstant: 460)
        preferredWidth.priority = .defaultLow
        stackPreferredWidth = preferredWidth
        // The text stays centred, moves down only when it would reach under the update card, and scrolls only when it
        // doesn't fit below that. Both priorities are under 500, so the text never resizes the window.
        let stackTop = stack.topAnchor.constraint(greaterThanOrEqualTo: document.topAnchor, constant: 24)
        self.stackTop = stackTop
        let fits = document.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor)
        fits.priority = NSLayoutConstraint.Priority(490)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: overlay.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor),
            stack.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            stackTop, fits,
            stack.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(lessThanOrEqualTo: document.widthAnchor, constant: -48),
            preferredWidth,
            title.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitle.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        let centerY = stack.centerYAnchor.constraint(equalTo: document.centerYAnchor)
        centerY.priority = NSLayoutConstraint.Priority(480)
        centerY.isActive = true
        stackCenterY = centerY
    }

    func showOverlay(_ t: String, _ s: String, progress p: Double? = nil, spinning: Bool = true, actions: [(String, Selector)] = [],
                     note noteText: String? = nil, footer footerSpec: (text: String, action: (String, Selector))? = nil,
                     look: OverlayLook = .standard, line: (text: String, link: (String, Selector))? = nil) {
        overlay.isHidden = false
        let onboarding = look == .onboarding
        backdrop.isHidden = !onboarding
        backdrop.needsDisplay = true
        // Robert's mockups sit 11 pt above the window's middle; the other screens stay centred.
        stackCenterY?.constant = onboarding ? -11 : 0
        // Wide enough for Robert's first line on one line (it is 548 pt in SF Pro 17).
        stackPreferredWidth?.constant = onboarding ? 600 : 460
        title.font = onboarding ? WizardOnboardingStyle.titleFont : .systemFont(ofSize: 24, weight: .semibold)
        title.textColor = onboarding ? WizardOnboardingStyle.title : .white
        title.stringValue = t
        if onboarding {
            subtitle.font = WizardOnboardingStyle.bodyFont
            subtitle.textColor = WizardOnboardingStyle.body
            subtitle.attributedStringValue = WizardOnboardingStyle.body(s)
        } else {
            subtitle.font = .systemFont(ofSize: 14)
            subtitle.textColor = NSColor(white: 0.72, alpha: 1)
            subtitle.stringValue = s
        }
        stack.setCustomSpacing(onboarding ? 1 : 6, after: title)
        stack.setCustomSpacing(onboarding ? 27.5 : NSStackView.useDefaultSpacing, after: subtitle)
        linkRow?.removeFromSuperview(); linkRow = nil
        if let line {
            // A line of text that ends in an underlined link (Robert: "It only sees what you share. How it works").
            let label = NSTextField(labelWithAttributedString: WizardOnboardingStyle.body(line.text))
            let link = WizardLinkButton(line.link.0, font: WizardOnboardingStyle.bodyFont, underlineOffset: 4.2,
                                        target: self, action: line.link.1)
            let row = NSStackView(views: [label, link])
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = NSAttributedString(string: " ", attributes: [.font: WizardOnboardingStyle.bodyFont]).size().width
            if let i = stack.arrangedSubviews.firstIndex(of: subtitle) { stack.insertArrangedSubview(row, at: i + 1) }
            stack.setCustomSpacing(0, after: subtitle)
            stack.setCustomSpacing(27.5, after: row)
            linkRow = row
        }
        progress.isHidden = !spinning
        if let p { progress.isIndeterminate = false; progress.doubleValue = p * 100 }
        else { progress.isIndeterminate = true; progress.startAnimation(nil) }
        placeWindowButtons()
        buttons.forEach { $0.removeFromSuperview() }
        buttons = actions.enumerated().map { i, a in
            let b: NSButton
            if onboarding {
                // Robert's primary button: 300×32 pt, lavender with dark ink.
                b = WizardPillButton(frame: .zero)
                b.title = a.0; b.target = self; b.action = a.1
                b.heightAnchor.constraint(equalToConstant: 32).isActive = true
            } else {
                b = NSButton(title: a.0, target: self, action: a.1)
                b.bezelStyle = .rounded
                b.controlSize = .large
            }
            if i == 0 { b.keyEquivalent = "\r" }
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
            stack.addArrangedSubview(b)
            return b
        }
        note.removeFromSuperview(); note.stringValue = ""
        footer?.removeFromSuperview(); footer = nil; footerButton = nil
        if let noteText, !noteText.isEmpty {
            note.stringValue = noteText
            note.font = .systemFont(ofSize: 12)
            note.textColor = NSColor(white: 0.55, alpha: 1)
            note.alignment = .center
            note.maximumNumberOfLines = 0
            note.lineBreakMode = .byWordWrapping
            note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(note)
            if let last = buttons.last { stack.setCustomSpacing(8, after: last) }
            note.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        if let footerSpec, onboarding {
            // Robert: one underlined lavender link under the button, no label and no bezel.
            let b = WizardLinkButton(footerSpec.action.0, font: WizardOnboardingStyle.linkFont, underlineOffset: 4.4,
                                     target: self, action: footerSpec.action.1)
            let f = NSStackView(views: footerSpec.text.isEmpty ? [b] : [NSTextField(wrappingLabelWithString: footerSpec.text), b])
            f.orientation = .vertical
            f.alignment = .centerX
            f.spacing = 6
            stack.addArrangedSubview(f)
            if let prev = stack.arrangedSubviews.dropLast().last { stack.setCustomSpacing(17.5, after: prev) }
            footer = f; footerButton = b
        } else if let footerSpec {
            let label = NSTextField(wrappingLabelWithString: footerSpec.text)
            label.font = .systemFont(ofSize: 12)
            label.textColor = NSColor(white: 0.55, alpha: 1)
            label.alignment = .center
            let b = NSButton(title: footerSpec.action.0, target: self, action: footerSpec.action.1)
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            let f = NSStackView(views: [label, b])
            f.orientation = .vertical
            f.alignment = .centerX
            f.spacing = 6
            stack.addArrangedSubview(f)
            if let prev = stack.arrangedSubviews.dropLast().last { stack.setCustomSpacing(40, after: prev) }
            footer = f; footerButton = b
        }
    }

    // The bar belongs to the native window, not onboarding's WK page. It
    // remains monitored after /api/finish redirects into Wizard UX; only
    // preparing/error/recovery states occupy visible layout space.
    private func clearLocalVoice() {
        voiceGeneration = UUID()
        voiceConnectionGeneration = UUID()
        voiceTimer?.invalidate(); voiceTimer = nil
        voiceTask?.cancel(); voiceTask = nil
        voiceRetryPending = false
        showLocalVoice(.hidden)
    }

    /// The one place the strip changes; what it shows is WizardLocalVoiceBar's rule.
    private func showLocalVoice(_ view: WizardLocalVoiceBar.View) {
        // Under setup the page's own status line shows local voice getting ready (try-wizard#376); the strip shows
        // there only when something failed (its Retry).
        var view = view
        if !view.showsRetry, showsLocalSetup || web.url?.scheme == WizardEarlySetup.scheme { view = .hidden }
        voiceBar.isHidden = !view.visible; voiceHeight.constant = CGFloat(view.height)
        voiceLabel.stringValue = view.text; voiceLabel.toolTip = view.text.isEmpty ? nil : view.text
        voiceRetry.isHidden = !view.showsRetry; voiceRetry.isEnabled = view.showsRetry
        voiceProgress.isHidden = !view.visible || view.showsRetry
        if let progress = view.progress {
            voiceProgress.stopAnimation(nil); voiceProgress.isIndeterminate = false; voiceProgress.doubleValue = progress
        } else {
            voiceProgress.isIndeterminate = true
            if view.visible && !view.showsRetry { voiceProgress.startAnimation(nil) } else { voiceProgress.stopAnimation(nil) }
        }
    }

    private func startLocalVoice() {
        clearLocalVoice()
        guard Store.active?.kind == .thisMac else { return }
        // Nothing shows until the guest says voice isn't ready yet: no placeholder row while it boots.
        pollLocalVoice()
        voiceTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.pollLocalVoice() }
    }

    private func voiceURL(_ path: String) -> URL {
        URL(string: path, relativeTo: qaVoiceOrigin ?? WizardShared.localSetupURL)!.absoluteURL
    }

    /// Isolated loopback protocol fixture; never boots, opens or alters a VM.
    func qaConnectLocalVoice(_ url: URL) {
        guard UserDefaults.standard.bool(forKey: "QAHooks"), url.host == "127.0.0.1" else { return }
        qaVoiceOrigin = url
        Store.backends = [Backend(kind: .thisMac, name: "QA local voice", url: url.absoluteString)]
        Store.activeIndex = 0; homeURL = url; load(url)
        startLocalVoice()
    }

    func qaSnapshotVoiceFooter(to path: String) {
        guard UserDefaults.standard.bool(forKey: "QAHooks"), !voiceBar.isHidden else { return }
        window?.contentView?.layoutSubtreeIfNeeded()
        if let rep = voiceBar.bitmapImageRepForCachingDisplay(in: voiceBar.bounds) {
            voiceBar.cacheDisplay(in: voiceBar.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }

    private func pollLocalVoice() {
        // Keep monitoring after readiness collapses the footer: a later failure
        // must expose recovery again without a reload.
        guard Store.active?.kind == .thisMac, voiceTask == nil, !voiceRetryPending else { return }
        let generation = voiceGeneration
        var request = URLRequest(url: voiceURL("/api/voice/status"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        voiceTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            let status = data.flatMap { (response as? HTTPURLResponse)?.statusCode == 200
                ? try? JSONDecoder().decode(LocalVoiceStatus.self, from: $0) : nil }
            DispatchQueue.main.async {
                guard let self, self.voiceGeneration == generation, Store.active?.kind == .thisMac else { return }
                self.voiceTask = nil
                // While WizardOS updates, local voice is down on purpose: no error bar for that.
                self.showLocalVoice(WizardLocalVoiceBar.view(status, osUpdating: WizardUpdater.osUpdating))
            }
        }
        voiceTask?.resume()
    }

    @objc private func retryLocalVoice() {
        guard Store.active?.kind == .thisMac, !voiceBar.isHidden, !voiceRetryPending else { return }
        // Fence a pre-retry GET response as well as responses from old backends.
        voiceTask?.cancel(); voiceTask = nil
        voiceGeneration = UUID()
        let generation = voiceGeneration
        voiceRetryPending = true; voiceRetry.isEnabled = false
        voiceLabel.stringValue = "Requesting local voice preparation…"
        var request = URLRequest(url: voiceURL("/api/voice/retry"), timeoutInterval: 8)
        request.httpMethod = "POST"
        voiceTask = URLSession.shared.dataTask(with: request) { [weak self] _, response, _ in
            let accepted = (response as? HTTPURLResponse)?.statusCode == 202
            DispatchQueue.main.async {
                guard let self, self.voiceGeneration == generation, Store.active?.kind == .thisMac else { return }
                self.voiceTask = nil; self.voiceRetryPending = false
                if accepted {
                    self.showLocalVoice(.init(visible: true, text: "Trying local voice again…"))
                } else {
                    self.showLocalVoice(.init(visible: true, text: "Could not ask local voice to try again", showsRetry: true))
                }
                // A queued systemd start is never labelled ready. Poll the sole
                // producer again on the timer, without manufacturing progress.
            }
        }
        voiceTask?.resume()
    }

    /// QA-only navigation without an origin override: exercises the production
    /// finite setup/shell origin set and shell API target without starting a VM.
    func qaConnectProductionLocal() {
        guard UserDefaults.standard.bool(forKey: "QAHooks") else { return }
        qaVoiceOrigin = nil
        Store.backends = [Backend(kind: .thisMac, name: "QA production local origins", url: WizardShared.localSetupURL.absoluteString)]
        Store.activeIndex = 0; homeURL = WizardShared.localSetupURL
        load(WizardShared.localSetupURL); startLocalVoice()
    }

    // MARK: Flow

    func begin() {
        clearLocalVoice()
        WizardEncryptionNotice.shared.check()   // another Wizard, drive or shared folder may have been chosen
        homeURL = nil; resolvedOrigins = []
        guard let backend = Store.active else { showChooser(); return }
        switch backend.kind {
        case .thisMac:
            // No folder screen on first run (Jan, 21 Dec 2026): ~/Wizard, as "Use This Folder" did; change it later
            // from the Wizard menu. setFilesFolder shows "Couldn't use that folder" if ~/Wizard can't be made.
            guard WizardShared.filesFolder != nil else {
                // An installed WizardOS without a saved folder (an older build's install) still asks, since changing
                // it restarts that WizardOS.
                if WizardShared.osInstalled { askFilesFolder() } else { useDefaultFilesFolder() }
                return
            }
            guard WizardShared.osInstalled else { installOnThisMac(); return }
            guard !WizardUpdater.shared.admitLegacyBootstrap() else { return }
            guard WizardUpdater.shared.admitFreshGuestUpdate() != .activating else { return }   // try-wizard#137
            guard !WizardUpdater.shared.admitBundledGuestUpdate() else { return }   // try-wizard#162
            connectLocal()
        case .remote:
            showOverlay("Connecting…", backend.name, spinning: true)
            if let url = URL(string: backend.url) { resolveHome(url) { [weak self] home in self?.homeURL = home; self?.load(home) } }
        }
    }

    // MARK: Wizard UX (wizard-ux) and the native bridge (wizard-os spec/NATIVE_BRIDGE.md)

    /// Where this window's Wizard lives right now: Wizard UX when the back end serves it, else the address as given.
    var homeURL: URL?
    func loadHome() {
        if let homeURL { load(homeURL); return }
        if let b = Store.active, let u = URL(string: b.url) { load(u) }
    }

    /// Wizard UX is served at /wizard-os-home/ on a Wizard's origin and picks its desktop shell inside this app.
    /// A root or legacy /wizard/ address is upgraded to it when the back end answers there; a deeper address stays as typed.
    /// `defaults write org.humanitylabs.wizard.mvp LegacyUX -bool true` keeps the old UX.
    func resolveHome(_ base: URL, done: @escaping (URL) -> Void) {
        let p = base.path.isEmpty ? "/" : base.path
        guard !UserDefaults.standard.bool(forKey: "LegacyUX"), p == "/" || p == "/wizard" || p.hasPrefix("/wizard/"),
              let scheme = base.scheme, let host = base.host else { done(base); return }
        var c = URLComponents(); c.scheme = scheme; c.host = host; c.port = base.port
        guard let origin = c.url, let entry = URL(string: "/wizard-os-home/", relativeTo: origin)?.absoluteURL,
              let probe = URL(string: "desktop.html", relativeTo: entry)?.absoluteURL else { done(base); return }
        var req = URLRequest(url: probe, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        req.httpMethod = "GET"
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200 && (data.map { String(decoding: $0.prefix(4096), as: UTF8.self) }?.contains("data-shell") ?? false)
            NSLog("Wizard: Wizard UX %@ at %@", ok ? "found" : "not found", entry.absoluteString)
            DispatchQueue.main.async { done(ok ? entry : base) }
        }.resume()
    }

    /// Native → page: dispatch a bridge event when the page is Wizard UX and handles it.
    /// Calls back nil when it isn't (legacy UX, onboarding, still loading) so callers can fall back.
    /// For wizard:orb it waits for the page's wizard:orb-state answer.
    func uxSend(_ event: String, _ detail: [String: Any], done: @escaping (String?) -> Void) {
        guard isTrustedDocument else { done(nil); return }
        let js = """
        const ux = window.wizardUX;
        if (!ux || !Array.isArray(ux.events) || !ux.events.includes(name)) return null;
        if (name !== 'wizard:orb') { window.dispatchEvent(new CustomEvent(name, { detail })); return 'sent'; }
        return await new Promise(res => {
          const t = setTimeout(() => res('pending'), 2000);
          window.addEventListener('wizard:orb-state', e => { clearTimeout(t); res((e.detail && e.detail.state) || 'none'); }, { once: true });
          window.dispatchEvent(new CustomEvent(name, { detail }));
        });
        """
        web.callAsyncJavaScript(js, arguments: ["name": event, "detail": detail], in: nil, in: .page) { r in
            switch r {
            case .success(let v): done(v as? String)
            case .failure(let e): NSLog("Wizard: bridge %@ failed: %@", event, e.localizedDescription); done(nil)
            }
        }
    }

    /// Native → page: the Mac app's update state (try-wizard#126), only to the trusted shell document on screen.
    func sendAppUpdate(_ status: [String: Any]) {
        guard isTrustedDocument else { return }
        web.callAsyncJavaScript("window.dispatchEvent(new CustomEvent(name, { detail })); return true;",
                                arguments: ["name": WizardAppUpdateStatus.event, "detail": status], in: nil, in: .page) { _ in }
    }

    /// Freeze admission in the trusted MAIN document in the same JavaScript
    /// turn that reads the voice state. Pending getUserMedia is already listen.
    func admitUpdateRestart(_ done: @escaping (Bool) -> Void) {
        guard isTrustedDocument, let captured = web.url else { done(false); return }
        let setup = Store.active?.kind == .thisMac && NativeOrigin(captured) == NativeOrigin(WizardShared.localSetupURL)
        let js = """
        (() => {
          const state = window.__wux?.voice ?? window.__wos?.voice;
          const shared = window.WizAppCapture?.getState?.();
          const knownIdle = state === 'idle' || (\(setup ? "true" : "false") && state == null);
          if (!knownIdle || shared?.active || shared?.recording || shared?.hold) return false;
          window.__wizardUpdateFrozen = true;
          return true;
        })()
        """
        web.evaluateJavaScript(js) { [weak self] value, error in
            guard let self, error == nil, self.isTrustedDocument, self.web.url == captured else { done(false); return }
            done(value as? Bool == true)
        }
    }
    func setUpdateFrozen(_ frozen: Bool) {
        guard isTrustedDocument else { return }
        web.evaluateJavaScript("window.__wizardUpdateFrozen = \(frozen ? "true" : "false")")
    }

    /// Is the page in the window Wizard UX (bridge ready)?
    func uxState(_ done: @escaping ([String: Any]?) -> Void) {
        web.evaluateJavaScript("window.wizardUX ? JSON.stringify(window.wizardUX) : ''") { r, _ in
            let s = (r as? String) ?? ""
            done(s.isEmpty ? nil : (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any])
        }
    }

    /// The first screen (Robert's onboarding, James-approved 27 Dec 2026; was Jan's of 21 Dec): what a Wizard is, with
    /// an inline "How it works" link, one lavender "Set up on this Mac" button, and connecting to an existing Wizard as
    /// an underlined link. The disk space and install details moved to the next screen, "Ready to install WizardOS".
    /// The files folder is ~/Wizard unless changed later from the Wizard menu (Change Wizard Files Folder…).
    static let welcomeTitle = WizardInstallReady.welcomeTitle
    /// `sizeNote` is kept for the chooser-preview QA hook; the sizes are on screen 02 now.
    func showChooser(sizeNote: String? = nil) {
        clearLocalVoice()
        showOverlay(Self.welcomeTitle,
                    WizardInstallReady.welcomeLine1,
                    spinning: false,
                    actions: [(WizardInstallReady.setUpButton, #selector(setUpOnThisMac))],
                    footer: ("", (WizardInstallReady.connectLink, #selector(chooseRemote))),
                    look: .onboarding,
                    line: (WizardInstallReady.welcomeLine2, (WizardInstallReady.howItWorks, #selector(openHowItWorks))))
    }

    @objc func openHowItWorks() {
        if let url = URL(string: WizardInstallReady.howItWorksURL) { NSWorkspace.shared.open(url) }
    }

    /// "Set up on this Mac": the install screen when WizardOS isn't on this Mac yet, else straight on as before.
    @objc func setUpOnThisMac() {
        if WizardShared.osInstalled { chooseThisMac() } else { showInstallReady() }
    }

    /// Screen 02 (Robert): the drive WizardOS installs to, the free space it needs and what it uses once installed,
    /// from the download feed (the numbers the installer checks), then Install, or Change location.
    func showInstallReady(feed: OSInstaller.Feed? = nil) {
        clearLocalVoice()
        if feed == nil { WizardEncryptionNotice.shared.check() }   // Change location may have picked another drive
        let drive = WizardInstallReady.driveName(of: WizardShared.supportDir) ?? "this Mac"
        showOverlay(WizardInstallReady.title,
                    WizardInstallReady.text(drive: drive, installBytes: feed?.totalInstallBytes,
                                            downloadBytes: feed.map(OSInstaller.archiveBytes)),
                    spinning: false,
                    actions: [(WizardInstallReady.installButton, #selector(chooseThisMac))],
                    footer: ("", (WizardInstallReady.changeLocation, #selector(changeInstallLocation))),
                    look: .onboarding)
        if feed == nil {
            installer.fetchFeed { [weak self] f in
                guard let self, let f, self.title.stringValue == WizardInstallReady.title, !self.overlay.isHidden else { return }
                self.showInstallReady(feed: f)
            }
        }
    }

    /// Change location: WizardOS (its disk and downloads) goes in a "Wizard MVP" folder where the owner picks, e.g. on
    /// another drive. It is the app's DataHome, which the Host is started with (--wizard-data-home); only before the
    /// first install, so nothing already installed moves.
    @objc func changeInstallLocation() {
        guard !WizardShared.osInstalled else { chooseThisMac(); return }
        let panel = NSOpenPanel()
        panel.message = "Choose where to install WizardOS"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.directoryURL = WizardShared.supportDir.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let standard = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(WizardInstallReady.folderName, isDirectory: true)
        let home = url.lastPathComponent == WizardInstallReady.folderName ? url : url.appendingPathComponent(WizardInstallReady.folderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        } catch {
            showOverlay("Couldn't use that location", error.localizedDescription, spinning: false,
                        actions: [(WizardInstallReady.changeLocation, #selector(changeInstallLocation)), ("Back", #selector(backToInstallReady))])
            return
        }
        if home.standardizedFileURL.path == standard.standardizedFileURL.path {
            UserDefaults.standard.removeObject(forKey: "DataHome")
        } else {
            UserDefaults.standard.set(home.path, forKey: "DataHome")
        }
        showInstallReady()
    }
    @objc func backToInstallReady() { showInstallReady() }

    @objc func chooseThisMac() {
        var list = Store.backends.filter { $0.kind != .thisMac }
        list.insert(Backend(kind: .thisMac, name: "This Mac", url: WizardShared.localSetupURL.absoluteString), at: 0)
        Store.backends = list; Store.activeIndex = 0
        begin()
    }

    @objc func chooseRemote() {
        let alert = NSAlert()
        alert.messageText = "Connect to a Wizard on another computer"
        alert.informativeText = "Paste the address of that computer's Wizard (for example https://wizard.your-tailnet.ts.net or http://192.168.1.20:8923)."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "https://…"
        alert.accessoryView = field
        alert.addButton(withTitle: "Connect"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), let host = url.host, ["http", "https"].contains(url.scheme ?? "") else {
            showOverlay("That address doesn't look right", text, spinning: false,
                        actions: [("Try again", #selector(chooseRemote)), ("Back", #selector(backToChooser))]); return
        }
        var list = Store.backends.filter { $0.url != url.absoluteString }
        list.append(Backend(kind: .remote, name: host, url: url.absoluteString))
        Store.backends = list; Store.activeIndex = list.count - 1
        (NSApp.delegate as? AppDelegate)?.rebuildWizardMenu()
        begin()
    }

    /// First run on this Mac: where the Wizard keeps its files. The folder is shared into WizardOS (virtio-fs) as the
    /// apps' user-files folder; app databases stay on the WizardOS disk.
    func askFilesFolder(sizeNote: String? = nil) {
        let home = WizardShared.defaultFilesFolder
        let title = "Choose your shared folder"
        showOverlay(title,
                    "Documents, images, audio, videos and transcripts you or your Wizard save.\n\n"
                    + "Folder: \((home.path as NSString).abbreviatingWithTildeInPath)" + (sizeNote.map { "\n" + $0 } ?? ""),
                    spinning: false,
                    actions: [("Use This Folder", #selector(useDefaultFilesFolder)),
                              ("Choose Folder…", #selector(chooseFilesFolder)),
                              ("Back", #selector(backFromFilesFolder))])
        // Say how much space WizardOS will take before anything downloads (only on this Mac's first install).
        if sizeNote == nil && !WizardShared.osInstalled {
            installer.fetchSizeNote { [weak self] note in
                guard let self, let note, self.title.stringValue == title, !self.overlay.isHidden else { return }
                self.askFilesFolder(sizeNote: note)
            }
        }
    }

    @objc func useDefaultFilesFolder() { setFilesFolder(WizardShared.defaultFilesFolder) }

    @objc func chooseFilesFolder() {
        let panel = NSOpenPanel()
        panel.message = "Choose the folder for your Wizard's files"
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setFilesFolder(url)
    }

    func setFilesFolder(_ url: URL) {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try WizardShared.setFilesFolder(url)
        } catch {
            showOverlay("Couldn't use that folder", error.localizedDescription, spinning: false,
                        actions: [("Choose Folder…", #selector(chooseFilesFolder)), ("Back", #selector(backToChooser))])
            return
        }
        // A running WizardOS picks the share up on its next start.
        if WizardShared.osInstalled { HostControl.send("restart") }
        begin()
    }

    @objc func backToChooser() { showChooser() }
    /// The folder screen is reached from the Wizard menu now: Back returns to the Wizard, or to the welcome screen.
    @objc func backFromFilesFolder() { if Store.active == nil { showChooser() } else { begin() } }
    @objc func retryInstall() { installOnThisMac() }
    @objc func retry() { WizardUpdater.shared.retryHostHandover(); begin() }
    @objc func quitWizard() { NSApp.terminate(nil) }

    // MARK: Start errors the owner can fix

    /// This attempt's Host start error, from host-status.json (stale errors from an earlier start are ignored).
    static func hostStartError(since start: Date) -> String? {
        let status = WizardUpdate.json(WizardShared.statusFile)
        guard status["state"] as? String == "error", (status["updatedAt"] as? Double ?? 0) >= start.timeIntervalSince1970 else { return nil }
        return status["error"] as? String
    }
    /// Virtualization reports a shared folder it may not open (the owner clicked Don't Allow on the macOS folder
    /// prompt) as an invalid directory-sharing configuration. macOS never asks twice, so Try Again alone can't help.
    static func isFolderBlocked(_ error: String) -> Bool { error.localizedCaseInsensitiveContains("directory sharing") }
    func showFolderBlocked() {
        let folder = WizardShared.activeSharedFolder ?? WizardShared.defaultFilesFolder
        let path = (folder.path as NSString).abbreviatingWithTildeInPath
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].standardizedFileURL.path
        let item = folder.standardizedFileURL.path.hasPrefix(documents + "/") ? "Documents Folder" : "this folder"
        showOverlay("Wizard can't use your shared folder",
                    "macOS didn't allow Wizard to open \(path), so Wizard's computer can't start. macOS won't ask again: "
                    + "open System Settings → Privacy & Security → Files & Folders, turn on \(item) under \(WizardOSName.text), "
                    + "then click Try Again. Or choose a different folder for your Wizard's files.",
                    spinning: false,
                    actions: [("Try Again", #selector(retry)), ("Open Privacy Settings", #selector(openFilesPrivacy)),
                              ("Choose Folder…", #selector(chooseFilesFolder)), ("Quit Wizard", #selector(quitWizard))])
    }
    @objc func openFilesPrivacy() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }


    // MARK: One bar for the whole first install (try-wizard#328)

    /// From Install (or a picked file) until the first setup page: download, unpack, check, first upgrade and start
    /// all fill the same bar under one title, with the time left. Before, each step drew its own bar from 0 or a bare
    /// spinner, so after "Downloading 100 %" the person waited again with no idea how long.
    private(set) var firstInstall: WizardFirstInstall?
    private var firstInstallTimer: Timer?
    private var firstInstallLine = ""
    static let firstInstallTitle = "Setting up Wizard on this Mac"

    func beginFirstInstall() {
        endFirstInstall(reachedSetup: false)
        let p = WizardFirstInstall()
        firstInstall = p; installer.progress = p
    }

    /// Shows the bar; `line` says what happens now (kept until the next one). The time left updates every second.
    func showFirstInstall(_ line: String? = nil) {
        guard let p = firstInstall else { return }
        if let line { firstInstallLine = line }
        // With the setup page up (try-wizard#341) the bar is its slim install line, not a screen over it.
        if earlySetup != nil { overlay.isHidden = true; pushEarlyInstall() }
        // Only the bar, no minutes (Miguel, 8 Dec): the estimate leaned on fixed upgrade/start times and said 7 min for a
        // 2 min install. The bar itself never moves back.
        else { showOverlay(Self.firstInstallTitle, firstInstallLine, progress: p.fraction()) }
        if firstInstallTimer == nil {
            firstInstallTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tickFirstInstall() }
        }
    }

    private func tickFirstInstall() {
        if earlySetup != nil, overlay.isHidden { pushEarlyInstall(); return }
        // Only while the bar is what the window shows: an error or another screen stays as it is.
        guard let p = firstInstall, !overlay.isHidden, title.stringValue == Self.firstInstallTitle, !progress.isHidden else { return }
        subtitle.stringValue = firstInstallLine
        progress.isIndeterminate = false; progress.doubleValue = p.fraction() * 100
    }

    /// The setup page is up (reachedSetup) or the install stopped. A finished install logs how long each stage took,
    /// so the wait can be measured on real Macs (logs/first-install.json).
    func endFirstInstall(reachedSetup: Bool) {
        firstInstallTimer?.invalidate(); firstInstallTimer = nil
        earlySetupFetch = nil
        guard let p = firstInstall else { return }
        firstInstall = nil; installer.progress = nil; firstInstallLine = ""
        guard reachedSetup else { return }
        // try-wizard#390: download, unpack, check, upgrade (or "skipped") and first start, measured on this Mac.
        let took = p.stageLog()
        NSLog("Wizard: first install reached setup in %d s (%@)", took["total"] as? Int ?? 0,
              took.sorted { $0.key < $1.key }.map { $0.value is Int ? "\($0.key) \($0.value) s" : "\($0.key) \($0.value)" }.joined(separator: ", "))
        let record: [String: Any] = ["seconds": took, "archiveBytes": p.archiveBytes, "version": installer.feedVersion ?? "",
                                     "finishedAt": ISO8601DateFormatter().string(from: Date())]
        if let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: WizardShared.logsDir, withIntermediateDirectories: true)
            try? data.write(to: WizardShared.logsDir.appendingPathComponent("first-install.json"))
        }
    }

    // MARK: Name and brain while WizardOS installs (try-wizard#341)

    /// The answers given on WizardOS's setup page while WizardOS installs, until WizardOS's own setup has them.
    var earlySetup: WizardEarlySetup? {
        get { WizardSetupSchemeHandler.shared.session }
        set { WizardSetupSchemeHandler.shared.session = newValue }
    }
    var showingEarlySetup: Bool { web.url?.scheme == WizardEarlySetup.scheme }
    /// The install whose setup page is being fetched; cleared once WizardOS's setup opens or the install stops, so a
    /// page that arrives late never covers them.
    private var earlySetupFetch: UUID?

    /// Shows Name your Wizard and Connect brain as soon as WizardOS's setup page is here (fetched at the commit the
    /// current WizardOS release pins; the bar shows meanwhile). Answers already given are kept (a retried download shows
    /// them again). Offline, the bar stays as before.
    func beginEarlySetup() {
        guard Store.active?.kind == .thisMac else { return }
        if earlySetup != nil { if !showingEarlySetup { load(WizardEarlySetup.home) }; return }
        let fetch = UUID()
        earlySetupFetch = fetch
        WizardEarlySetup.forThisInstall { [weak self] early in
            guard let self, let early, self.earlySetupFetch == fetch, self.earlySetup == nil, self.firstInstall != nil,
                  Store.active?.kind == .thisMac else { return }
            self.earlySetupFetch = nil
            // Only over the install bar: an error or another screen stays as it is.
            guard self.overlay.isHidden || self.title.stringValue == Self.firstInstallTitle else { return }
            self.earlySetup = early
            self.load(WizardEarlySetup.home)
            self.showFirstInstall()
        }
    }

    /// The install bar, as the page's slim line.
    func pushEarlyInstall() {
        guard let early = earlySetup else { return }
        if let p = firstInstall {
            // One bar across download, unpack, update and start; the page puts what happens now and the time left
            // (from the bar's own pace) on the one line under it (try-wizard#376).
            let held = Self.holdForTesterUpdate()
            if !held { p.heldSeconds = 0 }   // the update is over (WizardOS restarts): only the start stage is left
            early.install = (p.fraction(), held ? Self.firstSetupUpdateLine(p) : Self.stageWords(p.stage))
        }
        guard showingEarlySetup else { return }
        let line = early.applying ?? early.install.line
        let text = (try? JSONSerialization.data(withJSONObject: line, options: .fragmentsAllowed)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        web.evaluateJavaScript("window.wizardInstall && window.wizardInstall(\(early.install.fraction), \(text))")
    }

    /// What the line under the bar says for each stage of a first install.
    static func stageWords(_ stage: WizardFirstInstall.Stage) -> String {
        switch stage {
        case .download: return "Downloading \(WizardOSName.text)"
        case .unpack: return "Unpacking \(WizardOSName.text)"
        case .check: return "Checking \(WizardOSName.text)"
        case .upgrade: return "Updating \(WizardOSName.text)"
        case .start: return "Starting \(WizardOSName.text)"
        }
    }

    /// WizardOS is up: its setup gets the answers, then the window opens it (it goes on to waking the Wizard).
    /// While the owner is still answering on the page the app carries, the hand-over waits for the brain, so setup
    /// never asks again and a Claude sign-in in progress is not lost (try-wizard#341).
    func openSetupAfterInstall() {
        if let early = earlySetup, showingEarlySetup, !early.answered {
            NSLog("Wizard: WizardOS is ready; waiting for the owner to finish Name and Connect brain")
            early.applying = "\(WizardOSName.text) is ready"
            pushEarlyInstall()
            early.onAnswered = { [weak self, weak early] in
                guard let self, let early, self.earlySetup === early else { return }
                early.onAnswered = nil
                DispatchQueue.main.async { self.openSetupAfterInstall() }
            }
            return
        }
        earlySetupFetch = nil
        earlySetup?.onAnswered = nil
        earlySetup?.applying = "Starting \(WizardOSName.text)"
        pushEarlyInstall()
        // WizardOS's own setup page first (try-wizard#376): the guest switches from an older disk's copy (with the old
        // phone step) to WizardOS's once it is installed; the answers and the window wait for that, at most 2 minutes.
        waitForWizardOSSetupPage(until: Date().addingTimeInterval(120)) { [weak self] in
            guard let self else { return }
            guard let early = self.earlySetup, early.hasAnswers else {
                self.earlySetup = nil
                self.load(WizardPrivateFirstSetup.setupURL)
                self.watchSetupCopy()
                return
            }
            early.handOver(to: WizardPrivateFirstSetup.setupURL) { [weak self] target in
                guard let self else { return }
                if self.earlySetup === early { self.earlySetup = nil }
                self.load(target)
                self.watchSetupCopy()
            }
        }
    }

    /// Which setup page the guest serves: "wizardos:<commit>" for WizardOS's copy, "disk" for an older disk's own copy
    /// (no /api/version there), nil when nothing answers.
    static func setupCopy(_ done: @escaping (String?) -> Void) {
        guard let url = URL(string: "/api/version", relativeTo: WizardPrivateFirstSetup.setupURL)?.absoluteURL else { done(nil); return }
        URLSession.shared.dataTask(with: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)) { data, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
            let copy: String? = status == 200 && json["from"] as? String == "wizardos" ? "wizardos:\(json["commit"] as? String ?? "")"
                : status == 0 ? nil : "disk"
            DispatchQueue.main.async { done(copy) }
        }.resume()
    }

    private func waitForWizardOSSetupPage(until deadline: Date, _ go: @escaping () -> Void) {
        Self.setupCopy { [weak self] copy in
            guard let self else { return }
            if copy?.hasPrefix("wizardos:") == true || Date() > deadline {
                NSLog("Wizard: setup page served by %@", copy ?? "nothing yet")
                go(); return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.waitForWizardOSSetupPage(until: deadline, go) }
        }
    }

    /// While this Mac's setup shows, a switch of the guest to another setup copy (WizardOS's, after an older disk's)
    /// reloads the window, so the page and its server are always the same copy (try-wizard#376).
    private var setupCopyTimer: Timer?
    private var setupCopySeen: String?
    func watchSetupCopy() {
        setupCopyTimer?.invalidate(); setupCopySeen = nil
        setupCopyTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard self.showsLocalSetup else { timer.invalidate(); self.setupCopyTimer = nil; return }
            Self.setupCopy { [weak self] copy in
                guard let self, let copy, self.showsLocalSetup else { return }
                if let seen = self.setupCopySeen, seen != copy, copy.hasPrefix("wizardos:"), let url = self.web.url {
                    NSLog("Wizard: the setup page is now %@ (was %@); reloading it", copy, seen)
                    self.load(url)
                }
                self.setupCopySeen = copy
            }
        }
    }

    func installOnThisMac() {
        beginFirstInstall()
        beginEarlySetup()
        showFirstInstall("Downloading \(WizardOSName.text). This happens once.")
        // try-wizard#390: on a Mac with no Wizard disk yet the downloaded disk is the one that boots, so the feed's
        // guestCode predicts whether the upgrade runs and the bar budgets it only then. A reinstall may keep its disk:
        // no prediction. admitFreshGuestUpdate's answer after the unpack has the last word for the bar and the log.
        installer.onFeed = { [weak self] feed in
            guard let self, !self.installer.hadDiskBefore else { return }
            self.firstInstall?.skipUpgrade(WizardUpdater.feedPredictsSkip(feed))
        }
        installer.onProgress = { [weak self] msg, _ in
            guard let self else { return }
            if self.firstInstall != nil { self.showFirstInstall(msg) }
            else { self.showOverlay(Self.firstInstallTitle, msg, progress: nil) }
        }
        installer.onDone = { [weak self] err in
            guard let self else { return }
            if err != nil { self.endFirstInstall(reachedSetup: false) }
            if let err {
                // Always say why (try-wizard#177: a failed download used to land on a bare "Get WizardOS" screen).
                NSLog("Wizard: WizardOS install failed: %@", err.localizedDescription)
                if err.localizedDescription.contains("free space") {
                    self.showOverlay("Not enough space for \(WizardOSName.text)", err.localizedDescription, spinning: false,
                                     actions: [("Try Again", #selector(self.retryInstall)), ("Back", #selector(self.backToChooser))])
                    return
                }
                self.showGetOS(note: err.localizedDescription)
            } else {
                // A fresh disk may predate this app's guest code: apply the bundled update before its first boot (try-wizard#137).
                WizardUpdater.markFreshInstall(unpackedDisk: self.installer.unpackedDisk)
                Self.markTesterFirstSetupUpdate()
                if self.installer.installedNewDisk {
                    WizardZoom.resetForFreshInstall(self.web)
                    self.publishTitleBarInset()
                }
                // try-wizard#390: one decision, from the disk that boots, drives the update, the bar and the log.
                let upgradeAt = Date()
                switch WizardUpdater.shared.admitFreshGuestUpdate() {
                case .activating:
                    self.firstInstall?.skipUpgrade(false)
                    self.firstInstall?.enter(.upgrade, now: upgradeAt)
                    return
                case .skipped: self.firstInstall?.skipUpgrade()
                case .notRun: self.firstInstall?.skipUpgrade(note: "not run")
                }
                self.firstInstall?.enter(.start)
                HostControl.send("start")
                self.connectLocal()
            }
        }
        installer.install()
    }

    /// When the automatic download fails: say why, offer to try again, or let the person download the archive in
    /// their browser and choose it here. The file named is the one the feed offers (the one this app accepts).
    func showGetOS(note: String? = nil) {
        let file = installer.feedVersion.map { "wizard-os-\($0).tar.xz" } ?? "wizard-os-….tar.xz"
        showOverlay("Get \(WizardOSName.text)",
                    (note.map { $0 + "\n\n" } ?? "") + "Try again, or download \(file) in your browser (every part, if it comes in parts) and choose it here.",
                    spinning: false,
                    actions: [("Try Again", #selector(retryInstall)),
                              ("Download \(WizardOSName.text)", #selector(openReleasePage)),
                              ("Choose Downloaded File…", #selector(chooseOSFile)),
                              ("Back", #selector(backToChooser))])
    }

    /// Opens the archive named by the feed in the browser (every part, if it comes in parts); the downloads page
    /// if the feed itself can't be read.
    @objc func openReleasePage() {
        var req = URLRequest(url: Store.osFeedURL); req.timeoutInterval = 8
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let f = data.flatMap { (resp as? HTTPURLResponse)?.statusCode == 200 ? try? JSONDecoder().decode(OSInstaller.Feed.self, from: $0) : nil }
            let names = f.map { $0.parts?.map(\.url) ?? ($0.url.map { [$0] } ?? []) } ?? []
            let urls = names.compactMap { URL(string: $0, relativeTo: Store.osFeedURL)?.absoluteURL }
            DispatchQueue.main.async {
                if urls.isEmpty { NSWorkspace.shared.open(Store.downloadsPage) }
                else { urls.forEach { NSWorkspace.shared.open($0) } }
            }
        }.resume()
    }

    @objc func chooseOSFile() {
        let panel = NSOpenPanel()
        panel.message = "Choose the wizard-os-….tar.xz file you downloaded (select every part if it came in parts)"
        panel.allowedContentTypes = []; panel.allowsOtherFileTypes = true; panel.allowsMultipleSelection = true
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.begin { [weak self] response in
            guard let self, response == .OK, !panel.urls.isEmpty else { return }
            if UserDefaults.standard.bool(forKey: "QAHooks") {
                try? panel.urls.map(\.path).joined(separator: "\n").write(toFile: "/tmp/wizard-mvp-qa-picker.txt", atomically: true, encoding: .utf8)
            }
            self.beginFirstInstall()
            self.beginEarlySetup()
            self.showFirstInstall("Checking \(panel.urls.count == 1 ? panel.urls[0].lastPathComponent : "\(panel.urls.count) files")…")
            self.installer.install(from: panel.urls)
        }
    }

    func connectLocal() {
        startLocalVoice()
        let generation = voiceConnectionGeneration
        let started = Date()
        // Right after an app update the updater brings up the new Host (and replaces an old one still running,
        // try-wizard#127); launching or starting from here as well would race it.
        if !WizardUpdater.shared.handoverActive {
            HostControl.ensureRunning()
            HostControl.send("start")
        }
        var shown = false
        var failed = false
        HostControl.waitForLocalWizard(timeout: 120, tick: { [weak self] elapsed in
            guard let self, !failed, Store.active?.kind == .thisMac, self.voiceConnectionGeneration == generation else { return }
            if let error = Self.hostStartError(since: started) {
                failed = true
                self.endFirstInstall(reachedSetup: false)
                if Self.isFolderBlocked(error) { self.showFolderBlocked(); return }
                if WizardLoopback.isTaken(error) {
                    // Another macOS user's Wizard holds this Mac's Wizard ports: never show theirs (try-wizard#234).
                    self.showOverlay("\(WizardOSName.text) is open for another user", error, spinning: false,
                                     actions: [("Try Again", #selector(self.retry)), ("Quit Wizard", #selector(self.quitWizard))])
                    return
                }
                self.showOverlay("\(WizardOSName.text) didn't start", error, spinning: false,
                                 actions: [("Try again", #selector(self.retry)), ("Back", #selector(self.backToChooser))])
                return
            }
            if elapsed > 0.6 && !shown {
                shown = true
                let line = "Starting \(WizardOSName.text). If macOS asks about a folder, click Allow."
                if let p = self.firstInstall { p.enter(.start); self.showFirstInstall(line) }
                else { self.showOverlay("Waking up your Wizard…", line) }
            }
        }, done: { [weak self] ok in
            guard let self, !failed, Store.active?.kind == .thisMac, self.voiceConnectionGeneration == generation else { return }
            if ok {
                NSLog("Wizard: local back end ready after %.2fs", Date().timeIntervalSince(started))
                // try-wizard#453: on a Mac with no battery, offer Run 24/7 once (switch RunAlwaysOn only).
                if WizardShared.alwaysOnOn {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        MainActor.assumeIsolated { WizardAlwaysOnSettings.shared.offerOnce(window: self?.window) }
                    }
                }
                if Self.holdForTesterUpdate() {
                    // A tester install: the Host installs the newest For testers WizardOS first, so the setup the
                    // phone joins is that one. Same bar; WizardOS restarts once, then this waits for it again.
                    if let p = self.firstInstall { p.enter(.start); self.showFirstInstall("Getting the newest \(WizardOSName.text) for testers…") }
                    self.waitForTesterUpdate(generation)
                    return
                }
                self.openSetupAfterInstall()
            } else {
                self.endFirstInstall(reachedSetup: false)
                self.showOverlay("\(WizardOSName.text) didn't start", "Open the Wizard menu-bar icon → Show Logs, or try again.", spinning: false,
                                 actions: [("Try again", #selector(self.retry)), ("Back", #selector(self.backToChooser))])
            }
        })
    }

    /// Every fresh install (Miguel, 8 Dec 2026; was mac.sh beta only): ask the Host (OSUpdates.firstSetupUpdateOnce) to put
    /// the newest WizardOS of the guest's channel on before first setup, so the phone joins the current shared setup.
    static var testerFirstSetupURL: URL { WizardShared.supportDir.appendingPathComponent("os-updates/first-setup-update.json") }
    static func markTesterFirstSetupUpdate() {
        try? FileManager.default.createDirectory(at: testerFirstSetupURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        var f: [String: Any] = ["state": "wanted", "at": Date().timeIntervalSince1970]
        // The release whose setup page this install showed: setup never ends on an older one (the Host takes the
        // channel's newer release when there is one, wizard-os#1746).
        if let shown = WizardSetupPageSource.shownRelease(WizardEarlySetup.pageCache) { f["release"] = shown }
        if let d = try? JSONSerialization.data(withJSONObject: f) { try? d.write(to: testerFirstSetupURL, options: .atomic) }
    }
    /// Setup waits while the Host's first-setup update is wanted or running, at most 40 minutes (never stuck).
    static func holdForTesterUpdate() -> Bool {
        let f = WizardUpdate.json(testerFirstSetupURL)
        guard let s = f["state"] as? String, s == "wanted" || s == "running" || s == "page", let at = f["at"] as? Double else { return false }
        return Date().timeIntervalSince1970 - at < 40 * 60
    }
    private func waitForTesterUpdate(_ generation: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, Store.active?.kind == .thisMac, self.voiceConnectionGeneration == generation else { return }
            if let p = self.firstInstall { self.firstInstallLine = Self.firstSetupUpdateLine(p) }   // the overlay's line; the page gets it below
            self.pushEarlyInstall()
            if Self.holdForTesterUpdate() { self.waitForTesterUpdate(generation) } else { self.connectLocal() }
        }
    }

    /// The line while the Host's first-setup update holds setup, with an honest time left (Miguel, 8 Dec 2026: a fresh
    /// Mac sat on "Updating WizardOS" for 10+ minutes with no estimate). The Host's journal (os-updates/journal.json)
    /// says which phase the update is in; WizardFirstInstall.osUpdateLeft turns that into seconds by its phases and the
    /// bar counts them (heldSeconds), so the setup page's own estimate (from the bar's pace) comes out right too.
    static var osUpdateJournalURL: URL { WizardShared.supportDir.appendingPathComponent("os-updates/journal.json") }
    static func firstSetupUpdateLine(_ p: WizardFirstInstall, journal: [String: Any]? = nil, now: Date = Date()) -> String {
        let name = WizardOSName.text
        let state = WizardUpdate.json(testerFirstSetupURL)["state"] as? String
        if state == "page" { p.heldSeconds = 0; return "Starting \(name)" }
        guard let left = WizardFirstInstall.osUpdateLeft(journal: journal ?? WizardUpdate.json(osUpdateJournalURL), now: now) else {
            p.heldSeconds = 0
            return "Checking for a \(name) update"
        }
        p.heldSeconds = left
        let words = WizardFirstInstall.timeLeft(left)
        return "Updating \(name) · \(words.prefix(1).lowercased())\(words.dropFirst())"
    }

    func load(_ url: URL) {
        dragView.regions = WizardDragRegions.Regions()
        loadedAt = nil
        web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
    }

    // MARK: WKNavigationDelegate

    var onNavigate: () -> Void = {}
    /// The front door's "Start chatting" URL, while the window loads it itself (FrontDoorHandoff).
    var nativeHandoff: URL?
    /// Origins already checked for Wizard UX this session (so a legacy-only back end isn't probed on every load).
    var resolvedOrigins: Set<String> = []

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        dragView.regions = WizardDragRegions.Regions()
    }

    /// Bumped when a new main-frame document commits; NativeBridge binds every reply to the generation it was asked in.
    private(set) var documentGeneration: UInt64 = 0
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard webView === web else { return }
        documentGeneration &+= 1
        WizardUpdater.shared.view.pageLoadStarted()   // a new document gets the update card unless it claims the notice too
        WizardNowPlayingCenter.shared.reset()
        if !isTrustedDocument { windowButtons.forget(); placeWindowButtons() }
        // Setup keeps its window size; the Wizard it finishes on opens filling the screen, once (WizardWindowFill).
        let onSetup = web.url?.scheme == WizardEarlySetup.scheme || showsLocalSetup
        if committedSetup, !onSetup, isTrustedDocument, let window { WizardWindowFill.afterSetup(window) }
        committedSetup = onSetup
    }
    /// The last committed page was setup (the page this app carries, or this Mac's setup front door).
    private var committedSetup = false

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        nativeHandoff = nil
        if isTrustedDocument { webView.evaluateJavaScript("window.dispatchEvent(new Event('resize'))") }
        publishTitleBarInset()
        // Landed on the legacy UX root (e.g. local onboarding redirects to /wizard/): switch to Wizard UX once if served.
        if isTrustedDocument, homeURL == nil, let u = webView.url, u.path == "/wizard" || u.path == "/wizard/", let h = u.host {
            let key = "\(u.scheme ?? "")://\(h):\(u.port ?? 0)"
            if !resolvedOrigins.contains(key) {
                resolvedOrigins.insert(key)
                resolveHome(u) { [weak self] home in
                    guard let self, home != u else { return }
                    self.homeURL = home; self.load(home)
                }
            }
        }
        onNavigate()
        loadedAt = Date()
        localRetries = 0
        overlay.isHidden = true
        if firstInstall?.stage == .start, Store.active?.kind == .thisMac, !showingEarlySetup { endFirstInstall(reachedSetup: true) }   // try-wizard#328
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { loadFailed(error) }

    private var localRetries = 0

    private func loadFailed(_ error: Error) {
        let failure = error as NSError
        // Cancelling the page's own hand-off (FrontDoorHandoff) is not a failure: the window loads it next.
        if nativeHandoff != nil, failure.domain == "WebKitErrorDomain", failure.code == 102 { return }
        nativeHandoff = nil
        if failure.code == NSURLErrorCancelled { return }
        // WizardOS on this Mac may still be bringing a service up: retry quietly before showing an error.
        if Store.active?.kind == .thisMac, localRetries < 12 {
            localRetries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                // This user's Host lost the Wizard ports to another macOS user's Wizard (try-wizard#234): never reload
                // what answers there, go through the normal start (it says so) instead.
                if case .taken = WizardShared.loopbackAccess { self?.connectLocal() } else { self?.load(WizardPrivateFirstSetup.setupURL) }
            }
            return
        }
        localRetries = 0
        let name = Store.active?.name ?? "Wizard"
        showOverlay("Can't reach \(name)", error.localizedDescription, spinning: false,
                    actions: [("Try again", #selector(retry)), ("Choose another Wizard", #selector(backToChooser))])
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // A Save/⤓ tap (<a download>, including blob: files) must land in ~/Downloads, not vanish.
        if action.shouldPerformDownload { decisionHandler(.download); return }
        guard let url = action.request.url else { decisionHandler(.allow); return }
        // Onboarding's hand-off to Wizard is loaded by the window, not the page (FrontDoorHandoff).
        if nativeHandoff == url {
            // The window's own load of the hand-off: WebKit sends it as a direct load.
        } else if Store.active?.kind == .thisMac,
                  FrontDoorHandoff.needsNativeLoad(from: webView.url, to: url, method: action.request.httpMethod,
                                                   mainFrame: action.targetFrame?.isMainFrame == true,
                                                   setup: WizardShared.localSetupURL,
                                                   ux: URL(string: "http://127.0.0.1:\(WizardShared.uxPort)/")!) {
            nativeHandoff = url
            decisionHandler(.cancel)
            DispatchQueue.main.async { [weak self] in self?.load(url) }
            return
        }
        // App-origin iframe navigation is not native authority. Preserve Files /
        // installed-app links in their managed frame without whitelisting the
        // same origin for script controls or silent device permission.
        let managedAppLink = action.targetFrame?.isMainFrame == false && Store.active?.kind == .thisMac && NativeOrigin(url)?.isInstalledApp == true
        if action.targetFrame == nil || (action.navigationType == .linkActivated && !isWizardOrigin(url) && !managedAppLink) {
            if ["http", "https", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }

    // MARK: Downloads

    /// Responses the page can't show, or that the server marks as an attachment, download too.
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        if !response.canShowMIMEType || disposition.lowercased().hasPrefix("attachment") {
            decisionHandler(.download); return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
        downloadSources[ObjectIdentifier(download)] = .frame(navigationAction.sourceFrame)
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
        // A response download names no frame before macOS 15.2, only whether it is the main frame's.
        if navigationResponse.isForMainFrame { downloadSources[ObjectIdentifier(download)] = .mainFrameResponse }
    }
    /// Who started a download. macOS 15.2+ asks WebKit (`originatingFrame`); macOS 14 to 15.1 has no such
    /// property, so the frame is recorded when the navigation becomes a download. Unknown = refused.
    private enum DownloadSource { case frame(WKFrameInfo), mainFrameResponse }
    private var downloadSources: [ObjectIdentifier: DownloadSource] = [:]
    private func downloadSource(_ download: WKDownload) -> DownloadSource? {
        let recorded = downloadSources.removeValue(forKey: ObjectIdentifier(download))
        if #available(macOS 15.2, *) { return .frame(download.originatingFrame) }
        return recorded
    }
    private func downloadAllowed(from source: DownloadSource) -> Bool {
        switch source {
        case .frame(let frame):
            return allowsNative(frame) ||
                (isTrustedDocument && Store.active?.kind == .thisMac &&
                 NativeOrigin(frame.securityOrigin)?.isInstalledApp == true)
        case .mainFrameResponse:
            // The trusted shell's own main frame navigated to a file (same rule as allowsNative, without a frame).
            guard isTrustedDocument, let actual = web.url.flatMap(NativeOrigin.init) else { return false }
            return !actual.isInstalledApp && selectedControlOrigins.contains(actual)
        }
    }
    private var downloadTargets = DownloadDestinations()
    // Keep the actual object alive for exactly the admitted reservation lifetime;
    // an ObjectIdentifier alone does not prevent address reuse.
    private var activeDownloads: [ObjectIdentifier: WKDownload] = [:]
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        // Only the trusted shell (or an installed app frame under the local shell) may save files.
        // Installed-app download scope does not grant those frames script or microphone powers.
        guard let source = downloadSource(download), downloadAllowed(from: source)
        else { completionHandler(nil); return }
        if #available(macOS 15.2, *) {
            // WebKit's actual user-gesture metadata is required before allocating a destination.
            guard download.isUserInitiated else { completionHandler(nil); return }
            completionHandler(reserveDownload(download, suggestedFilename: suggestedFilename))
            return
        }
        // macOS 14 to 15.1: WebKit can't say whether a person started this download,
        // so the person confirms it in a window sheet before any destination exists.
        guard let window else { completionHandler(nil); return }
        let ask = NSAlert()
        ask.messageText = "Save \u{201C}\(DownloadDestinations.displayName(suggestedFilename))\u{201D} to Downloads?"
        ask.addButton(withTitle: "Save")
        ask.addButton(withTitle: "Cancel")
        ask.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .alertFirstButtonReturn, let self else { completionHandler(nil); return }
            completionHandler(self.reserveDownload(download, suggestedFilename: suggestedFilename))
        }
    }
    private func reserveDownload(_ download: WKDownload, suggestedFilename: String) -> URL {
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        activeDownloads[ObjectIdentifier(download)] = download
        return downloadTargets.reserve(for: ObjectIdentifier(download), suggestedFilename: suggestedFilename,
                                       folder: folder, fileExists: {
                                           // Attributes include dangling symlinks; no cross-process atomicity claimed.
                                           (try? FileManager.default.attributesOfItem(atPath: $0)) != nil
                                       })
    }
    private var downloadReveals = DownloadRevealBatch()
    private func queueDownloadReveal(_ target: URL) {
        // One announcement per completion burst, without postponing the
        // first one indefinitely when more downloads keep arriving.
        guard downloadReveals.append(target) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            let targets = self.downloadReveals.drain()
            guard !targets.isEmpty else { return }
            for target in targets { WizardDownloadNotice.finished(target) }
        }
    }
    /// Largest file the shell may hand over in one files.save (base64 characters, about 150 MB of file).
    static let pageSaveMaxBase64 = 200 * 1024 * 1024
    private var pageSaves: [ObjectIdentifier: NSObject] = [:]
    /// files.save {data: base64, name}: write a file the trusted shell already holds into ~/Downloads and say
    /// honestly whether it landed. A blob <a download> fired after the page fetched the photo carries no user
    /// gesture, so WebKit's download path above refused it without a word on macOS 15.2+ (try-wizard#139).
    /// Only the trusted shell's main frame reaches this (NativeBridge admits allowsNative frames only); it never
    /// overwrites: the name is reserved like a download's and the write refuses an existing file.
    func saveFromPage(_ params: [String: Any], reply: @escaping (Any?) -> Void) {
        guard let b64 = params["data"] as? String, b64.utf8.count <= Self.pageSaveMaxBase64,
              let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !data.isEmpty else {
            reply(["status": "failed", "error": "This file couldn't be read."]); return
        }
        let token = NSObject(), key = ObjectIdentifier(token)
        pageSaves[key] = token
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        let target = downloadTargets.reserve(for: key, suggestedFilename: params["name"] as? String ?? "",
                                             folder: folder, fileExists: {
                                                 (try? FileManager.default.attributesOfItem(atPath: $0)) != nil
                                             })
        DispatchQueue.global(qos: .userInitiated).async {
            let failure: String? = {
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try data.write(to: target, options: [.withoutOverwriting])
                    return nil
                } catch { return error.localizedDescription }
            }()
            DispatchQueue.main.async { [weak self] in
                self?.downloadTargets.release(key)
                self?.pageSaves.removeValue(forKey: key)
                if let failure { reply(["status": "failed", "error": failure]); return }
                self?.queueDownloadReveal(target)
                reply(["status": "saved", "name": target.lastPathComponent, "folder": "Downloads"])
            }
        }
    }
    func downloadDidFinish(_ download: WKDownload) {
        downloadSources.removeValue(forKey: ObjectIdentifier(download))
        activeDownloads.removeValue(forKey: ObjectIdentifier(download))
        guard let target = downloadTargets.release(ObjectIdentifier(download)) else { return }
        queueDownloadReveal(target)
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadSources.removeValue(forKey: ObjectIdentifier(download))
        activeDownloads.removeValue(forKey: ObjectIdentifier(download))
        let target = downloadTargets.release(ObjectIdentifier(download))
        guard target != nil, (error as NSError).code != NSURLErrorCancelled, let window else { return }
        let alert = NSAlert(); alert.messageText = "Couldn't download this file"
        alert.informativeText = error.localizedDescription
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { NSWorkspace.shared.open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.beginSheetModal(for: window!) { completionHandler($0 == .OK ? panel.urls : nil) }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let allowed = allowsNative(frame) && NativeOrigin(origin) == NativeOrigin(frame.securityOrigin)
        if UserDefaults.standard.bool(forKey: "QAHooks") {
            qaMedia.append(["mainFrame": frame.isMainFrame, "origin": "\(origin.protocol)://\(origin.host):\(origin.port)",
                            "granted": allowed, "type": type.rawValue])
        }
        // Native macOS microphone consent still applies; this only settles WebKit's
        // origin decision. The explicitly selected remote backend keeps its path.
        decisionHandler(allowed ? .grant : .deny)
    }

    // MARK: Location for Maps (try-wizard#135)
    private lazy var locationConsent = WizardLocationConsent()

    /// The Wizard's own addresses: the shell, and on This Mac the installed apps' `localhost` address.
    private var wizardLocationOrigins: Set<NativeOrigin> {
        var origins = selectedControlOrigins
        if Store.active?.kind == .thisMac, let apps = WizardAppLocation.thisMacAppsOrigin { origins.insert(apps) }
        return origins
    }

    /// Now Playing (try-wizard#142): the Wizard's own addresses, where Music and Podcasts run.
    func isWizardAppAddress(_ origin: WKSecurityOrigin) -> Bool {
        var origins = selectedControlOrigins
        if Store.active?.kind == .thisMac, let apps = WizardAppLocation.thisMacAppsOrigin { origins.insert(apps) }
        return NativeOrigin(origin).map { origins.contains($0) } ?? false
    }

    private func decideLocation(_ origin: WKSecurityOrigin, _ answer: @escaping (Bool) -> Void) {
        let wizardAddress = NativeOrigin(origin).map { wizardLocationOrigins.contains($0) } ?? false
        // Never create a CLLocationManager for a page that may not ask: macOS then never hears about it.
        let mayAsk = isTrustedDocument && wizardAddress
        let access: WizardAppLocationRule.Access = mayAsk ? locationConsent.access : .refused
        switch WizardAppLocationRule.decide(trustedShell: isTrustedDocument, wizardAddress: wizardAddress, access: access) {
        case .grant: answer(true)
        case .deny: answer(false)
        case .askMacOS:
            locationConsent.ask { answer(WizardAppLocationRule.afterPrompt($0) == .grant) }
        }
    }

    /// WebKit's geolocation question (WKUIDelegatePrivate, macOS 12+). Without it WebKit denies every page.
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func wizardGeolocationRequest(_ webView: WKWebView, origin: WKSecurityOrigin, frame: WKFrameInfo,
                                  decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decideLocation(origin) { decisionHandler($0 ? .grant : .deny) }
    }

    /// The older form of the same question, used when WebKit doesn't find the one above.
    @objc(_webView:requestGeolocationPermissionForFrame:decisionHandler:)
    func wizardGeolocationRequest(_ webView: WKWebView, frame: WKFrameInfo, decisionHandler: @escaping (Bool) -> Void) {
        decideLocation(frame.securityOrigin, decisionHandler)
    }

    private var selectedControlOrigins: Set<NativeOrigin> {
        guard let backend = Store.active else { return [] }
        let urls: [URL]
        if backend.kind == .thisMac {
            if UserDefaults.standard.bool(forKey: "QAHooks"), let qa = qaVoiceOrigin {
                urls = [qa]
            } else {
                // Setup redirects to the named shell listener after onboarding.
                // Only these two exact main origins are privileged; the localhost
                // app virtual host and every other loopback port remain excluded.
                urls = [WizardShared.localSetupURL, URL(string: "http://127.0.0.1:\(WizardShared.uxPort)/")!]
            }
        } else { urls = URL(string: backend.url).map { [$0] } ?? [] }
        return Set(urls.compactMap(NativeOrigin.init).filter { !$0.isInstalledApp })
    }
    /// Native APIs use the selected shell service, never the current navigation
    /// or the setup front door. QA overrides remain explicit and test-only.
    var nativeControlURL: URL? {
        guard let backend = Store.active else { return nil }
        let url: URL?
        if backend.kind == .thisMac {
            url = UserDefaults.standard.bool(forKey: "QAHooks") ? (qaVoiceOrigin ?? URL(string: "http://127.0.0.1:\(WizardShared.uxPort)/")) : URL(string: "http://127.0.0.1:\(WizardShared.uxPort)/")
        } else { url = URL(string: backend.url) }
        guard let origin = url.flatMap(NativeOrigin.init), !origin.isInstalledApp else { return nil }
        var c = URLComponents(); c.scheme = origin.scheme; c.host = origin.host
        if origin.port != (origin.scheme == "https" ? 443 : 80) { c.port = origin.port }
        return c.url
    }
    /// The window shows this Mac's setup page (front door, :48030), so setup is not done yet: the setup server sends a
    /// finished Wizard straight on to Wizard UX. App and view requests wait until then (try-wizard#192).
    var showsLocalSetup: Bool {
        guard Store.active?.kind == .thisMac, let u = web.url, let origin = NativeOrigin(u),
              let setup = NativeOrigin(WizardShared.localSetupURL) else { return false }
        return origin == setup
    }
    var isTrustedDocument: Bool {
        guard let actual = web.url.flatMap(NativeOrigin.init), !actual.isInstalledApp else { return false }
        return selectedControlOrigins.contains(actual)
    }
    /// The setup page this app carries (try-wizard#341) may ask for the sign-in window only: main frame, own scheme.
    func allowsSetupSignIn(_ frame: WKFrameInfo) -> Bool {
        frame.isMainFrame && frame.securityOrigin.protocol == WizardEarlySetup.scheme && web.url?.scheme == WizardEarlySetup.scheme
    }
    func allowsNative(_ frame: WKFrameInfo) -> Bool {
        guard frame.isMainFrame, isTrustedDocument, let origin = NativeOrigin(frame.securityOrigin),
              !origin.isInstalledApp, let actual = web.url.flatMap(NativeOrigin.init) else { return false }
        return origin == actual && selectedControlOrigins.contains(origin)
    }
    private func isWizardOrigin(_ url: URL) -> Bool {
        guard let origin = NativeOrigin(url), !origin.isInstalledApp else { return false }
        return selectedControlOrigins.contains(origin)
    }
    /// Tells Wizard UX where the window buttons are (see WizardTitleBarInset), on every Wizard page (try-wizard#319).
    func publishTitleBarInset() {
        guard isTrustedDocument, let window else { return }
        placeWindowButtons()
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
            .filter { !$0.isHidden }
        let frames = buttons.map { $0.convert($0.bounds, to: nil) }
        let fullScreen = window.styleMask.contains(.fullScreen)
        let left = WizardTitleBarInset.cssLeft(buttonsMaxX: frames.map(\.maxX).max() ?? 0, pageZoom: web.pageZoom,
                                               fullScreen: fullScreen)
        let top = WizardTitleBarInset.cssTop(buttonsMinY: frames.map(\.minY).min() ?? window.frame.height,
                                             windowHeight: window.frame.height, pageZoom: web.pageZoom, fullScreen: fullScreen)
        web.evaluateJavaScript(WizardTitleBarInset.script(left: left, top: top))
    }
    let windowButtons = WizardWindowButtons()
    /// Puts the window buttons where this moment's top bar wants them: macOS's own places on one of the app's own
    /// screens. "Connecting…" is a page loading, so the buttons wait where they are.
    func placeWindowButtons() {
        guard let window, let close = window.standardWindowButton(.closeButton), let zoom = window.standardWindowButton(.zoomButton) else { return }
        let ownScreen = !overlay.isHidden && progress.isHidden
        windowButtons.place(in: window, bar: ownScreen ? 0 : windowButtons.bar(of: web, zoom: web.pageZoom, in: window))
        dragView.buttonCorner = WizardDragRegions.buttonCorner(reaching: zoom.convert(zoom.bounds, to: nil).maxX,
                                                               window.frame.height - close.convert(close.bounds, to: nil).minY)
    }
    /// The page's title-bar report (CSS px, see WizardDragRegions); only the top header may move the window.
    func updateDragRegions(_ params: [String: Any]) {
        guard let regions = WizardDragRegions.parse(params) else { return }
        dragView.regions = regions
        WizardUpdater.shared.view.pageBarHeight = regions.header.maxY * web.pageZoom
        // A hidden bar (a full-screen chat) reports no height: the buttons stay where they are.
        guard regions.header.height > 0 else { return }
        windowButtons.report(regions.hasBar ? regions.header.height : nil) { [weak self] in self?.publishTitleBarInset() }
    }
}

// MARK: - Hang recorder (try-wizard#241)

/// If the window ever stops answering macOS for 5 s, write down where: the launch step or timer the main thread was
/// in, and a `sample` of the process when macOS lets us take one. A freeze on one owner's Mac then names its cause in
/// `logs/app-hang.log` instead of being a bare "not responding".
enum WizardHangRecorder {
    static let watch = WizardHangWatch { seconds, step in record(seconds, step) }
    static var log: URL { WizardShared.logsDir.appendingPathComponent("app-hang.log") }
    static func start() { watch.start() }
    static func step(_ name: String) { watch.step(name) }

    private static func record(_ seconds: TimeInterval, _ step: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let line = "\(stamp) build \(build): main thread not answering for \(Int(seconds)) s, in \(step)\n"
        NSLog("Wizard: %@", line.trimmingCharacters(in: .newlines))
        let fm = FileManager.default
        try? fm.createDirectory(at: WizardShared.logsDir, withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: log) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: log) }
        // Where exactly: macOS's own sampler, bounded, off the main thread (this runs on the watch thread).
        let out = WizardShared.logsDir.appendingPathComponent("app-hang-\(stamp.replacingOccurrences(of: ":", with: "-")).txt")
        _ = WizardBoundedProcess.run("/usr/bin/sample", [String(getpid()), "2", "-file", out.path], timeout: 15)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var controller: WizardWindowController!
    let wizardsMenu = NSMenu(title: "Wizard")
    let statusMenu = WizardStatusMenu()
    let statusActions = WizardStatusActions()
    var backup: WizardBackupController?
    var resetMenuItem: NSMenuItem?
    var uninstallMenuItem: NSMenuItem?
    var bindingsTimer: Timer?
    var quitDeadline: TimeInterval = 0
    var quitTimer: Timer?
    var quitKeyMonitor: Any?
    lazy var quitHint: NSPanel = {
        let panel = WizStyle.panel(NSRect(x: 0, y: 0, width: 340, height: 58))
        panel.ignoresMouseEvents = true
        let label = WizStyle.label("Press ⌘Q again to quit", size: 17, weight: .semibold)
        label.frame = NSRect(x: 20, y: 17, width: 300, height: 25)
        panel.contentView?.addSubview(label)
        return panel
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)   // a failed tar must surface as a write error, not kill the app
        if WizardBundleRelaunch.renameAndRelaunchIfNeeded() { return }
        if WizardBundleRelaunch.installAndRelaunchIfNeeded() { return }   // try-wizard#250: install into ~/Applications
        if WizardBundleRelaunch.retireHomeCopiesIfNeeded() { return }   // one copy only: older copies in either Applications folder go
        WizardHangRecorder.start()   // try-wizard#241: a stalled launch names its step in logs/app-hang.log
        Store.seedInstallChannel()   // a DMG install gets the same tester feed + channel as the curl (InstallChannel.swift)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        UserDefaults.standard.removeObject(forKey: "PWAIcon")   // try-wizard#86: the PWA icon is the bundle icon now; the old switch is gone
        UserDefaults.standard.removeObject(forKey: "PrivateFirstSetup")   // try-wizard#134: the old private-first switch is gone
        UserDefaults.standard.removeObject(forKey: "StandardFirstSetup")   // try-wizard#171: standard first is on for everyone; the switch is gone
        UserDefaults.standard.removeObject(forKey: "AppLocation")   // try-wizard#135: Maps location is on for everyone; the switch is gone
        UserDefaults.standard.removeObject(forKey: "NowPlaying")   // try-wizard#142: Now Playing is on for everyone; the switch is gone
        UserDefaults.standard.removeObject(forKey: "AppUpdates")   // try-wizard#126: update state for the page is on for everyone; the switch is gone
        UserDefaults.standard.removeObject(forKey: "UpdateDeadlines")   // try-wizard#128: update deadlines are on for everyone; the switch is gone
        UserDefaults.standard.removeObject(forKey: "ResetAction")   // try-wizard#249: Reset WizardOS… is on for everyone; the switch is gone
        WizardHangRecorder.step("launch: menus")
        buildMenus()
        installQAHooks()
        WizardHangRecorder.step("launch: window")
        controller = WizardWindowController()
        controller.window?.delegate = self
        installAppWindows()
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        installQuitGuard()
        WizardHangRecorder.step("launch: Wizard key")
        installWizardKey()
        WizardHangRecorder.step("launch: meetings and voice keys")
        installMeetings()
        WizardUpdater.shared.isRecording = { MeetingRecorder.shared.session != nil || VoiceKeys.shared.state["mode"] as? String != "idle" }
        WizardUpdater.shared.admitWebRestart = { [weak self] done in
            guard let self else { done(false); return }
            self.controller.admitUpdateRestart(done)
        }
        WizardUpdater.shared.onFreeze = { [weak self] frozen in
            self?.controller.setUpdateFrozen(frozen)
            // The setup page the app carries stays up while the fresh install's guest update runs (try-wizard#341).
            guard let controller = self?.controller else { return }
            controller.web.isHidden = frozen && !controller.showingEarlySetup
        }
        WizardUpdater.shared.onGuestFinished = { [weak self] in self?.controller.begin() }
        WizardUpdater.shared.onHostHandover = { [weak self] trouble in
            guard let controller = self?.controller, Store.active?.kind == .thisMac else { return }
            guard let trouble else {
                // The new Host came up after the updater had to step in: reconnect if the window is still waiting.
                if !controller.overlay.isHidden { controller.begin() }
                return
            }
            controller.showOverlay("\(WizardOSName.text) didn't restart", trouble, spinning: false,
                                   actions: [("Try Again", #selector(WizardWindowController.retry)),
                                             ("Quit Wizard", #selector(WizardWindowController.quitWizard))])
        }
        WizardUpdater.shared.onActivationStatus = { [weak self] text, failed in
            guard let controller = self?.controller else { return }
            guard failed else {
                // A first install keeps its one bar through the upgrade (try-wizard#328).
                if let p = controller.firstInstall { p.enter(.upgrade); controller.showFirstInstall(text) }
                else { controller.showOverlay("Upgrading your Wizard", text, spinning: true) }
                return
            }
            controller.endFirstInstall(reachedSetup: false)
            if WizardWindowController.isFolderBlocked(text) { controller.showFolderBlocked(); return }
            let hostLog = (WizardShared.logsDir.appendingPathComponent("host.log").path as NSString).abbreviatingWithTildeInPath
            controller.showOverlay("The upgrade didn't finish",
                                   "\(text)\n\nYour Wizard's previous disk is kept. Try again, or quit and send "
                                   + "\(hostLog) to the Wizard team.",
                                   spinning: false,
                                   actions: [("Try Again", #selector(WizardWindowController.retry)),
                                             ("Quit Wizard", #selector(WizardWindowController.quitWizard))])
        }
        WizardHangRecorder.step("launch: updater")
        WizardUpdater.shared.start()
        WizardUpdater.shared.watchOSUpdates()
        WizardHangRecorder.step("launch: first screen")
        if !WizardUpdater.shared.activatingGuest { controller.begin() }
        WizardHangRecorder.step("running")
    }

    // MARK: Every Wizard app as its own Dock icon (try-wizard#147)

    @MainActor func installAppWindows() {
        let windows = WizardAppWindows.shared
        windows.home = { [weak self] in
            guard let self, Store.active != nil else { return nil }
            if let home = self.controller.homeURL, home.path.hasPrefix("/wizard-os-home") { return home }
            return self.controller.nativeControlURL.flatMap { URL(string: "wizard-os-home/", relativeTo: $0)?.absoluteURL }
        }
        windows.boxOrigins = { [weak self] in
            var out = Set<String>()
            if let u = self?.controller.nativeControlURL, let o = NativeOrigin(u) { out.insert("\(o.scheme)://\(o.host):\(o.port)") }
            if Store.active?.kind == .thisMac, let o = WizardAppLocation.thisMacAppsOrigin { out.insert("\(o.scheme)://\(o.host):\(o.port)") }
            return out
        }
        windows.dataStore = { [weak self] in self?.controller.web.configuration.websiteDataStore ?? .default() }
        windows.openShell = { [weak self] path in
            guard let self else { return }
            if path.isEmpty { self.showMainWindow() } else { self.openView(path) }
        }
        windows.windowsChanged = { [weak self] in
            guard let self else { return }
            // No Wizard window left on screen: back to the menu bar only, as when the main window closes.
            if !windows.anyVisible, self.controller.window?.isVisible != true { NSApp.setActivationPolicy(.accessory) }
        }
    }

    /// A Dock icon from ~/Applications/Wizard Apps (`wizard://app/<id>`): that app in its own window.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let link = WizardDockAppsRule.parse(url) else { continue }
            // Setup isn't done: show it instead of an app window that can't load yet (try-wizard#192).
            if controller.showsLocalSetup { showMainWindow(); continue }
            WizardAppWindows.shared.open(link.appId, path: link.path)
        }
    }

    // MARK: Reset WizardOS… (try-wizard#249)

    /// What runs now that a reset must not cut short (the Host answers for its own WizardOS updates).
    @MainActor func resetRefusal() -> String? {
        WizardResetPlan.refusal(.init(backup: backup?.isBusy == true,
                                      appUpdate: WizardUpdater.shared.isPreparing || WizardUpdater.shared.handoverActive,
                                      installing: controller.installer.busy,
                                      recording: WizardUpdater.shared.isRecording(),
                                      foreignHost: HostControl.hasForeignRunner), name: WizardOSName.text)
    }

    @MainActor @objc func resetWizardOS(_ sender: Any?) {
        guard !WizardReset.active, WizardReset.current == nil else { return }
        showMainWindow()
        if let why = resetRefusal() { WizardReset.tell("\(WizardOSName.text) can't be reset right now", why, window: controller.window); return }
        let local = WizardShared.osInstalled
        WizardReset.confirm(window: controller.window, localWizard: local, offerBackUp: local) { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .cancel: return
            case .backUp: self.backup?.backUp()
            case .erase(let trash): self.runReset(trash: trash)
            }
        }
    }

    @MainActor func runReset(trash: Bool, uninstall: Bool = false) {
        let name = WizardOSName.text
        let verb = uninstall ? "uninstalled" : "reset"
        if let why = resetRefusal() { WizardReset.tell("\(name) can't be \(verb) right now", why, window: controller.window); return }
        WizardReset.active = true
        // try-wizard#453: Run 24/7's launchd agent must not start the Host again while this erases (a no-op when unused).
        WizardAlwaysOnSettings.removeAgent()
        let title = uninstall ? "Uninstalling \(name)" : "Resetting \(name)"
        controller.showOverlay(title, "Stopping \(name) on this Mac…", spinning: true)
        stopHostForReset { [weak self] refusal in
            guard let self else { return }
            if let refusal {
                WizardReset.active = false
                WizardAlwaysOnSettings.restoreAgentIfOn()
                self.controller.begin()
                WizardReset.tell("\(name) wasn't \(verb)", refusal + "\n\nNothing was erased.", window: self.controller.window)
                return
            }
            // An older build may have registered the Host as a login item: make sure it can't start again.
            let login = SMAppService.loginItem(identifier: WizardShared.hostBundleID)
            if login.status == .enabled || login.status == .requiresApproval { try? login.unregister() }
            // try-wizard#453: Run 24/7's saved sleep and power-failure settings live in the folder this erases: put
            // them back first (one admin prompt; nothing happens when Run 24/7 was never turned on).
            WizardAlwaysOnSettings.restoreBeforeErase(window: self.controller.window) { go in
                guard go else {
                    WizardReset.active = false
                    WizardAlwaysOnSettings.restoreAgentIfOn()
                    self.controller.begin()
                    WizardReset.tell("\(name) wasn't \(verb)", "Nothing was erased.", window: self.controller.window)
                    return
                }
                if uninstall { WizardDockApps.shared.removeAllFromDock() }
                self.controller.showOverlay(title, "Erasing this Mac's \(name) data…", spinning: true)
                let plan = uninstall ? WizardReset.currentUninstallPlan() : WizardReset.currentPlan()
                // Let WebKit drop its own website data first, so nothing is written back while the app quits.
                WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {
                    guard WizardReset.launchEraser(plan, waitFor: [getpid()]) else {
                        WizardReset.active = false
                        self.controller.begin()
                        WizardReset.tell("\(name) wasn't \(verb)", "The eraser couldn't start. Nothing was erased.", window: self.controller.window)
                        return
                    }
                    if uninstall { WizardReset.trashForUninstall(running: Bundle.main.bundleURL) }
                    else if trash { WizardReset.trashApp(Bundle.main.bundleURL) }
                    CapsLockRemap.removeBeforeQuit()
                    NSLog("Wizard: \(verb); quitting so the eraser can finish")
                    exit(0)
                }
            }
        }
    }

    // MARK: Uninstall WizardOS… (Miguel, 17 Dec 2026): the in-app twin of `curl … | bash -s uninstall`

    @MainActor @objc func uninstallWizardOS(_ sender: Any?) {
        guard !WizardReset.active, WizardReset.current == nil, WizardReset.uninstallAlert == nil else { return }
        showMainWindow()
        if let why = resetRefusal() { WizardReset.tell("\(WizardOSName.text) can't be uninstalled right now", why, window: controller.window); return }
        WizardReset.confirmUninstall(window: controller.window, localWizard: WizardShared.osInstalled) { [weak self] yes in
            guard yes, let self else { return }
            self.runReset(trash: true, uninstall: true)
        }
    }

    /// Asks this app's Wizard Host to stop WizardOS cleanly (forced only after its 90 s budget) and quit. nil = no
    /// Host of ours is running any more; else why the reset can't go ahead (the Host is updating WizardOS, …).
    @MainActor func stopHostForReset(_ done: @escaping (String?) -> Void) {
        guard HostControl.isRunning else { done(nil); return }
        try? FileManager.default.removeItem(at: WizardReset.responseFile)
        HostControl.send("reset")
        let start = Date()
        final class Tries { var sentQuit = false; var forced = false }
        let tries = Tries()
        func poll() {
            let answer = WizardUpdate.json(WizardReset.responseFile)
            if answer["state"] as? String == "refused" { done(answer["error"] as? String ?? "Wizard Host is busy."); return }
            if !HostControl.isRunning { done(nil); return }
            let waited = Date().timeIntervalSince(start)
            // A Host from an older build doesn't know `reset`: its ordinary Quit stops WizardOS the same clean way.
            if waited > 10, answer["state"] == nil, !tries.sentQuit { tries.sentQuit = true; HostControl.send("quit") }
            if waited > 150, !tries.forced {
                tries.forced = true
                NSLog("Wizard: Wizard Host didn't stop for the reset in 150 s; force-quitting it")
                NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.hostBundleID)
                    .filter { $0.bundleURL?.resolvingSymlinksInPath() == HostControl.embeddedHostURL.resolvingSymlinksInPath() }
                    .forEach { $0.forceTerminate() }
            }
            if waited > 160 { done("Wizard Host didn't stop. Quit it from its menu-bar icon, then try again."); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: poll)
        }
        poll()
    }

    @MainActor @objc func addAppsToDock(_ sender: Any?) {
        showMainWindow()
        WizardDockApps.shared.chooseApps(from: controller)
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Add Apps to Dock…", action: #selector(addAppsToDock(_:)), keyEquivalent: "").target = self
        return menu
    }

    // MARK: Mizel: native capture, floating recorder, call prompts, voice keys

    func installMeetings() {
        MeetingBridge.register(origin: { [weak self] in self?.wizardOrigin })
        MeetingSpool.shared.kick()   // deliver anything left from a previous run
        let panel = RecorderPanel.shared
        panel.onExpand = { [weak self] url in
            guard let self, let u = URL(string: url) else { return }
            if let o = self.wizardOrigin, u.host == o.host, let c = URLComponents(url: u, resolvingAgainstBaseURL: false) {
                var p = c.percentEncodedPath; if let q = c.percentEncodedQuery { p += "?" + q }; if let f = c.percentEncodedFragment { p += "#" + f }
                self.openView(p)
            } else { self.showMainWindow(); self.controller.load(u) }
        }
        panel.shouldShow = { [weak self] in
            guard let self, NSApp.isActive, self.controller.window?.isVisible == true, self.controller.window?.isMiniaturized == false,
                  let s = MeetingRecorder.shared.session, let u = self.controller.web.url else { return true }
            // Mizel already shows this recording in the window.
            return !(u.path.contains("/meetings") && (u.fragment ?? "").contains(s.meetingId))
        }
        for n in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification, NSWindow.didMiniaturizeNotification,
                  NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { _ in DispatchQueue.main.async { panel.sync() } }
        }
        controller.onNavigate = { panel.sync() }

        CallPrompt.shared.onRecord = { [weak self] title, eventId in self?.recordNew(title: title, eventId: eventId) }
        CallDetector.shared.origin = { [weak self] in self?.wizardOrigin }
        CallDetector.shared.install()

        let vk = VoiceKeys.shared
        vk.origin = { [weak self] in self?.wizardOrigin }
        vk.orb = { [weak self] start in self?.orb(start) }
        vk.mayStartRecording = { WizardUpdater.captureStartAllowed }
        VoiceKeys.deliverInWizard = { [weak self] text, done in
            guard let self, NSApp.isActive, self.controller.window?.isKeyWindow == true else { done(false); return }
            self.controller.uxSend("wizard:dictation", ["text": text]) { done($0 != nil) }
        }
        vk.install(prompt: false)

        statusActions.isRecording = { MeetingRecorder.shared.isRecording }
        statusActions.recordToggle = { [weak self] in
            if MeetingRecorder.shared.isRecording { MeetingRecorder.shared.stop(finalize: true) { _ in } }
            else { self?.recordNew(title: nil, eventId: CallDetector.shared.currentEvent()?["id"] as? String) }
        }
    }

    func recordNew(title: String?, eventId: String?) {
        guard WizardUpdater.captureStartAllowed, let o = wizardOrigin else { return }
        let clean = title.map { $0.replacingOccurrences(of: "^(Call: |Starting now: )", with: "", options: .regularExpression) }
        MeetingRecorder.shared.startNew(origin: o, title: eventId == nil ? clean : nil, calendarEventId: eventId) { err in
            if let err {
                let a = NSAlert(); a.messageText = "Couldn't start recording"; a.informativeText = err.localizedDescription; a.runModal()
            }
        }
    }

    /// Right ⌘: talk to your Wizard with its own orb (new thread → voice; tap again → finish and send).
    /// Wizard UX gets a wizard:orb event and answers with its state; the legacy UX is driven through its buttons.
    func orb(_ start: Bool) {
        guard WizardUpdater.captureStartAllowed, let o = wizardOrigin else { return }
        showMainWindow()
        _ = start
        // One toggle: recording → finish and send; idle → start voice (opening a new thread if no chat is open).
        let legacy = "(() => { const f = document.querySelector('button.voice-fab'); const l = f ? (f.getAttribute('aria-label')||'') : ''; if (f && /Finish and send/.test(l)) { f.click(); return 'sent'; } if (/Opening microphone|Transcribing/.test(l)) return 'busy'; if (f && !f.disabled && /Start voice/.test(l)) { f.click(); return 'voice'; } const n = document.querySelector('button.new-thread-fab'); if (n) { n.click(); return 'new'; } return 'none'; })()"
        var tries = 0
        func retry() {
            guard tries < 25 else { MeetingLog.log("orb: gave up"); return }
            tries += 1
            if tries == 1, start, let u = controller.web.url, u.path.contains("/meetings") || u.path.contains("/files") || u.path.contains("/apps") {
                controller.loadHome()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: attempt)
        }
        func attempt() {
            controller.uxSend("wizard:orb", ["action": "toggle"]) { [weak self] state in
                guard let self else { return }
                // Wizard UX answered (voice / sent / busy / none): it owns the outcome.
                if let state { MeetingLog.log("orb (bridge): \(state)"); return }
                guard self.controller.isTrustedDocument else { retry(); return }
                self.controller.web.evaluateJavaScript(legacy) { r, _ in
                    let res = (r as? String) ?? "none"
                    MeetingLog.log("orb (legacy): \(res)")
                    if res == "none" { retry() }
                }
            }
        }
        _ = o
        attempt()
    }

    // MARK: Wizard key, search, menu bar

    /// Selected Wizard control origin (never an untrusted navigation destination).
    var wizardOrigin: URL? {
        controller.nativeControlURL
    }

    func installWizardKey() {
        statusActions.statusLine = { [weak self] in self?.statusLine() ?? "" }
        statusActions.isLocal = { Store.active?.kind == .thisMac }
        statusActions.open = { [weak self] path in self?.openView(path) }
        statusActions.show = { [weak self] in self?.showMainWindow() }
        statusActions.quit = { if Store.active?.kind == .thisMac { HostControl.send("quit") }; NSApp.terminate(nil) }
        statusActions.toggleVoice = { VoiceKeys.enabled.toggle(); VoiceKeys.shared.install(prompt: VoiceKeys.enabled) }
        statusMenu.install(statusActions)

        let search = WizardSearch.shared
        search.origin = { [weak self] in self?.wizardOrigin }
        search.onOpen = { [weak self] path in self?.openView(path) }
        WizardBindings.onChange = { search.rebuildCatalog(apps: []); search.refreshApps() }

        let key = WizardKey.shared
        key.onTap = { WizardSearch.shared.toggle() }
        key.onChord = { [weak self] c in
            if c == " " { WizardSearch.shared.toggle(); return }
            if let b = WizardBindings.current.first(where: { $0.key == String(c) }), let p = b.open { self?.openView(p) }
        }
        key.install()
        // Off the main thread and time-limited: hidutil can be slow on a real Mac (try-wizard#241).
        if CapsLockRemap.enabled { CapsLockRemap.installInBackground() }

        WizardBindings.refresh(origin: wizardOrigin)
        bindingsTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            WizardBindings.refresh(origin: self?.wizardOrigin)
        }
    }

    func statusLine() -> String {
        guard let b = Store.active else { return "Wizard isn't set up yet" }
        if b.kind == .remote { return "Connected to \(b.name)" }
        guard let d = try? Data(contentsOf: WizardShared.statusFile),
              let s = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let state = s["state"] as? String else {
            return "\(WizardOSName.text) on this Mac"
        }
        if s["loopback"] as? String == WizardLoopback.taken, state == "error" { return "\(WizardOSName.text) is running for another user on this Mac" }
        switch state {
        case "running": return "Wizard is running on this Mac"
        case "starting": return "\(WizardOSName.text) is starting…"
        case "stopped": return "\(WizardOSName.text) is stopped"
        case "notInstalled": return "\(WizardOSName.text) is not installed"
        case "stopping": return "\(WizardOSName.text) is shutting down…"
        default: return "\(WizardOSName.text) hit a problem — see logs"
        }
    }

    func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Open a Wizard view (path on the Wizard's own origin) in the main window.
    func openView(_ path: String) {
        guard let origin = wizardOrigin, let url = URL(string: path, relativeTo: origin)?.absoluteURL,
              url.host == origin.host else { return }
        showMainWindow()
        // Before setup is done there is no Wizard UX to open it in: loading the view would leave a blank page with no
        // way back. Stay on setup (try-wizard#192).
        if controller.showsLocalSetup { NSLog("Wizard: %@ waits until setup is done", path); return }
        // Wizard UX opens it as a window on its desktop; anything else navigates the page.
        controller.uxSend("wizard:open", ["path": path]) { [weak self] r in
            if r == nil { self?.controller.load(url) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        // Now Playing clicked (or the Dock icon) while Music or Podcasts plays: open that app (try-wizard#142).
        WizardNowPlayingCenter.shared.openPlayingApp()
        return true
    }

    // Closing the window keeps Wizard in the menu bar (Wizard key, search, meeting detection keep working).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func windowDidResize(_ notification: Notification) {
        controller.placeWindowButtons()   // at once: AppKit puts them back while it lays the title bar out
        DispatchQueue.main.async { [weak self] in
            guard let self, self.controller.isTrustedDocument else { return }
            self.controller.web.evaluateJavaScript("window.dispatchEvent(new Event('resize'))")
            self.controller.publishTitleBarInset()
        }
    }
    func windowWillEnterFullScreen(_ notification: Notification) {
        if let window = controller.window { controller.windowButtons.willEnterFullScreen(window) }
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        controller.windowButtons.didLeaveFullScreen(); controller.placeWindowButtons()
    }
    func windowDidEnterFullScreen(_ notification: Notification) { controller.publishTitleBarInset() }
    func windowDidExitFullScreen(_ notification: Notification) { controller.windowButtons.didLeaveFullScreen(); controller.placeWindowButtons(); controller.publishTitleBarInset() }
    func windowWillClose(_ notification: Notification) {
        // An app's own window (try-wizard#147) keeps WizardOS in the Dock and in ⌘Tab.
        DispatchQueue.main.async { if !WizardAppWindows.shared.anyVisible { NSApp.setActivationPolicy(.accessory) } }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // An ordinary quit must not silently interrupt a backup, restore, undo or switch-over.
        let keepOpen = MainActor.assumeIsolated { backup?.isBusy == true && backup?.confirmQuitWhileBusy() != true }
        if keepOpen { return .terminateCancel }
        return WizardUpdater.shared.shouldTerminate()
    }
    func applicationWillTerminate(_ notification: Notification) {
        // Leave the keyboard as we found it when Wizard isn't running.
        CapsLockRemap.removeBeforeQuit()
        // Chunks already on disk upload at next launch; flush the current partial chunk now.
        if let s = MeetingRecorder.shared.session { s.me.stop(); s.them?.stop(); MeetingSpool.shared.markDone(s.meetingId) }
    }

    @MainActor func buildMenus() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Wizard", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        MainActor.assumeIsolated {
            let backup = WizardBackupController()
            backup.isLocal = { Store.active?.kind == .thisMac }
            backup.wizardName = { Store.active?.name ?? "Wizard" }
            backup.didRestore = { [weak self] in self?.controller.begin() }
            backup.install(in: appMenu)
            self.backup = backup
        }
        appMenu.addItem(withTitle: "Check for Updates…", action: #selector(WizardUpdater.checkForUpdates(_:)), keyEquivalent: "").target = WizardUpdater.shared
        // try-wizard#434: Settings › Wizard (how much of this Mac WizardOS gets), only with switch VMResources on.
        WizardVMResourcesSettings.shared.restart = { [weak self] in self?.restartLocal() }
        WizardVMResourcesSettings.addMenuItem(to: appMenu)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Wizard", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Wizard", action: #selector(requestGuardedQuit(_:)), keyEquivalent: "q").target = self
        // try-wizard#249: last, below Quit's group, no shortcut. On for everyone (the ResetAction switch is gone).
        resetMenuItem = WizardReset.addMenuItem(to: appMenu, target: self, action: #selector(resetWizardOS(_:)))
        // Dragging the app to the Trash leaves its data and Wizard Host behind (macOS has no hook for it).
        uninstallMenuItem = WizardReset.addUninstallMenuItem(to: appMenu, target: self, action: #selector(uninstallWizardOS(_:)))
        appItem.submenu = appMenu

        let fileItem = NSMenuItem(); main.addItem(fileItem)
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "New Chat", action: #selector(newWizardChat(_:)), keyEquivalent: "n").target = self
        file.addItem(withTitle: "New Voice Chat", action: #selector(newWizardVoiceChat(_:)), keyEquivalent: "n").target = self
        file.items.last?.keyEquivalentModifierMask = [.command, .shift]
        file.addItem(withTitle: "New Desktop", action: #selector(newWizardDesktop(_:)), keyEquivalent: "t").target = self
        fileItem.submenu = file

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Reload", action: #selector(reload), keyEquivalent: "r").target = self
        view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        view.items.last?.keyEquivalentModifierMask = [.command, .control]
        view.addItem(withTitle: "Full App", action: #selector(fullWizardApp(_:)), keyEquivalent: "f").target = self
        view.addItem(.separator())
        // Standard Mac zoom: ⌘0 / ⌘+ (also ⌘=) / ⌘−. The whole page scales, so more fits on a small screen.
        view.addItem(withTitle: "Actual Size", action: #selector(zoomWizardReset(_:)), keyEquivalent: "0").target = self
        view.addItem(withTitle: "Zoom In", action: #selector(zoomWizardIn(_:)), keyEquivalent: "+").target = self
        view.addItem(withTitle: "Zoom In", action: #selector(zoomWizardIn(_:)), keyEquivalent: "=").target = self
        view.items.last?.isHidden = true // still answers ⌘= (US keyboards type + as ⇧=)
        view.addItem(withTitle: "Zoom Out", action: #selector(zoomWizardOut(_:)), keyEquivalent: "-").target = self
        view.addItem(.separator())
        let focusKeys: [(String, String, Selector)] = [
            ("Focus App Above", "\u{F700}", #selector(focusWizardAppUp(_:))),
            ("Focus App Below", "\u{F701}", #selector(focusWizardAppDown(_:))),
            ("Focus App Left", "\u{F702}", #selector(focusWizardAppLeft(_:))),
            ("Focus App Right", "\u{F703}", #selector(focusWizardAppRight(_:)))]
        for (title, key, action) in focusKeys {
            view.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
        }
        view.addItem(withTitle: "Previous Chat", action: #selector(previousWizardChat(_:)), keyEquivalent: "\u{F700}").target = self
        view.items.last?.keyEquivalentModifierMask = [.option]
        view.addItem(withTitle: "Next Chat", action: #selector(nextWizardChat(_:)), keyEquivalent: "\u{F701}").target = self
        view.items.last?.keyEquivalentModifierMask = [.option]
        viewItem.submenu = view

        let wizItem = NSMenuItem(); main.addItem(wizItem)
        wizItem.submenu = wizardsMenu
        rebuildWizardMenu()

        let winItem = NSMenuItem(); main.addItem(winItem)
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Close App", action: #selector(closeWizardApp(_:)), keyEquivalent: "w").target = self
        win.addItem(.separator())
        win.addItem(withTitle: "Previous Desktop", action: #selector(previousWizardDesktop(_:)), keyEquivalent: "[").target = self
        win.items.last?.keyEquivalentModifierMask = [.command, .shift]
        win.addItem(withTitle: "Next Desktop", action: #selector(nextWizardDesktop(_:)), keyEquivalent: "]").target = self
        win.items.last?.keyEquivalentModifierMask = [.command, .shift]
        win.addItem(withTitle: "Next Desktop", action: #selector(nextWizardDesktop(_:)), keyEquivalent: "\t").target = self
        win.items.last?.keyEquivalentModifierMask = [.control]
        win.items.last?.isAlternate = true
        win.addItem(withTitle: "Previous Desktop", action: #selector(previousWizardDesktop(_:)), keyEquivalent: "\t").target = self
        win.items.last?.keyEquivalentModifierMask = [.control, .shift]
        win.items.last?.isAlternate = true
        win.addItem(.separator())
        // The guest owns dynamic workspace state. Forward the visible Home-first slots,
        // including the next (+) slot; nonexistent slots remain inert in the guest.
        for slot in 1...9 {
            let item = win.addItem(withTitle: slot == 1 ? "Home" : "App Workspace \(slot - 1)",
                                   action: #selector(selectWizardWorkspace(_:)), keyEquivalent: "\(slot)")
            item.target = self; item.tag = slot; item.keyEquivalentModifierMask = [.option]
        }
        let move = NSMenu(title: "Move App to Workspace")
        for slot in 2...9 { // Home is not a move destination.
            let item = move.addItem(withTitle: "App Workspace \(slot - 1)",
                                   action: #selector(moveWizardAppToWorkspace(_:)), keyEquivalent: "\(slot)")
            item.target = self; item.tag = slot; item.keyEquivalentModifierMask = [.option, .shift]
        }
        win.addItem(withTitle: "Move App to Workspace", action: nil, keyEquivalent: "").submenu = move
        winItem.submenu = win
        NSApp.windowsMenu = win
        NSApp.mainMenu = main
    }

    func rebuildWizardMenu() {
        wizardsMenu.removeAllItems()
        for (i, b) in Store.backends.enumerated() {
            let item = NSMenuItem(title: b.name, action: #selector(switchBackend(_:)), keyEquivalent: i < 9 ? "\(i + 1)" : "")
            item.tag = i; item.target = self
            item.state = (i == Store.activeIndex) ? .on : .off
            wizardsMenu.addItem(item)
        }
        if !Store.backends.isEmpty { wizardsMenu.addItem(.separator()) }
        wizardsMenu.addItem(withTitle: "Run Wizard on This Mac", action: #selector(addThisMac), keyEquivalent: "").target = self
        wizardsMenu.addItem(withTitle: "Connect to Another Computer…", action: #selector(addRemote), keyEquivalent: "").target = self
        wizardsMenu.addItem(withTitle: "Install \(WizardOSName.text) from File…", action: #selector(installFromFile), keyEquivalent: "").target = self
        wizardsMenu.addItem(.separator())
        wizardsMenu.addItem(withTitle: "Add Apps to Dock…", action: #selector(addAppsToDock(_:)), keyEquivalent: "").target = self
        wizardsMenu.addItem(withTitle: "Show Wizard Files in Finder", action: #selector(showFilesFolder), keyEquivalent: "").target = self
        wizardsMenu.addItem(withTitle: "Change Wizard Files Folder…", action: #selector(changeFilesFolder), keyEquivalent: "").target = self
        wizardsMenu.addItem(withTitle: "Restart \(WizardOSName.text) on This Mac", action: #selector(restartLocal), keyEquivalent: "").target = self
        wizardsMenu.addItem(.separator())
        wizardsMenu.addItem(withTitle: "Bring My Hermes into Wizard…", action: #selector(bringHermes), keyEquivalent: "").target = self
    }

    // QA hooks (only when `defaults write org.humanitylabs.wizard.mvp QAHooks -bool true`).
    func installQAHooks() {
        guard UserDefaults.standard.bool(forKey: "QAHooks") else { return }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(qa(_:)),
            name: Notification.Name("org.humanitylabs.wizard.mvp.qa"), object: nil, suspensionBehavior: .deliverImmediately)
    }

    @MainActor @objc func qa(_ n: Notification) {
        guard let cmd = n.object as? String else { return }
        let parts = cmd.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "update-check": WizardUpdater.shared.checkForUpdates()
        case "update-restart": WizardUpdater.shared.action.performClick(nil)
        case "update-later": WizardUpdater.shared.later.performClick(nil)
        case "update-busy": WizardUpdater.shared.qaBusy = arg == "on"
        case "update-state": try? WizardUpdate.write(WizardUpdater.shared.snapshot, WizardUpdate.dir.appendingPathComponent("qa.json"))
        case "update-host-start": HostControl.ensureRunning()
        // Reset WizardOS… (try-wizard#249), driven like a person would: open it, press keys, type, click.
        case "reset-open": resetWizardOS(nil)
        case "reset-key":
            guard let w = WizardReset.current?.window else { break }
            let key = arg == "escape" ? "\u{1b}" : "\r"
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: w.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                                        isARepeat: false, keyCode: arg == "escape" ? 53 : 36) {
                w.makeKeyAndOrderFront(nil)
                NSApp.postEvent(e, atStart: false)
            }
        case "reset-type":
            WizardReset.currentField?.stringValue = arg
            WizardReset.fieldChanged()
        case "reset-check-trash":
            (WizardReset.current?.accessoryView as? NSButton)?.state = .on
        case "reset-click":
            WizardReset.current?.buttons.first(where: { $0.title == arg })?.performClick(nil)
        case "uninstall-open": uninstallWizardOS(nil)
        case "uninstall-click":
            WizardReset.uninstallAlert?.buttons.first(where: { $0.title == arg })?.performClick(nil)
        case "reset-state":
            let a = WizardReset.current
            let s: [String: Any] = ["open": a != nil, "title": a?.messageText ?? "", "text": a?.informativeText ?? "",
                                    "buttons": a?.buttons.map { ["title": $0.title, "enabled": $0.isEnabled, "destructive": $0.hasDestructiveAction, "key": $0.keyEquivalent] } ?? [],
                                    "menuItem": resetMenuItem.map { ["title": $0.title, "hidden": $0.isHidden, "key": $0.keyEquivalent] } ?? [:],
                                    "uninstallItem": uninstallMenuItem.map { ["title": $0.title, "key": $0.keyEquivalent] } ?? [:],
                                    "uninstallOpen": WizardReset.uninstallAlert != nil,
                                    "active": WizardReset.active]
            if let d = try? JSONSerialization.data(withJSONObject: s, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: URL(fileURLWithPath: "/tmp/wizard-mvp-qa-reset.json")) }
        case "update-quit": NSApp.terminate(nil)
        case "stall":
            // QA for the hang recorder (try-wizard#241): hold the main thread like a stuck system call would.
            WizardHangRecorder.step("qa: stall")
            Thread.sleep(forTimeInterval: min(Double(arg) ?? 8, 30))
            WizardHangRecorder.step("running")
        case "choose-this-mac": addThisMac()
        case "reload": controller.begin()
        case "voice-retry": controller.perform(NSSelectorFromString("retryLocalVoice"))
        case "files-folder": controller.setFilesFolder(arg.isEmpty ? WizardShared.defaultFilesFolder : URL(fileURLWithPath: arg))
        case "files-folder-preview": controller.askFilesFolder(sizeNote: arg.isEmpty ? "" : arg)
        case "chooser-preview": controller.showChooser(sizeNote: arg)
        case "install-ready-preview": controller.showInstallReady()
        case "click-footer-button": controller.footerButton?.performClick(nil)
        case "click-overlay-button":
            if let i = Int(arg), controller.buttons.indices.contains(i) { controller.buttons[i].performClick(nil) }
        case "window-size":
            let dims = arg.split(separator: "x").compactMap { Double($0) }
            if dims.count == 2 { controller.window?.setContentSize(NSSize(width: dims[0], height: dims[1])) }
        case "choose-this-mac-offline":
            // Simulate a Mac that can't reach the download feed.
            UserDefaults.standard.set("http://127.0.0.1:9/none.json", forKey: "osFeedURL"); addThisMac()
        case "install-file":
            // Same path as "Choose WizardOS File…" after the user picks a file.
            // Several files (parts) are separated by "|".
            let urls = arg.split(separator: "|").map { URL(fileURLWithPath: String($0)) }
            controller.showOverlay("Setting up Wizard on this Mac", "Checking \(urls.first?.lastPathComponent ?? "")…", progress: nil)
            controller.installer.install(from: urls)
        case "connect":
            var list = Store.backends.filter { $0.url != arg }
            list.append(Backend(kind: .remote, name: URL(string: arg)?.host ?? arg, url: arg))
            Store.backends = list; Store.activeIndex = list.count - 1; rebuildWizardMenu(); controller.begin()
        case "switch": Store.activeIndex = Int(arg) ?? 0; rebuildWizardMenu(); controller.begin()
        case "eval":
            controller.web.evaluateJavaScript(arg) { r, e in
                let s = e.map { "ERROR \($0)" } ?? String(describing: r ?? "nil")
                try? s.write(toFile: "/tmp/wizard-mvp-qa-eval.txt", atomically: true, encoding: .utf8)
            }
        case "snapshot": snapshot(to: arg.isEmpty ? "/tmp/wizard-mvp-qa.png" : arg)
        // What each app pane reported about itself (App/WizardQAFrames.swift, try-wizard#468).
        case "frames": WizardQAFrames.shared.write(to: arg.isEmpty ? "/tmp/wizard-mvp-qa-frames.json" : arg)
        case "frames-clear": WizardQAFrames.shared.clear()
        case "search": WizardSearch.shared.show(); if !arg.isEmpty { WizardSearch.shared.field.stringValue = arg; WizardSearch.shared.filter() }
        case "search-open": WizardSearch.shared.openSelected()
        case "search-snapshot":
            let p = WizardSearch.shared.panel
            if let v = p.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: arg.isEmpty ? "/tmp/wizard-mvp-qa-search.png" : arg))
            }
        case "wizard-key": // simulate the physical key path: down, optional chord letter, up
            WizardKey.shared.handle(id: 1, pressed: true)
            if let c = arg.first {
                let id = UInt32(100 + (Array(WizardBindings.keyCodes.keys).firstIndex(of: c) ?? 0))
                WizardKey.shared.handle(id: id, pressed: true)
            }
            WizardKey.shared.handle(id: 1, pressed: false)
        case "close-window": controller.window?.performClose(nil)
        case "show-window": showMainWindow()
        case "command-q-repeat": guardedQuit(isRepeat: true)
        case "command-q":
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                                           characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12) {
                let handled = NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
                try? String(handled).write(toFile: "/tmp/wizard-mvp-qa-command-q.txt", atomically: true, encoding: .utf8)
            }
        case "command-w":
            // Exercise the actual AppKit menu equivalent, not a direct call to the handler.
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                                           characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13) {
                let handled = NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
                try? String(handled).write(toFile: "/tmp/wizard-mvp-qa-command-w.txt", atomically: true, encoding: .utf8)
            }
        case "desktop-key":
            // QAHooks: enter AppKit's real event loop; currentEvent/repeat handling stay real.
            let spec = arg.split(separator: ",").map(String.init)
            let key = spec.first ?? "n", shift = spec.contains("shift"), repeatKey = spec.contains("repeat")
            let flags: NSEvent.ModifierFlags = spec.contains("option") ? [.option] : shift ? [.command, .shift] : [.command]
            let codes: [String: UInt16] = ["n": 45, "t": 17, "w": 13, "f": 3, "[": 33, "]": 30, "up": 126, "down": 125, "left": 123, "right": 124]
            let chars = ["up": "\u{F700}", "down": "\u{F701}", "left": "\u{F702}", "right": "\u{F703}"][key] ?? (shift ? key.uppercased() : key)
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                                           characters: chars, charactersIgnoringModifiers: chars,
                                           isARepeat: repeatKey, keyCode: codes[key] ?? 45) {
                NSApp.postEvent(event, atStart: false)
                try? "posted".write(toFile: "/tmp/wizard-qa-desktop-key.txt", atomically: true, encoding: .utf8)
            }
        case "ux-state":
            controller.uxState { ux in
                let s: [String: Any] = ["wizardUX": ux ?? NSNull(), "url": self.controller.web.url?.absoluteString ?? "",
                                        "home": self.controller.homeURL?.absoluteString ?? ""]
                if let d = try? JSONSerialization.data(withJSONObject: s, options: .prettyPrinted) { try? d.write(to: URL(fileURLWithPath: "/tmp/wizard-mvp-qa-ux.json")) }
            }
        case "ux-open": openView(arg)
        case "ux-dictation":
            controller.uxSend("wizard:dictation", ["text": arg]) { r in try? (r ?? "nil").write(toFile: "/tmp/wizard-mvp-qa-dictation.txt", atomically: true, encoding: .utf8) }
        case "meeting-new": recordNew(title: arg.isEmpty ? "QA meeting" : arg, eventId: nil)
        case "meeting-stop": MeetingRecorder.shared.stop(finalize: true) { s in
            if let d = try? JSONSerialization.data(withJSONObject: s, options: .prettyPrinted) { try? d.write(to: URL(fileURLWithPath: "/tmp/wizard-mvp-qa-meeting-stop.json")) } }
        case "meeting-note": MeetingRecorder.shared.addNote(arg)
        case "meeting-expand": RecorderPanel.shared.expand()
        case "meeting-prompt": CallDetector.shared.prompt(arg.isEmpty ? "Call in Zoom" : arg, eventId: nil)
        case "meeting-prompt-record": CallPrompt.shared.record()
        case "voice-tap": VoiceKeys.shared.tap(arg == "cmd" ? VoiceKeys.rightCommand : VoiceKeys.rightOption)
        case "voice-enable": VoiceKeys.enabled = arg != "off"; VoiceKeys.shared.install(prompt: false)
        case "voice-default":
            UserDefaults.standard.removeObject(forKey: "VoiceKeys"); VoiceKeys.shared.install(prompt: false)
        case "voice-local-fixture":
            if let url = URL(string: arg) { controller.qaConnectLocalVoice(url) }
        case "voice-production-origin": controller.qaConnectProductionLocal()
        case "update-admission":
            controller.admitUpdateRestart { admitted in
                let result: [String: Any] = ["admitted": admitted, "trustedDocument": self.controller.isTrustedDocument, "url": self.controller.web.url?.absoluteString ?? ""]
                if let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
                    try? data.write(to: URL(fileURLWithPath: "/tmp/wizard-mvp-qa-admission.json"))
                }
            }
        case "update-unfreeze": controller.setUpdateFrozen(false)
        case "voice-footer-snapshot": controller.qaSnapshotVoiceFooter(to: arg)
        case "native-authority-state":
            let c = controller!
            let s: [String: Any] = ["trustedDocument": c.isTrustedDocument, "nativeControlURL": c.nativeControlURL?.absoluteString ?? "",
                                   "messages": NativeBridge.shared.qaMessages, "media": c.qaMedia,
                                   "header": NSStringFromRect(c.dragView.header), "controls": c.dragView.controls.map(NSStringFromRect),
                                   "dragCount": c.dragView.dragCount, "windowNumber": c.window?.windowNumber ?? 0,
                                   "frame": NSStringFromRect(c.window?.frame ?? .zero)]
            if let d = try? JSONSerialization.data(withJSONObject: s, options: .prettyPrinted) {
                try? d.write(to: URL(fileURLWithPath: "/tmp/wizard-mvp-qa-authority.json"))
            }
        case "native-mouse":
            // Viewport x/y followed by window movement dx/dy. Dispatch to the
            // actual window via NSApplication, never call the drag view directly.
            let a = arg.split(separator: " ").compactMap { Double($0) }
            guard a.count == 4, let w = controller.window else { return }
            // Arrange real native focus before dispatch; no DOM click or direct
            // production drag call is used by this hook.
            w.makeKeyAndOrderFront(nil); w.makeKey(); NSApp.activate(ignoringOtherApps: true)
            let p = controller.dragView.convert(NSPoint(x: a[0], y: a[1]), to: nil)
            let hit = controller.dragView.hitTest(controller.dragView.convert(NSPoint(x: a[0], y: a[1]), to: controller.dragView.superview))
            NSLog("QA native mouse: viewport=(%.1f,%.1f), window=(%.1f,%.1f), dragHit=%@, key=%d", a[0], a[1], p.x, p.y, String(describing: hit), w.isKeyWindow ? 1 : 0)
            let base = ProcessInfo.processInfo.systemUptime
            func event(_ type: NSEvent.EventType, _ point: NSPoint, _ offset: Double) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: base + offset,
                                   windowNumber: w.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
            }
            if let e = event(.leftMouseDragged, NSPoint(x: p.x+a[2], y: p.y+a[3]), 0.1), a[2] != 0 || a[3] != 0 { NSApp.postEvent(e, atStart: false) }
            if let e = event(.leftMouseUp, NSPoint(x: p.x+a[2], y: p.y+a[3]), 0.2) { NSApp.postEvent(e, atStart: false) }
            if let e = event(.leftMouseDown, p, 0) { NSApp.sendEvent(e) }
        case "voice-native-event":
            // Send real NSEvents through NSApplication, including its installed
            // local monitor. Deliberately NOT VoiceKeys.tap/event or a DOM key.
            let base = ProcessInfo.processInfo.systemUptime
            for spec in arg.split(separator: ";") {
                let a = spec.split(separator: " ").map(String.init)
                guard a.count == 4, let code = UInt16(a[1]), let raw = UInt(a[2]), let offset = Double(a[3]) else { return }
                let type: NSEvent.EventType = a[0] == "key" ? .keyDown : .flagsChanged
                if let event = NSEvent.keyEvent(with: type, location: .zero,
                        modifierFlags: NSEvent.ModifierFlags(rawValue: raw), timestamp: base + offset,
                        windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                        characters: type == .keyDown ? "c" : "", charactersIgnoringModifiers: type == .keyDown ? "c" : "",
                        isARepeat: false, keyCode: code) { NSApp.sendEvent(event) }
            }
        case "panel-snapshot":
            // panel-snapshot <recorder|prompt|hud> <png>
            let a = arg.split(separator: " ", maxSplits: 1).map(String.init)
            let p: NSPanel = a.first == "quit" ? quitHint : a.first == "prompt" ? CallPrompt.shared.panel : a.first == "hud" ? VoiceHUD.shared.panel : RecorderPanel.shared.panel
            if let v = p.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: a.count > 1 ? a[1] : "/tmp/wizard-mvp-qa-panel.png"))
            }
        case "meeting-state":
            var s: [String: Any] = MeetingRecorder.shared.status()
            s["recorderVisible"] = RecorderPanel.shared.panel.isVisible
            s["detector"] = CallDetector.shared.state
            s["voice"] = VoiceKeys.shared.state
            s["hudVisible"] = VoiceHUD.shared.panel.isVisible
            s["spoolPending"] = MeetingSpool.shared.pendingTotal
            s["micAuth"] = AVCaptureDevice.authorizationStatus(for: .audio).rawValue
            s["url"] = controller.web.url?.absoluteString ?? ""
            if let d = try? JSONSerialization.data(withJSONObject: s, options: .prettyPrinted) {
                try? d.write(to: URL(fileURLWithPath: "/tmp/wizard-mvp-qa-meeting.json"))
            }
        case "brand-state":
            let image = statusMenu.item.button?.image
            let s: [String: Any] = ["menuTemplate": image?.isTemplate ?? false,
                "menuSize": NSStringFromSize(image?.size ?? .zero),
                "brandAsset": "wizard-mark-white.png",
                "overlayBrand": controller.stack.arrangedSubviews.contains { $0.identifier?.rawValue == "wizard-brand-hat" },
                "bundle": Bundle.main.bundlePath]
            if let d = try? JSONSerialization.data(withJSONObject: s, options: .prettyPrinted) {
                try? d.write(to: URL(fileURLWithPath: arg.isEmpty ? "/tmp/wizard-mvp-qa-brand.json" : arg))
            }
        case "keys-state":
            let s: [String: Any] = [
                "triggerRegistered": WizardKey.shared.registered, "capsRemapActive": CapsLockRemap.active,
                "bindings": WizardBindings.current.map { "\($0.key)=\($0.open ?? "")" },
                "searchVisible": WizardSearch.shared.panel.isVisible,
                "searchResults": WizardSearch.shared.results.prefix(8).map { $0.title },
                "statusMenu": statusMenu.titles(), "statusItemVisible": statusMenu.item.isVisible,
                "activationPolicy": NSApp.activationPolicy().rawValue, "windowVisible": controller.window?.isVisible ?? false,
                "windowKey": controller.window?.isKeyWindow ?? false, "overlayHidden": controller.overlay.isHidden,
                "quitHintVisible": quitHint.isVisible, "quitArmed": quitDeadline > ProcessInfo.processInfo.systemUptime,
                "url": controller.web.url?.absoluteString ?? ""]
            if let d = try? JSONSerialization.data(withJSONObject: s, options: .prettyPrinted) {
                try? d.write(to: URL(fileURLWithPath: "/tmp/wizard-mvp-qa-keys.json"))
            }
        case "state":
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            let s: [String: Any] = ["overlayHidden": controller.overlay.isHidden, "title": controller.title.stringValue,
                                    "subtitle": controller.subtitle.stringValue, "url": controller.web.url?.absoluteString ?? "",
                                    "subtitleLinesLimit": controller.subtitle.maximumNumberOfLines,
                                    "subtitleHeight": controller.subtitle.bounds.height,
                                    "subtitleRequiredHeight": controller.subtitle.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: controller.subtitle.bounds.width, height: 10000)).height ?? 0,
                                    "subtitleWidth": controller.subtitle.bounds.width,
                                    "overlayNote": controller.note.superview == nil ? "" : controller.note.stringValue,
                                    "overlayFooter": controller.footer.map { f in f.arrangedSubviews.map { ($0 as? NSTextField)?.stringValue ?? ($0 as? NSButton)?.title ?? "" } } ?? [],
                                    "defaultButton": controller.buttons.first(where: { $0.keyEquivalent == "\r" })?.title ?? "",
                                    "defaultFilesFolder": WizardShared.defaultFilesFolder.path,
                                    "selectedFilesFolder": WizardShared.filesFolder?.path ?? "",
                                    "activeFilesFolder": WizardShared.activeSharedFolder?.path ?? "",
                                    "overlayButtons": controller.buttons.map { b -> [String: Any] in
                                        let doc = self.controller.stack.superview!
                                        let r = b.convert(b.bounds, to: doc)
                                        return ["title": b.title, "visible": !b.isHiddenOrHasHiddenAncestor,
                                                "width": r.width, "height": r.height,
                                                "withinDocument": doc.bounds.insetBy(dx: -1, dy: -1).contains(r)]
                                    },
                                    "loadedAt": controller.loadedAt?.timeIntervalSince1970 ?? 0,
                                    "frame": NSStringFromRect(controller.window?.frame ?? .zero),
                                    "localVoice": controller.localVoiceQAState,
                                    "updateNotice": WizardUpdater.shared.view.qaState,
                                    "encryptionNotice": WizardEncryptionNotice.shared.card.qaState,
                                    "webTop": controller.web.superview.map { $0.bounds.maxY - controller.web.frame.maxY } ?? 0,
                                    "backends": Store.backends.map { $0.name }, "active": Store.activeIndex]
            if let d = try? JSONSerialization.data(withJSONObject: s, options: .prettyPrinted) {
                try? d.write(to: URL(fileURLWithPath: "/tmp/wizard-mvp-qa-state.json"))
            }
        default: break
        }
    }

    func snapshot(to path: String) {
        let write: (NSImage) -> Void = { img in
            guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: URL(fileURLWithPath: path))
        }
        if controller.overlay.isHidden {
            controller.web.takeSnapshot(with: nil) { img, _ in if let img { write(img) } }
        } else if let v = controller.window?.contentView {
            v.layoutSubtreeIfNeeded()
            // PDF drawing captures AppKit text/scroll content even when an SSH
            // session leaves the composited window occluded on the host display.
            // Draw with the window's (dark) appearance: without it the buttons' white labels land on light
            // bezels and the capture shows blank buttons (try-wizard#177).
            var pdf = Data()
            v.effectiveAppearance.performAsCurrentDrawingAppearance { pdf = v.dataWithPDF(inside: v.bounds) }
            if let img = NSImage(data: pdf) { write(img) }
        }
    }

    /// ⌘W closes a window managed inside Wizard UX; the host window stays open at its root.
    /// Other native windows keep their normal Close behavior. The red window button is unchanged.
    @objc func closeWizardApp(_ sender: Any?) {
        if let key = NSApp.keyWindow, key !== controller.window { key.performClose(sender); return }
        dispatchDesktopKey("w", "KeyW")
    }

    // Native menus own the shortcuts, even when an iframe has keyboard focus.
    func dispatchDesktopKey(_ key: String, _ code: String, shift: Bool = false, option: Bool = false) {
        guard controller.overlay.isHidden, controller.window?.attachedSheet == nil else { return }
        if let e = NSApp.currentEvent, e.type == .keyDown, e.isARepeat { return }
        let event: [String: Any] = ["key": key, "code": code, "metaKey": !option, "altKey": option, "shiftKey": shift,
                                  "bubbles": true, "cancelable": true]
        guard let data = try? JSONSerialization.data(withJSONObject: event), let json = String(data: data, encoding: .utf8) else { return }
        controller.web.evaluateJavaScript("window.dispatchEvent(new KeyboardEvent('keydown', \(json)))")
    }
    @objc func selectWizardWorkspace(_ sender: NSMenuItem) {
        guard (1...9).contains(sender.tag) else { return }
        dispatchDesktopKey("\(sender.tag)", "Digit\(sender.tag)", option: true)
    }
    @objc func moveWizardAppToWorkspace(_ sender: NSMenuItem) {
        guard (2...9).contains(sender.tag) else { return }
        dispatchDesktopKey("\(sender.tag)", "Digit\(sender.tag)", shift: true, option: true)
    }
    @objc func newWizardChat(_ sender: Any?) { dispatchDesktopKey("n", "KeyN") }
    @objc func newWizardVoiceChat(_ sender: Any?) { dispatchDesktopKey("N", "KeyN", shift: true) }
    @objc func newWizardDesktop(_ sender: Any?) { dispatchDesktopKey("t", "KeyT") }
    @objc func previousWizardDesktop(_ sender: Any?) { dispatchDesktopKey("[", "BracketLeft", shift: true) }
    @objc func nextWizardDesktop(_ sender: Any?) { dispatchDesktopKey("]", "BracketRight", shift: true) }

    @objc func fullWizardApp(_ sender: Any?) { dispatchDesktopKey("f", "KeyF") }
    @objc func focusWizardAppUp(_ sender: Any?) { dispatchDesktopKey("ArrowUp", "ArrowUp") }
    @objc func focusWizardAppDown(_ sender: Any?) { dispatchDesktopKey("ArrowDown", "ArrowDown") }
    @objc func focusWizardAppLeft(_ sender: Any?) { dispatchDesktopKey("ArrowLeft", "ArrowLeft") }
    @objc func focusWizardAppRight(_ sender: Any?) { dispatchDesktopKey("ArrowRight", "ArrowRight") }
    @objc func previousWizardChat(_ sender: Any?) { dispatchDesktopKey("ArrowUp", "ArrowUp", option: true) }
    @objc func nextWizardChat(_ sender: Any?) { dispatchDesktopKey("ArrowDown", "ArrowDown", option: true) }

    func installQuitGuard() {
        quitKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isQuit = event.charactersIgnoringModifiers?.lowercased() == "q" && mods.contains(.command)
                && !mods.contains(.option) && !mods.contains(.control) && !mods.contains(.shift)
            if isQuit && event.isARepeat { return nil } // Holding Q is never a second press.
            if !isQuit { self?.clearQuitConfirmation() }
            return event
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.clearQuitConfirmation()
        }
    }

    func clearQuitConfirmation() {
        quitDeadline = 0; quitTimer?.invalidate(); quitTimer = nil; quitHint.orderOut(nil)
    }

    @objc func requestGuardedQuit(_ sender: Any?) {
        // AppKit also invokes menu actions with mouse/KitDefined events, which cannot read isARepeat.
        let repeatKey = NSApp.currentEvent.map { $0.type == .keyDown && $0.isARepeat } ?? false
        guardedQuit(isRepeat: repeatKey)
    }

    func guardedQuit(isRepeat: Bool) {
        guard !isRepeat else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if quitDeadline > now { clearQuitConfirmation(); NSApp.terminate(nil); return }
        quitDeadline = now + 2
        quitTimer?.invalidate()
        let frame = controller.window?.frame ?? NSScreen.main?.visibleFrame ?? .zero
        quitHint.setFrameOrigin(NSPoint(x: frame.midX - 170, y: frame.midY - 29))
        quitHint.orderFrontRegardless()
        quitTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in self?.clearQuitConfirmation() }
    }

    @MainActor @objc func reload() {
        if let app = WizardAppWindows.shared.keyWindow { app.reload(); return }
        controller.begin()
    }

    @objc func zoomWizardIn(_ sender: Any?) { setWizardZoom(WizardZoom.step(from: controller.web.pageZoom, by: 1)) }
    @objc func zoomWizardOut(_ sender: Any?) { setWizardZoom(WizardZoom.step(from: controller.web.pageZoom, by: -1)) }
    @objc func zoomWizardReset(_ sender: Any?) { setWizardZoom(1) }
    func setWizardZoom(_ zoom: CGFloat) {
        controller.web.pageZoom = zoom
        WizardZoom.saved = zoom
        controller.publishTitleBarInset()
    }
    @objc func switchBackend(_ sender: NSMenuItem) { Store.activeIndex = sender.tag; rebuildWizardMenu(); controller.begin() }
    @objc func installFromFile() {
        var list = Store.backends.filter { $0.kind != .thisMac }
        list.insert(Backend(kind: .thisMac, name: "This Mac", url: WizardShared.localSetupURL.absoluteString), at: 0)
        Store.backends = list; Store.activeIndex = 0; rebuildWizardMenu()
        controller.chooseOSFile()
    }
    @objc func addThisMac() { controller.chooseThisMac(); rebuildWizardMenu() }
    @objc func addRemote() { controller.chooseRemote(); rebuildWizardMenu() }
    /// Backs up the Hermes on this Mac with its own `hermes backup` and makes it the agent in WizardOS on this Mac
    /// (bundled wizard-bring-hermes posts it to the VM's front door). The Mac's Hermes is left as it is.
    @objc func bringHermes() {
        let alert = NSAlert()
        alert.messageText = "Bring your Hermes into Wizard?"
        alert.informativeText = "Wizard copies your Hermes from this Mac: its memory, skills, chats, settings and " +
            "sign-ins. From then on it is your agent in Wizard and works inside \(WizardOSName.text), away from your Mac's files.\n\n" +
            "Your Hermes on this Mac isn't changed. In Wizard, its messaging (like Telegram) starts off and its " +
            "scheduled jobs start paused, so the two copies never double up. Wizard's current agent is saved, so you " +
            "can switch back."
        alert.addButton(withTitle: "Bring It In"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,
              let tool = Bundle.main.url(forResource: "wizard-bring-hermes", withExtension: nil, subdirectory: "bring-hermes") else { return }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [tool.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        p.environment = env
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        p.terminationHandler = { proc in
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let line = text.split(separator: "\n").last.map(String.init) ?? ""
            let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            DispatchQueue.main.async {
                let done = NSAlert()
                var askedToConnect = false
                if proc.terminationStatus == 0, obj?["ok"] as? Bool == true {
                    let paused = (obj?["paused_jobs"] as? [Any])?.count ?? 0
                    let off = (obj?["disabled_messaging"] as? [String]) ?? []
                    done.messageText = "Your Hermes is now your agent in Wizard"
                    var notes = ["It remembers what it knew and can search its past chats."]
                    if !off.isEmpty { notes.append("Messaging is off here (\(off.joined(separator: ", "))).") }
                    if paused > 0 { notes.append("\(paused) scheduled job\(paused == 1 ? " is" : "s are") paused here.") }
                    if WizardImportConnectPrompt.needed(obj) {
                        askedToConnect = true
                        done.messageText = WizardImportConnectPrompt.title
                        notes.insert(WizardImportConnectPrompt.line, at: 0)
                        for (label, _) in WizardImportConnectPrompt.choices { done.addButton(withTitle: label) }
                        done.addButton(withTitle: "Later")
                    }
                    done.informativeText = notes.joined(separator: " ")
                } else {
                    done.messageText = "Wizard couldn't bring your Hermes in"
                    done.informativeText = (obj?["detail"] as? String) ?? (obj?["error"] as? String) ?? String(text.suffix(300))
                }
                let response = done.runModal()
                let choice = askedToConnect ? WizardImportConnectPrompt.appId(for: response) : nil
                self.controller.begin()
                if let appId = choice { self.openWizardAppWhenReady(appId) }
            }
        }
        do { try p.run() } catch { NSLog("Wizard: wizard-bring-hermes failed to start: \(error)") }
    }

    /// Opens an app in Wizard UX once the reloaded window has the shell again (begin() reloads it after an import).
    func openWizardAppWhenReady(_ appId: String, tries: Int = 30) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.controller.uxState { ux in
                if ux == nil {
                    if tries > 0 { self.openWizardAppWhenReady(appId, tries: tries - 1) }
                    return
                }
                self.controller.web.evaluateJavaScript(WizardImportConnectPrompt.openScript(appId))
            }
        }
    }

    @objc func restartLocal() { HostControl.send("restart"); DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.controller.begin() } }
    @objc func showFilesFolder() {
        // Only a connected share is opened; an older build's automatic Documents share is never touched (#109).
        if let f = WizardShared.activeSharedFolder { NSWorkspace.shared.open(f) } else { controller.askFilesFolder() }
    }
    /// First run uses ~/Wizard without asking (Jan, 21 Dec 2026); the folder screen stays here.
    @objc func changeFilesFolder() { controller.askFilesFolder() }
}

let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.regular)
app.run()
