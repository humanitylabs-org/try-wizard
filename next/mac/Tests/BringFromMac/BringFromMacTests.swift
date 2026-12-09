import XCTest
@testable import WizardBringFromMac

/// Mac setup's "Bring what your old AI knows": only chats, memories, instructions and skills leave the Mac.
/// A fake home with a Hermes and a Claude Code that also hold sign-ins, keys and settings.
final class BringFromMacTests: XCTestCase {
    var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("bring-\(UUID().uuidString)", isDirectory: true)
        let files: [String: String] = [
            ".hermes/.env": "OPENAI_API_KEY=sk-live",
            ".hermes/auth.json": "{\"token\":\"x\"}",
            ".hermes/config.yaml": "model: x",
            ".hermes/SOUL.md": "You are Pip.",
            ".hermes/memories/USER.md": "Ana is a nurse.",
            ".hermes/memories/MEMORY.md": "Garden notes.",
            ".hermes/cron/jobs.json": "{\"jobs\":[]}",
            ".hermes/skills/garden/watering/SKILL.md": "---\nname: watering\n---\nWater at dawn.",
            ".hermes/skills/garden/watering/scripts/plan.py": "print(1)",
            ".hermes/skills/garden/watering/.env": "KEY=1",
            ".hermes/skills/garden/watering/credentials.md": "secret",
            ".hermes/skills/garden/watering/node_modules/x/index.js": "x",
            ".hermes/skills/garden/watering/data.bin": "x",
            ".hermes/logs/agent.log": "log",
            ".hermes/profiles/work/memories/USER.md": "other profile",
            ".claude/.credentials.json": "{}",
            ".claude/settings.json": "{}",
            ".claude/CLAUDE.md": "# Me",
            ".claude/rules/style.md": "Short.",
            ".claude/plugins/p/plugin.json": "{}",
            ".claude/projects/-Users-ana-rota/a1.jsonl": "{}",
            ".claude/projects/-Users-ana-rota/a2.jsonl": "{}",
            ".claude/projects/-Users-ana-rota/memory/rota.md": "Rota sheet.",
            ".claude/projects/-Users-ana-rota/sub/deep.jsonl": "{}",
            ".claude/projects/-Users-ana-garden/b1.jsonl": "{}",
            ".claude/commands/rota.md": "Export.",
            ".claude/agents/reviewer.md": "Review.",
            ".claude/skills/pdf/SKILL.md": "---\nname: pdf\n---",
            ".claude/shell-snapshots/s.sh": "export TOKEN=1",
            ".claude.json": "{}",
            // Key, token and secret names wherever an allowlisted folder holds them (try-wizard#316: a fixture with all).
            ".hermes/settings.json": "{}",
            ".hermes/memories/api_token.md": "tok",
            ".hermes/memories/github.key": "key",
            ".hermes/skills/garden/watering/secrets.yaml": "x: 1",
            ".claude/rules/my-passwords.md": "pw",
            ".claude/projects/-Users-ana-rota/memory/aws-credentials.md": "AKIA",
            ".claude/projects/-Users-ana-rota/token-dump.jsonl": "{}",
        ]
        for (rel, text) in files {
            let url = home.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        try Data("SQLite format 3\0".utf8).write(to: home.appendingPathComponent(".hermes/state.db"))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    func rels(_ id: String) -> Set<String> { Set(WizardBringFromMac.plan(id, home: home).map { $0.rel }) }

    func testHermesTakesOnlyTheAllowlist() {
        XCTAssertEqual(rels("hermes"), ["state.db", "SOUL.md", "cron/jobs.json", "memories/USER.md", "memories/MEMORY.md",
                                        "skills/garden/watering/SKILL.md", "skills/garden/watering/scripts/plan.py"])
        XCTAssertEqual(WizardBringFromMac.plan("hermes", home: home).filter { $0.sqlite }.map { $0.rel }, ["state.db"])
    }

    func testClaudeCodeTakesOnlyTheAllowlist() {
        XCTAssertEqual(rels("claude-code"), ["CLAUDE.md", "rules/style.md", "projects/-Users-ana-rota/a1.jsonl",
                                             "projects/-Users-ana-rota/a2.jsonl", "projects/-Users-ana-rota/memory/rota.md",
                                             "projects/-Users-ana-garden/b1.jsonl"])
        // Skills, slash commands and sub-agents stay on the Mac: a Claude Code import would make them active skills.
    }

    func testNoSignInKeyOrSettingEverComes() {
        let all = rels("hermes").union(rels("claude-code"))
        for bad in [".env", "auth.json", "config.yaml", ".credentials.json", "settings.json", "plugin.json", "credentials.md", "s.sh",
                    "api_token.md", "github.key", "secrets.yaml", "my-passwords.md", "aws-credentials.md", "token-dump.jsonl"] {
            XCTAssertFalse(all.contains { $0.hasSuffix(bad) }, bad)
        }
    }

    func testScanCounts() {
        let found = WizardBringFromMac.scan(home: home, chatCount: { _ in 12 })
        XCTAssertEqual(found.map { $0.id }, ["hermes", "claude-code"])
        XCTAssertEqual(found[0].chats, 12); XCTAssertEqual(found[0].skills, 1); XCTAssertEqual(found[0].memories, 2)
        XCTAssertEqual(found[1].chats, 3); XCTAssertEqual(found[1].projects, 2); XCTAssertEqual(found[1].skills, 0)
        XCTAssertEqual(found[1].memories, 3)
    }

    func testNothingFoundOnACleanMac() throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("bring-empty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty.appendingPathComponent(".claude/plugins"), withIntermediateDirectories: true)
        try "{}".write(to: empty.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: empty) }
        XCTAssertEqual(WizardBringFromMac.scan(home: empty, chatCount: { _ in 0 }), [])
    }

    func testPackRefusesWhenTheMacIsAlmostFull() {
        let inbox = home.appendingPathComponent("Wizard/Inbox"), work = home.appendingPathComponent("work")
        XCTAssertThrowsError(try WizardBringFromMac.pack("hermes", home: home, inbox: inbox, work: work, freeBytes: 1 << 20,
                                                          run: { _, _, _ in (0, "") })) { error in
            guard case .noRoom = error as? WizardBringFromMac.PackError else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("Hermes on this Mac.zip").path))
    }

    /// The real tools: the zip holds exactly the allowlist, under its final name only once complete.
    func testPackMakesTheZip() throws {
        let inbox = home.appendingPathComponent("Wizard/Inbox"), work = home.appendingPathComponent("work")
        // A real SQLite database for the backup copy.
        _ = WizardBringFromMac.runTool("/bin/rm", ["-f", home.appendingPathComponent(".hermes/state.db").path], home)
        let (c, e) = WizardBringFromMac.runTool("/usr/bin/sqlite3", [home.appendingPathComponent(".hermes/state.db").path,
            "CREATE TABLE sessions(id TEXT, parent_session_id TEXT); INSERT INTO sessions VALUES('a',NULL),('b','a');"], home)
        XCTAssertEqual(c, 0, e)
        XCTAssertEqual(WizardBringFromMac.hermesChats(home.appendingPathComponent(".hermes/state.db")), 1)
        let zip = try WizardBringFromMac.pack("hermes", home: home, inbox: inbox, work: work, freeBytes: nil, run: WizardBringFromMac.runTool)
        XCTAssertEqual(zip.lastPathComponent, "Hermes on this Mac.zip")
        let list = Process(); let out = Pipe()
        list.executableURL = URL(fileURLWithPath: "/usr/bin/zipinfo"); list.arguments = ["-1", zip.path]; list.standardOutput = out
        try list.run(); list.waitUntilExit()
        let names = Set(String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)!
            .split(separator: "\n").map(String.init).filter { !$0.hasSuffix("/") })
        XCTAssertEqual(names, rels("hermes"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("hermes").path), "work folder left behind")
    }

    func testJobProtocol() throws {
        let inbox = home.appendingPathComponent("Wizard/Inbox")
        let job = WizardBringJob(home: home, work: home.appendingPathComponent("work"), inbox: { inbox })
        XCTAssertTrue(job.reply("bring-scan").contains("\"claude-code\""))
        XCTAssertTrue(job.reply("bring-pack nope").contains("\"ok\":false"))
        XCTAssertTrue(job.reply("bring-pack claude-code").contains("\"packing\""))
        var status = ""
        for _ in 0..<100 { status = job.reply("bring-status"); if !status.contains("\"packing\"") { break }; Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertTrue(status.contains("\"done\""), status)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("Claude Code on this Mac.zip").path))
        XCTAssertTrue(job.reply("bring-clean").contains("\"removed\":1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("Claude Code on this Mac.zip").path))
        let none = WizardBringJob(home: home, work: home.appendingPathComponent("work"), inbox: { nil })
        XCTAssertTrue(none.reply("bring-scan").contains("\"found\":[]"))
    }

    // ── try-wizard#373: the apps people use, what's inside each row, and only what's worth bringing ticked ──

    func makeHome(_ files: [String: String]) throws -> URL {
        let h = FileManager.default.temporaryDirectory.appendingPathComponent("bring373-\(UUID().uuidString)", isDirectory: true)
        for (rel, text) in files {
            let url = h.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: h, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: h) }
        return h
    }

    // Two of Hermes' own skills, with the hashes Hermes' skills_sync.py dir_hash gives these exact files.
    static let bundled: [String: String] = [
        ".hermes/skills/research/arxiv/SKILL.md": "---\nname: arxiv\n---\nSearch arXiv.",
        ".hermes/skills/research/arxiv/scripts/search.py": "print(2)",
        ".hermes/skills/apple/notes/SKILL.md": "---\nname: apple-notes\n---\nNotes.",
        ".hermes/skills/apple/DESCRIPTION.md": "Apple things.",
        ".hermes/skills/.bundled_manifest": "arxiv:9c872886d4e5f9a545594e280e215fe9\napple-notes:2802ebb5ef131efea3b83c93534830ab\n",
        ".hermes/SOUL.md": "You are Hermes Agent, built by Nous Research. Be direct: match the length of your reply to the weight of the ask.",
        ".hermes/memories/MEMORY.md": "",
        ".hermes/config.yaml": "model: x",
    ]

    func testMD5MatchesKnownValues() {
        func md5(_ s: String) -> String { var m = MD5(); m.update(Array(s.utf8)); return m.hex() }
        XCTAssertEqual(md5(""), "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(md5("abc"), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(md5(String(repeating: "a", count: 1000)), "cabe45dcc9ae5b66ba86600cca6b8ba8")
    }

    func testAppsAreFoundFirstAndUnticked() throws {
        let h = try makeHome([:])
        let apps = ["com.openai.chat": h.appendingPathComponent("Applications/ChatGPT.app"),
                    "com.anthropic.claudefordesktop": URL(fileURLWithPath: "/Applications/Claude.app")]
        let found = WizardBringFromMac.scan(home: h, chatCount: { _ in 0 }, appAt: { apps[$0] })
        XCTAssertEqual(found.map { $0.id }, ["chatgpt", "claude"])
        XCTAssertTrue(found.allSatisfy { $0.app && !$0.worth && $0.items.isEmpty })
        XCTAssertEqual(found[0].folder, "~/Applications")
        // Only /Applications and ~/Applications count: a copy on a disk image or in Downloads is not "installed".
        XCTAssertNil(WizardBringFromMac.inApplications(URL(fileURLWithPath: "/Volumes/ChatGPT/ChatGPT.app"), home: h))
        XCTAssertNil(WizardBringFromMac.inApplications(h.appendingPathComponent("Downloads/ChatGPT.app"), home: h))
        // The default lookup (no Launch Services) finds them by name in those two folders.
        try FileManager.default.createDirectory(at: h.appendingPathComponent("Applications/Claude.app"), withIntermediateDirectories: true)
        XCTAssertEqual(WizardBringFromMac.appByName(home: h)("com.anthropic.claudefordesktop")?.lastPathComponent, "Claude.app")
        // The apps are never packed: only Hermes and Claude Code are sources.
        let job = WizardBringJob(home: h, work: h.appendingPathComponent("work"), inbox: { h }, appAt: { apps[$0] })
        XCTAssertTrue(job.reply("bring-scan").contains("\"chatgpt\""))
        XCTAssertTrue(job.reply("bring-pack chatgpt").contains("\"ok\":false"))
    }

    func testOnlyBuiltInHermesSkillsIsNothingOfYours() throws {
        let h = try makeHome(Self.bundled)
        XCTAssertEqual(WizardBringFromMac.hermesSkills(h.appendingPathComponent(".hermes")).builtIn, 2)
        let found = WizardBringFromMac.scan(home: h, chatCount: { _ in 0 })
        XCTAssertEqual(found.map { $0.id }, ["hermes"])
        XCTAssertEqual(found[0].builtIn, 2); XCTAssertEqual(found[0].skills, 0); XCTAssertEqual(found[0].memories, 0)
        XCTAssertFalse(found[0].worth)
        XCTAssertEqual(found[0].items, [])
        XCTAssertEqual(found[0].folder, "~/.hermes"); XCTAssertNotNil(found[0].lastUsed)
        // Packing it brings no skill file, no default SOUL.md and no empty memory.
        XCTAssertEqual(WizardBringFromMac.plan("hermes", home: h).map { $0.rel }, [])
    }

    func testTwoOwnSkillsAmongBuiltIns() throws {
        var files = Self.bundled
        files[".hermes/skills/garden/watering/SKILL.md"] = "---\nname: watering\n---\nWater at dawn."
        files[".hermes/skills/garden/watering/plan.py"] = "print(1)"
        files[".hermes/skills/rota/SKILL.md"] = "No front matter."
        // An edited copy of a bundled skill is the owner's now.
        files[".hermes/skills/apple/notes/SKILL.md"] = "---\nname: apple-notes\n---\nNotes, my way."
        let h = try makeHome(files)
        let found = WizardBringFromMac.scan(home: h, chatCount: { _ in 0 })
        XCTAssertEqual(found[0].skills, 3); XCTAssertEqual(found[0].builtIn, 1)
        XCTAssertEqual(found[0].items.filter { $0.kind == "skill" }.map { $0.name }, ["apple-notes", "rota", "watering"])
        XCTAssertTrue(found[0].worth)
        XCTAssertEqual(Set(WizardBringFromMac.plan("hermes", home: h).map { $0.rel }),
                       ["skills/apple/notes/SKILL.md", "skills/garden/watering/SKILL.md", "skills/garden/watering/plan.py",
                        "skills/rota/SKILL.md"])
    }

    func testTwoOwnSkillsExactlyInTheZip() throws {
        var files = Self.bundled
        files[".hermes/skills/garden/watering/SKILL.md"] = "---\nname: watering\n---\nWater at dawn."
        files[".hermes/skills/rota/SKILL.md"] = "---\nname: rota\n---\nShifts."
        let h = try makeHome(files)
        let found = WizardBringFromMac.scan(home: h, chatCount: { _ in 0 })
        XCTAssertEqual(found[0].skills, 2)
        XCTAssertEqual(found[0].items.map { $0.name }, ["rota", "watering"])
        let zip = try WizardBringFromMac.pack("hermes", home: h, inbox: h.appendingPathComponent("Inbox"),
                                              work: h.appendingPathComponent("work"), freeBytes: nil, run: WizardBringFromMac.runTool)
        let list = Process(); let out = Pipe()
        list.executableURL = URL(fileURLWithPath: "/usr/bin/zipinfo"); list.arguments = ["-1", zip.path]; list.standardOutput = out
        try list.run(); list.waitUntilExit()
        let names = Set(String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)!
            .split(separator: "\n").map(String.init).filter { !$0.hasSuffix("/") })
        XCTAssertEqual(names, ["skills/garden/watering/SKILL.md", "skills/rota/SKILL.md"])
    }

    func testClaudeCodeTickedOnlyWithThreeChatsOrInstructions() throws {
        let chat = "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"Plan the garden rota\"}}\n"
        let one = try makeHome([".claude/projects/-Users-ana-rota/a1.jsonl": chat, ".claude/settings.json": "{}"])
        var found = WizardBringFromMac.scan(home: one, chatCount: { _ in 0 })
        XCTAssertEqual(found.map { $0.id }, ["claude-code"])
        XCTAssertEqual(found[0].chats, 1); XCTAssertFalse(found[0].worth)
        XCTAssertEqual(found[0].folder, "~/.claude"); XCTAssertNotNil(found[0].lastUsed)
        XCTAssertEqual(found[0].items, [WizardBringFromMac.Item(kind: "chat", name: "Plan the garden rota", date: found[0].items[0].date)])
        XCTAssertNotNil(found[0].items[0].date)

        let three = try makeHome([".claude/projects/p/a1.jsonl": chat, ".claude/projects/p/a2.jsonl": "{\"type\":\"summary\",\"summary\":\"Rota export\"}\n",
                                  ".claude/projects/q/b1.jsonl": "{}"])
        found = WizardBringFromMac.scan(home: three, chatCount: { _ in 0 })
        XCTAssertEqual(found[0].chats, 3); XCTAssertTrue(found[0].worth)
        XCTAssertEqual(Set(found[0].items.map { $0.name }), ["Plan the garden rota", "Rota export", "Untitled chat"])

        let instructions = try makeHome([".claude/projects/p/a1.jsonl": chat, ".claude/CLAUDE.md": "# Me"])
        found = WizardBringFromMac.scan(home: instructions, chatCount: { _ in 0 })
        XCTAssertTrue(found[0].worth)
        XCTAssertEqual(found[0].items.first, WizardBringFromMac.Item(kind: "memory", name: "CLAUDE.md"))
    }

    func testEveryFoundRowSaysWhereAndWhen() {
        let found = WizardBringFromMac.scan(home: home, chatCount: { _ in 12 },
                                            chatList: { _ in [WizardBringFromMac.Item(kind: "chat", name: "Seed order", date: 1_773_300_000)] })
        XCTAssertEqual(found.map { $0.folder }, ["~/.hermes", "~/.claude"])
        XCTAssertTrue(found.allSatisfy { $0.lastUsed != nil && $0.worth })
        let names = found[0].items.map { $0.name }
        XCTAssertEqual(Array(names.prefix(3)), ["SOUL.md", "MEMORY.md", "USER.md"])
        XCTAssertTrue(names.contains("watering")); XCTAssertTrue(names.contains("Seed order"))
        XCTAssertEqual(found[0].more, 11)
        let json = found[0].json
        XCTAssertEqual(json["folder"] as? String, "~/.hermes")
        XCTAssertEqual((json["items"] as? [[String: Any]])?.count, found[0].items.count)
    }

    func testDefaultSoulIsNotTheOwners() {
        XCTAssertTrue(WizardBringFromMac.isDefaultSoul("You are Hermes Agent, an intelligent AI assistant created by Nous Research. You are helpful."))
        XCTAssertTrue(WizardBringFromMac.isDefaultSoul("# Hermes Agent Persona\n\n<!--\nThis file defines the agent's personality.\n-->\n"))
        XCTAssertFalse(WizardBringFromMac.isDefaultSoul("# Hermes Agent Persona\n\n<!-- x -->\nYou are Pip, a gardener."))
        XCTAssertFalse(WizardBringFromMac.isDefaultSoul("You are Pip."))
    }
}
