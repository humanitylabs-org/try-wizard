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
}
