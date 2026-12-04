import Foundation

/// "Bring what your old AI knows" in Mac setup: what this Mac has from Hermes and Claude Code, and packing it into
/// the owner's Wizard files folder (Inbox) so the Importer app in WizardOS can read it as History.
///
/// Only an allowlist is packed: chats, memories, instructions and skills. Sign-ins, keys and settings
/// (`.env`, `auth.json`, `config.yaml`, `.credentials.json`, `settings.json`, plugins) never leave the Mac, so they
/// never reach the VM or the shared folder. Databases are copied with SQLite's own backup (`/usr/bin/sqlite3`), so a
/// Hermes that is running keeps working and the copy is consistent. The zip is made with `/usr/bin/zip`, which every
/// macOS has (no Python). Pure planning lives here so Tests/BringFromMac checks the allowlist without a VM.
enum WizardBringFromMac {
    static let sources = ["hermes", "claude-code"]

    struct Found: Equatable {
        var id: String
        var label: String
        var chats = 0
        var skills = 0
        var memories = 0
        var projects = 0
        var bytes: Int64 = 0

        var json: [String: Any] {
            ["id": id, "label": label, "chats": chats, "skills": skills, "memories": memories,
             "projects": projects, "bytes": NSNumber(value: bytes)]
        }
    }

    /// One file going into the zip: its path inside the zip, where it is on the Mac, and whether it is an SQLite
    /// database (copied with the backup API, never read raw while its owner may be writing).
    struct Entry: Equatable {
        var rel: String
        var source: URL
        var sqlite: Bool
        var size: Int64
    }

    static func folder(_ id: String, home: URL) -> URL {
        home.appendingPathComponent(id == "hermes" ? ".hermes" : ".claude", isDirectory: true)
    }

    static func zipName(_ id: String) -> String { id == "hermes" ? "Hermes on this Mac.zip" : "Claude Code on this Mac.zip" }

    static func label(_ id: String) -> String { id == "hermes" ? "Hermes" : "Claude Code" }

    // Skills are text the old agent read. Only text files come along, never a skill's own secrets or environments.
    static let skillExtensions: Set<String> = ["md", "txt", "py", "sh", "js", "mjs", "cjs", "ts", "yaml", "yml", "toml"]
    static let skippedDirs: Set<String> = ["node_modules", "venv", "__pycache__", "dist", "build", "site-packages"]
    static let maxSkillFile: Int64 = 1 << 20
    static let secretName = try! NSRegularExpression(pattern: "(credential|secret|token|password|auth|\\.pem$|\\.key$|\\.p12$|id_rsa|id_ed25519)",
                                                      options: [.caseInsensitive])

    static func looksSecret(_ name: String) -> Bool {
        secretName.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    /// Regular files under `dir` (no symlinks followed out of it, no hidden files or folders), as (relative path, url, size).
    static func files(under dir: URL, root: URL) -> [(String, URL, Int64)] {
        let fm = FileManager.default
        var out: [(String, URL, Int64)] = []
        guard let walk = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                                       options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        let base = root.standardizedFileURL.path.hasSuffix("/") ? root.standardizedFileURL.path : root.standardizedFileURL.path + "/"
        for case let url as URL in walk {
            guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]) else { continue }
            if v.isDirectory == true, skippedDirs.contains(url.lastPathComponent) { walk.skipDescendants(); continue }
            guard v.isRegularFile == true, v.isSymbolicLink != true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(base) else { continue }
            out.append((String(path.dropFirst(base.count)), url, Int64(v.fileSize ?? 0)))
        }
        return out.sorted { $0.0 < $1.0 }
    }

    static func isFile(_ url: URL) -> Int64? {
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              v.isRegularFile == true, v.isSymbolicLink != true else { return nil }
        return Int64(v.fileSize ?? 0)
    }

    static func skillFiles(_ skills: URL, root: URL) -> [Entry] {
        files(under: skills, root: root).compactMap { rel, url, size in
            let name = url.lastPathComponent
            guard size <= maxSkillFile, skillExtensions.contains(url.pathExtension.lowercased()), !looksSecret(name) else { return nil }
            return Entry(rel: rel, source: url, sqlite: false, size: size)
        }
    }

    /// Everything that comes along from one source, and nothing else.
    static func plan(_ id: String, home: URL) -> [Entry] {
        let root = folder(id, home: home)
        var out: [Entry] = []
        func add(_ rel: String, sqlite: Bool = false) {
            let url = root.appendingPathComponent(rel)
            if let size = isFile(url) { out.append(Entry(rel: rel, source: url, sqlite: sqlite, size: size)) }
        }
        if id == "hermes" {
            add("state.db", sqlite: true)
            add("memory_store.db", sqlite: true)
            add("SOUL.md")
            add("cron/jobs.json")
            for (rel, url, size) in files(under: root.appendingPathComponent("memories", isDirectory: true), root: root)
            where size <= maxSkillFile && !looksSecret(url.lastPathComponent) {
                out.append(Entry(rel: rel, source: url, sqlite: false, size: size))
            }
            out += skillFiles(root.appendingPathComponent("skills", isDirectory: true), root: root)
        } else if id == "claude-code" {
            add("CLAUDE.md")
            for (rel, url, size) in files(under: root.appendingPathComponent("rules", isDirectory: true), root: root)
            where url.pathExtension.lowercased() == "md" && size <= maxSkillFile {
                out.append(Entry(rel: rel, source: url, sqlite: false, size: size))
            }
            for (rel, url, size) in files(under: root.appendingPathComponent("projects", isDirectory: true), root: root) {
                let parts = rel.split(separator: "/")
                // projects/<project>/<session>.jsonl and projects/<project>/memory/<note>.md, nothing deeper.
                if parts.count == 3, url.pathExtension == "jsonl" {
                    out.append(Entry(rel: rel, source: url, sqlite: false, size: size))
                } else if parts.count == 4, parts[2] == "memory", url.pathExtension.lowercased() == "md", size <= maxSkillFile {
                    out.append(Entry(rel: rel, source: url, sqlite: false, size: size))
                }
            }
            for dir in ["commands", "agents"] {
                for (rel, url, size) in files(under: root.appendingPathComponent(dir, isDirectory: true), root: root)
                where url.pathExtension.lowercased() == "md" && size <= maxSkillFile {
                    out.append(Entry(rel: rel, source: url, sqlite: false, size: size))
                }
            }
            out += skillFiles(root.appendingPathComponent("skills", isDirectory: true), root: root)
        }
        return out
    }

    /// What this Mac has, for the setup step's "Found on this Mac" rows. Counts only; nothing is read beyond names,
    /// sizes and (for Hermes) the number of chats in its database. A source with nothing worth bringing is left out.
    static func scan(home: URL, chatCount: (URL) -> Int?) -> [Found] {
        var out: [Found] = []
        for id in sources {
            let entries = plan(id, home: home)
            guard !entries.isEmpty else { continue }
            var f = Found(id: id, label: label(id))
            f.bytes = entries.reduce(0) { $0 + $1.size }
            if id == "hermes" {
                f.chats = entries.first(where: { $0.rel == "state.db" }).flatMap { chatCount($0.source) } ?? 0
                f.skills = entries.filter { $0.rel.hasPrefix("skills/") && $0.source.lastPathComponent == "SKILL.md" }.count
                f.memories = entries.filter { $0.rel.hasPrefix("memories/") }.count
                guard f.chats > 0 || f.skills > 0 || f.memories > 0 else { continue }
            } else {
                let sessions = entries.filter { $0.rel.hasPrefix("projects/") && $0.rel.hasSuffix(".jsonl") }
                f.chats = sessions.count
                f.projects = Set(sessions.map { $0.rel.split(separator: "/")[1] }).count
                f.skills = entries.filter { ($0.rel.hasPrefix("skills/") && $0.source.lastPathComponent == "SKILL.md")
                    || $0.rel.hasPrefix("commands/") || $0.rel.hasPrefix("agents/") }.count
                f.memories = entries.filter { $0.rel == "CLAUDE.md" || $0.rel.hasPrefix("rules/") || $0.rel.contains("/memory/") }.count
                guard f.chats > 0 || f.skills > 0 || f.memories > 0 else { continue }
            }
            out.append(f)
        }
        return out
    }

    /// Room to keep on the Mac's disk after packing: WizardOS stops itself when the Mac runs almost out of space.
    static let reserveBytes: Int64 = 3 << 30

    enum PackError: Error, Equatable {
        case nothing
        case noRoom(need: Int64)
        case failed(String)

        var plain: String {
            switch self {
            case .nothing: return "There was nothing to bring from this Mac."
            case .noRoom(let need):
                return "Your Mac needs about \(ByteCountFormatter.string(fromByteCount: need, countStyle: .file)) more free space to bring this in."
            case .failed: return "Copying from your Mac didn't work. Try again."
            }
        }
    }

    /// Lay out one source in `work` (links to the original files, SQLite copies for databases) and zip it into
    /// `inbox/<zipName>`. The zip appears under its final name only once it is complete.
    static func pack(_ id: String, home: URL, inbox: URL, work: URL, freeBytes: Int64?,
                     run: (String, [String], URL) -> (Int32, String)) throws -> URL {
        let entries = plan(id, home: home)
        guard !entries.isEmpty else { throw PackError.nothing }
        let total = entries.reduce(Int64(0)) { $0 + $1.size }
        // The database copies and the zip both take space; text compresses, so total*2 is a safe ceiling.
        let need = total * 2 + reserveBytes
        if let free = freeBytes, free < need { throw PackError.noRoom(need: need - free) }
        let fm = FileManager.default
        let stage = work.appendingPathComponent(id, isDirectory: true)
        try? fm.removeItem(at: stage)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        for e in entries {
            let dst = stage.appendingPathComponent(e.rel)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if e.sqlite {
                let (code, err) = run("/usr/bin/sqlite3", ["-readonly", e.source.path, ".backup '\(dst.path.replacingOccurrences(of: "'", with: "''"))'"], stage)
                if code != 0 { throw PackError.failed("sqlite3 \(e.rel): \(err)") }
            } else {
                try fm.createSymbolicLink(at: dst, withDestinationURL: e.source)
            }
        }
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let final = inbox.appendingPathComponent(zipName(id))
        let partial = work.appendingPathComponent(".\(id).zip.partial")
        try? fm.removeItem(at: partial)
        // zip follows the links (it stores the files' contents), -X leaves out macOS extra attributes.
        let (code, err) = run("/usr/bin/zip", ["-q", "-r", "-X", partial.path, "."], stage)
        if code != 0 { try? fm.removeItem(at: partial); throw PackError.failed("zip: \(err)") }
        if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
        // The work folder and the files folder may be on different volumes: copy, then remove the partial.
        do { try fm.moveItem(at: partial, to: final) } catch {
            try fm.copyItem(at: partial, to: final); try? fm.removeItem(at: partial)
        }
        return final
    }

    /// Run a tool and wait, returning its exit code and the end of its error output.
    static func runTool(_ tool: String, _ args: [String], _ cwd: URL) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = cwd
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return (127, "\(error)") }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(String(data: data, encoding: .utf8)?.suffix(300) ?? ""))
    }

    static func hermesChats(_ db: URL) -> Int? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = ["-readonly", db.path, "SELECT count(*) FROM sessions WHERE parent_session_id IS NULL"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return Int(String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }
}

/// The one packing job the Host runs for setup at a time. The guest asks over the vsock bridge (port 9101):
/// `bring-scan`, `bring-pack <id,id>`, `bring-status`, `bring-clean`. Replies are one JSON line.
final class WizardBringJob {
    private let lock = NSLock()
    private var state: [String: Any] = ["state": "idle"]
    private var made: [URL] = []
    let home: URL
    let work: URL
    let inbox: () -> URL?

    init(home: URL, work: URL, inbox: @escaping () -> URL?) {
        self.home = home; self.work = work; self.inbox = inbox
    }

    func reply(_ line: String) -> String {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        switch parts.first ?? "" {
        case "bring-scan":
            let found = inbox() == nil ? [] : WizardBringFromMac.scan(home: home, chatCount: WizardBringFromMac.hermesChats)
            return json(["ok": true, "shared": inbox() != nil, "found": found.map { $0.json }])
        case "bring-status":
            lock.lock(); defer { lock.unlock() }
            return json(state)
        case "bring-pack":
            let ids = (parts.count > 1 ? parts[1] : "").split(separator: ",").map(String.init)
                .filter { WizardBringFromMac.sources.contains($0) }
            guard !ids.isEmpty, let inbox = inbox() else { return json(["ok": false, "error": "nothing"]) }
            lock.lock()
            if state["state"] as? String == "packing" { lock.unlock(); return json(["ok": false, "error": "busy"]) }
            state = ["state": "packing", "ids": ids, "done": [String]()]
            lock.unlock()
            DispatchQueue.global(qos: .utility).async { self.pack(ids, inbox: inbox) }
            return json(["ok": true, "state": "packing"])
        case "bring-clean":
            lock.lock()
            let files = made; made = []
            if state["state"] as? String != "packing" { state = ["state": "idle"] }
            lock.unlock()
            for f in files { try? FileManager.default.removeItem(at: f) }
            return json(["ok": true, "removed": files.count])
        default:
            return json(["ok": false, "error": "unknown"])
        }
    }

    private func pack(_ ids: [String], inbox: URL) {
        var done: [String] = []
        for id in ids {
            let free = (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage
            do {
                let url = try WizardBringFromMac.pack(id, home: home, inbox: inbox, work: work, freeBytes: free,
                                                       run: WizardBringFromMac.runTool)
                lock.lock(); made.append(url); done.append(url.lastPathComponent)
                state = ["state": "packing", "ids": ids, "done": done]; lock.unlock()
            } catch let e as WizardBringFromMac.PackError {
                if case .failed(let why) = e { NSLog("bring from Mac: %@", why) }
                lock.lock(); state = ["state": "failed", "ids": ids, "done": done, "error": e.plain]; lock.unlock()
                return
            } catch {
                NSLog("bring from Mac: %@", "\(error)")
                lock.lock(); state = ["state": "failed", "ids": ids, "done": done, "error": WizardBringFromMac.PackError.failed("").plain]; lock.unlock()
                return
            }
        }
        lock.lock(); state = ["state": "done", "ids": ids, "done": done]; lock.unlock()
    }

    private func json(_ o: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "{\"ok\":false}" }
        return s
    }
}
