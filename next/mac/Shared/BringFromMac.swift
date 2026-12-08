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

    /// One thing that comes along from a source, shown before anything is packed (try-wizard#373): a chat (its title
    /// and when it started), a skill the owner made, or a memory or instructions file.
    struct Item: Equatable {
        var kind: String
        var name: String
        var date: Double? = nil

        var json: [String: Any] {
            var o: [String: Any] = ["kind": kind, "name": name]
            if let date { o["date"] = NSNumber(value: date) }
            return o
        }
    }

    struct Found: Equatable {
        var id: String
        var label: String
        var chats = 0
        var skills = 0
        var memories = 0
        var projects = 0
        var bytes: Int64 = 0
        /// Where it is on this Mac ("~/.hermes") and when it was last used (seconds since 1970).
        var folder = ""
        var lastUsed: Double? = nil
        /// What comes along, newest chats first; `more` counts what didn't fit the list.
        var items: [Item] = []
        var more = 0
        /// Hermes' own skills (bundled with Hermes, unchanged): left out of every count, list and zip.
        var builtIn = 0
        /// Worth bringing: the owner's own material (3+ chats, a memory, SOUL.md, CLAUDE.md or a skill they made).
        /// Only these rows start ticked.
        var worth = false
        /// The ChatGPT or Claude app: chats live in the account, so the row leads to the provider's export instead.
        var app = false

        var json: [String: Any] {
            var o: [String: Any] = ["id": id, "label": label, "chats": chats, "skills": skills, "memories": memories,
                                    "projects": projects, "bytes": NSNumber(value: bytes), "folder": folder,
                                    "items": items.map { $0.json }, "more": more, "builtIn": builtIn, "worth": worth,
                                    "app": app]
            if let lastUsed { o["lastUsed"] = NSNumber(value: lastUsed) }
            return o
        }
    }

    /// The AI apps people use every day whose chats are kept in their account, not on the Mac. Found by bundle id in
    /// /Applications or ~/Applications; nothing inside them is read.
    static let apps: [(id: String, label: String, bundle: String)] = [
        ("chatgpt", "ChatGPT", "com.openai.chat"),
        ("claude", "Claude", "com.anthropic.claudefordesktop"),
    ]

    /// Where an app with this bundle id is installed, only if it is in /Applications or ~/Applications.
    static func inApplications(_ url: URL?, home: URL) -> URL? {
        guard let url else { return nil }
        let path = url.standardizedFileURL.path
        let mine = home.appendingPathComponent("Applications").standardizedFileURL.path + "/"
        return path.hasPrefix("/Applications/") || path.hasPrefix(mine) ? url : nil
    }

    /// Without Launch Services (tests, and a Host that can't ask it): the apps' usual names in those two folders.
    static func appByName(home: URL) -> (String) -> URL? {
        let names = ["com.openai.chat": "ChatGPT.app", "com.anthropic.claudefordesktop": "Claude.app"]
        return { bundle in
            guard let name = names[bundle] else { return nil }
            for dir in [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")] {
                let url = dir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
            return nil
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

    // ── Hermes' own skills (try-wizard#373) ──
    // Hermes copies its bundled skills into ~/.hermes/skills and records each in skills/.bundled_manifest as
    // "name:md5" (Hermes tools/skills_sync.py). A skill still matching that hash is Hermes' own, unchanged: WizardOS
    // has it already, so it is not counted, listed or packed. Edited or self-made skills are the owner's.

    static func bundledManifest(_ skills: URL) -> [String: String] {
        guard let text = try? String(contentsOf: skills.appendingPathComponent(".bundled_manifest"), encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for raw in text.replacingOccurrences(of: "\u{FEFF}", with: "").split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let hash = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
            if !hash.isEmpty { out[line[..<colon].trimmingCharacters(in: .whitespaces)] = hash }
        }
        return out
    }

    /// A skill's name as Hermes reads it: `name:` in the SKILL.md front matter, else its folder's name.
    static func skillName(_ skillMd: URL) -> String {
        let folder = skillMd.deletingLastPathComponent().lastPathComponent
        guard let text = try? String(contentsOf: skillMd, encoding: .utf8) else { return folder }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return folder }
        for line in lines.dropFirst() {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l == "---" { break }
            if l.hasPrefix("name:") {
                let v = l.dropFirst(5).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return v.isEmpty ? folder : v
            }
        }
        return folder
    }

    static let runtimeCacheDirs: Set<String> = ["__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache"]

    /// Hermes' `dir_hash`: MD5 over every file under `dir`, sorted by path, as its relative path then its bytes.
    /// `skipCache` leaves out Python's runtime caches the way newer Hermes versions do.
    static func dirHash(_ dir: URL, skipCache: Bool) -> String {
        let fm = FileManager.default
        let base = dir.standardizedFileURL.path.hasSuffix("/") ? dir.standardizedFileURL.path : dir.standardizedFileURL.path + "/"
        var files: [(parts: [String], rel: String, url: URL)] = []
        if let walk = fm.enumerator(at: dir, includingPropertiesForKeys: nil) {
            for case let url as URL in walk {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(base) else { continue }
                let rel = String(path.dropFirst(base.count))
                let parts = rel.split(separator: "/").map(String.init)
                if skipCache {
                    if parts.dropLast().contains(where: { runtimeCacheDirs.contains($0) }) { continue }
                    if ["pyc", "pyo"].contains(url.pathExtension),
                       fm.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("py").path) { continue }
                }
                files.append((parts, rel, url))
            }
        }
        // Python sorts paths part by part, by code point (UTF-8 byte order is the same order).
        files.sort { a, b in
            for (x, y) in zip(a.parts, b.parts) where x != y { return x.utf8.lexicographicallyPrecedes(y.utf8) }
            return a.parts.count < b.parts.count
        }
        var md5 = MD5()
        for f in files {
            md5.update(Array(f.rel.utf8))
            if let data = try? Data(contentsOf: f.url) { md5.update([UInt8](data)) }
        }
        return md5.hex()
    }

    /// The skills in a Hermes folder: the owner's own (folder relative to `root`, and name) and how many are
    /// Hermes' bundled ones, unchanged.
    static func hermesSkills(_ root: URL) -> (own: [(dir: String, name: String)], builtIn: Int) {
        let skills = root.appendingPathComponent("skills", isDirectory: true)
        let manifest = bundledManifest(skills)
        var own: [(dir: String, name: String)] = []
        var builtIn = 0
        for (rel, url, _) in files(under: skills, root: root) where url.lastPathComponent == "SKILL.md" {
            let dir = url.deletingLastPathComponent()
            let name = skillName(url)
            if let origin = manifest[name] ?? manifest[dir.lastPathComponent],
               dirHash(dir, skipCache: false) == origin || dirHash(dir, skipCache: true) == origin {
                builtIn += 1
                continue
            }
            own.append((String(rel.dropLast("/SKILL.md".count)), name))
        }
        return (own, builtIn)
    }

    /// Only the files inside the owner's own skills (a folder holding a SKILL.md), never Hermes' own.
    static func skillFiles(_ skills: URL, root: URL, own: [String]) -> [Entry] {
        let dirs = own.map { $0 + "/" }
        return files(under: skills, root: root).compactMap { rel, url, size in
            let name = url.lastPathComponent
            guard dirs.contains(where: { rel.hasPrefix($0) }) else { return nil }
            guard size <= maxSkillFile, skillExtensions.contains(url.pathExtension.lowercased()), !looksSecret(name) else { return nil }
            return Entry(rel: rel, source: url, sqlite: false, size: size)
        }
    }

    /// Hermes writes a default SOUL.md on first run (its own persona, or an older installer's commented template).
    /// That one carries nothing of the owner's, so it is not packed and doesn't make a Hermes worth bringing.
    static func isDefaultSoul(_ text: String) -> Bool {
        let t = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        if t.hasPrefix("# Hermes Agent Persona") {
            var rest = String(t.dropFirst("# Hermes Agent Persona".count))
            while let open = rest.range(of: "<!--"), let close = rest.range(of: "-->", range: open.upperBound..<rest.endIndex) {
                rest.removeSubrange(open.lowerBound..<close.upperBound)
            }
            return rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return t.hasPrefix("You are Hermes Agent") && t.contains("Nous Research") && !t.contains("\n") && t.count < 1200
    }

    static func hasText(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return !(String(data: data, encoding: .utf8) ?? "x").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
            let soul = root.appendingPathComponent("SOUL.md")
            if isFile(soul) != nil, !isDefaultSoul((try? String(contentsOf: soul, encoding: .utf8)) ?? "x") { add("SOUL.md") }
            add("cron/jobs.json")
            for (rel, url, size) in files(under: root.appendingPathComponent("memories", isDirectory: true), root: root)
            where size <= maxSkillFile && !looksSecret(url.lastPathComponent) && hasText(url) {
                out.append(Entry(rel: rel, source: url, sqlite: false, size: size))
            }
            out += skillFiles(root.appendingPathComponent("skills", isDirectory: true), root: root, own: hermesSkills(root).own.map { $0.dir })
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
            // Not Claude Code's skills, slash commands or sub-agents: the engine still installs those from a Claude Code
            // source as active skills (only a Hermes import keeps old skills as documents), and skills written for
            // another harness must never become active by themselves. They come along once Claude Code imports as
            // History too.
        }
        // Last gate for every source: no file whose name looks like a key, secret, token or password ever comes.
        return out.filter { !looksSecret(URL(fileURLWithPath: $0.rel).lastPathComponent) }
    }

    static func modified(_ url: URL) -> Double? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970
    }

    /// A Claude Code chat's title: its summary line, else the owner's first message (only the start of the file is read).
    static func claudeChatTitle(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let data = h.readData(ofLength: 256 << 10)
        var first: String?
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if o["type"] as? String == "summary", let t = o["summary"] as? String, !t.isEmpty { return short(t) }
            guard first == nil, o["type"] as? String == "user", o["isMeta"] as? Bool != true,
                  let m = o["message"] as? [String: Any] else { continue }
            var text = m["content"] as? String
            if text == nil, let parts = m["content"] as? [[String: Any]] {
                text = parts.first(where: { $0["type"] as? String == "text" })?["text"] as? String
            }
            if let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, !t.hasPrefix("<") { first = short(t) }
        }
        return first
    }

    static func short(_ text: String) -> String {
        let one = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return one.count > 80 ? String(one.prefix(79)) + "…" : one
    }

    static let maxListed = 50

    /// What this Mac has, for the setup step's "Found on this Mac" rows: the ChatGPT and Claude apps (looked up by
    /// bundle id, nothing inside read), then Hermes and Claude Code with where they are, when they were last used and
    /// what would come along. Names, sizes, dates, chat titles and skill names only; nothing is packed here.
    static func scan(home: URL, chatCount: (URL) -> Int?, chatList: (URL) -> [Item]? = { _ in nil },
                     appAt: (String) -> URL? = { _ in nil }) -> [Found] {
        var out: [Found] = []
        for app in apps {
            guard let url = inApplications(appAt(app.bundle), home: home) else { continue }
            var f = Found(id: app.id, label: app.label)
            f.app = true
            f.folder = tilde(url.deletingLastPathComponent(), home: home)
            out.append(f)
        }
        for id in sources {
            let entries = plan(id, home: home)
            let root = folder(id, home: home)
            var f = Found(id: id, label: label(id))
            f.folder = "~/" + root.lastPathComponent
            f.bytes = entries.reduce(0) { $0 + $1.size }
            var chats: [Item] = [], skills: [Item] = [], memories: [Item] = []
            var soul = false
            if id == "hermes" {
                let skillInfo = hermesSkills(root)
                f.builtIn = skillInfo.builtIn
                guard !entries.isEmpty || f.builtIn > 0 else { continue }
                if let db = entries.first(where: { $0.rel == "state.db" }) {
                    f.chats = chatCount(db.source) ?? 0
                    chats = chatList(db.source) ?? []
                }
                skills = skillInfo.own.map { Item(kind: "skill", name: $0.name) }.sorted { $0.name.lowercased() < $1.name.lowercased() }
                f.skills = skills.count
                memories = entries.filter { $0.rel.hasPrefix("memories/") }.map { Item(kind: "memory", name: String($0.rel.dropFirst("memories/".count))) }
                f.memories = memories.count
                soul = entries.contains { $0.rel == "SOUL.md" }
                if soul { memories.insert(Item(kind: "memory", name: "SOUL.md"), at: 0) }
                // Dates only (never contents) of the files Hermes touches as it runs, so a Hermes with nothing of the
                // owner's still says when it was last used.
                let touched = ["state.db", "state.db-wal", "SOUL.md", "config.yaml", "skills/.bundled_manifest"].map { root.appendingPathComponent($0) }
                f.lastUsed = (entries.map { $0.source } + touched).compactMap(modified).max()
                guard f.chats > 0 || f.skills > 0 || f.memories > 0 || soul || f.builtIn > 0 else { continue }
            } else {
                guard !entries.isEmpty else { continue }
                let sessions = entries.filter { $0.rel.hasPrefix("projects/") && $0.rel.hasSuffix(".jsonl") }
                f.chats = sessions.count
                f.projects = Set(sessions.map { $0.rel.split(separator: "/")[1] }).count
                chats = sessions.map { Item(kind: "chat", name: claudeChatTitle($0.source) ?? "Untitled chat", date: modified($0.source)) }
                let notes = entries.filter { $0.rel == "CLAUDE.md" || $0.rel.hasPrefix("rules/") || $0.rel.contains("/memory/") }
                f.memories = notes.count
                memories = notes.map { Item(kind: "memory", name: $0.rel.hasPrefix("projects/") ? $0.rel.split(separator: "/").suffix(2).joined(separator: "/") : $0.rel) }
                f.lastUsed = entries.compactMap { modified($0.source) }.max()
                guard f.chats > 0 || f.skills > 0 || f.memories > 0 else { continue }
            }
            chats.sort { ($0.date ?? 0) > ($1.date ?? 0) }
            let listed = Array(chats.prefix(maxListed))
            f.more = max(0, f.chats - listed.count)
            f.items = memories + skills + listed
            f.worth = f.chats >= 3 || f.memories > 0 || soul || f.skills > 0
            out.append(f)
        }
        return out
    }

    static func tilde(_ url: URL, home: URL) -> String {
        let path = url.standardizedFileURL.path, h = home.standardizedFileURL.path
        return path.hasPrefix(h + "/") ? "~" + path.dropFirst(h.count) : path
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

    /// The newest Hermes chats (title and start), for the row's list. An older Hermes without titles: start only.
    static func hermesChatList(_ db: URL) -> [Item]? {
        for sql in ["SELECT coalesce(title,'') AS t, started_at AS d FROM sessions WHERE parent_session_id IS NULL ORDER BY started_at DESC LIMIT \(maxListed)",
                    "SELECT '' AS t, started_at AS d FROM sessions WHERE parent_session_id IS NULL ORDER BY started_at DESC LIMIT \(maxListed)"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            p.arguments = ["-readonly", "-json", db.path, sql]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { continue }
            if data.allSatisfy({ $0 == 10 || $0 == 32 }) { return [] }
            guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
            return rows.map { row in
                let t = (row["t"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return Item(kind: "chat", name: t.isEmpty ? "Untitled chat" : short(t), date: (row["d"] as? NSNumber)?.doubleValue)
            }
        }
        return nil
    }
}

/// MD5, for comparing a Hermes skill folder with the hash Hermes recorded for it (not for security). Plain Swift, so
/// it is the same on every Mac and in the Linux test run.
struct MD5 {
    private var state: [UInt32] = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476]
    private var pending: [UInt8] = []
    private var count: UInt64 = 0
    private static let shifts: [UInt32] = [7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
                                           5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
                                           4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
                                           6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21]
    private static let k: [UInt32] = [
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
        0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
        0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
        0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
        0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
        0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
        0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391]

    mutating func update(_ bytes: [UInt8]) {
        count &+= UInt64(bytes.count)
        pending += bytes
        var at = 0
        while pending.count - at >= 64 { block(pending[at..<at + 64]); at += 64 }
        pending.removeFirst(at)
    }

    private mutating func block(_ chunk: ArraySlice<UInt8>) {
        var m = [UInt32](repeating: 0, count: 16)
        let base = chunk.startIndex
        for i in 0..<16 {
            m[i] = UInt32(chunk[base + i * 4]) | UInt32(chunk[base + i * 4 + 1]) << 8
                | UInt32(chunk[base + i * 4 + 2]) << 16 | UInt32(chunk[base + i * 4 + 3]) << 24
        }
        var a = state[0], b = state[1], c = state[2], d = state[3]
        for i in 0..<64 {
            var f: UInt32, g: Int
            switch i {
            case 0..<16: f = (b & c) | (~b & d); g = i
            case 16..<32: f = (d & b) | (~d & c); g = (5 * i + 1) % 16
            case 32..<48: f = b ^ c ^ d; g = (3 * i + 5) % 16
            default: f = c ^ (b | ~d); g = (7 * i) % 16
            }
            f = f &+ a &+ MD5.k[i] &+ m[g]
            a = d; d = c; c = b
            b = b &+ ((f << MD5.shifts[i]) | (f >> (32 - MD5.shifts[i])))
        }
        state[0] &+= a; state[1] &+= b; state[2] &+= c; state[3] &+= d
    }

    mutating func hex() -> String {
        let bits = count &* 8
        var tail: [UInt8] = [0x80]
        while (pending.count + tail.count) % 64 != 56 { tail.append(0) }
        for i in 0..<8 { tail.append(UInt8(truncatingIfNeeded: bits >> (8 * UInt64(i)))) }
        let saved = count
        update(tail)
        count = saved
        return state.flatMap { w in (0..<4).map { UInt8(truncatingIfNeeded: w >> (8 * UInt32($0))) } }
            .map { String(format: "%02x", $0) }.joined()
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
    /// Where an app with this bundle id is installed (the Host asks Launch Services).
    let appAt: (String) -> URL?

    init(home: URL, work: URL, inbox: @escaping () -> URL?, appAt: ((String) -> URL?)? = nil) {
        self.home = home; self.work = work; self.inbox = inbox
        self.appAt = appAt ?? WizardBringFromMac.appByName(home: home)
    }

    func reply(_ line: String) -> String {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        switch parts.first ?? "" {
        case "bring-scan":
            let found = inbox() == nil ? [] : WizardBringFromMac.scan(home: home, chatCount: WizardBringFromMac.hermesChats,
                                                                       chatList: WizardBringFromMac.hermesChatList, appAt: appAt)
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
