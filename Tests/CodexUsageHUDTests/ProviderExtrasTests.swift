import XCTest
@testable import CodexUsageHUD

/// What the providers report beyond their windows (r1154). Made-up readings,
/// and a fake Codex app server: nothing here reaches a real account.
final class ProviderExtrasTests: XCTestCase {
    private let now = UsageInsights.parseDate("2026-11-19T20:00:00Z")!

    private func iso(_ offset: TimeInterval) -> String { now.addingTimeInterval(offset).ISO8601Format() }

    private func decode(_ json: String) throws -> UsageSnapshot {
        try JSONDecoder().decode(UsageSnapshot.self, from: Data(json.utf8))
    }

    private func codex(allowed: Bool?, count: Int, unlock: TimeInterval?, checked: TimeInterval = -60) throws -> UsageSnapshot {
        let items = (0..<count).map { "{\"id\": \"made-up-\($0)\", \"title\": \"Weekly reset\", \"description\": \"Resets your weekly limit.\", \"expiresAt\": \"\(iso(86_400 * 3))\"}" }
        return try decode("""
            {"provider": "codex", "capturedAt": "\(iso(checked))", "banked": {"checkedAt": "\(iso(checked))",
             "resets": {"count": \(count), "items": [\(items.joined(separator: ","))]}, "credits": null,
             "access": {"ordinaryAllowed": \(allowed.map(String.init) ?? "null"), "reached": "rate_limit_reached",
                        "spendControl": false, "unlockAt": \(unlock.map { "\"\(iso($0))\"" } ?? "null")}}}
            """)
    }

    private func claude(slots: [String: Bool], values: [String: String] = [:], checked: TimeInterval = -60) throws -> UsageSnapshot {
        let s = slots.map { "\"\($0.key)\": \($0.value)" }.joined(separator: ",")
        let v = values.map { "\"\($0.key)\": \"\($0.value)\"" }.joined(separator: ",")
        return try decode("""
            {"provider": "claude", "capturedAt": "\(iso(checked))", "reported": {"checkedAt": "\(iso(checked))",
             "slots": {\(s)}, "values": {\(v)},
             "credits": {"enabled": false, "balance": {"minor": 1250, "unit": "USD", "decimals": 2}, "autoReload": false, "canBuy": false},
             "fableShare": {"used": 3, "allowance": 50},
             "breakdown": {"since": "\(iso(-86_400))", "rows": [{"name": "Claude Code", "share": 100, "ofLimit": 12}, {"name": "Chats", "share": 0, "ofLimit": 0}]},
             "lockedReason": null}}
            """)
    }

    func testCodexSaysPlainlyWhenItIsLocked() throws {
        let locked = BankedDisplay.rows(snapshots: [try codex(allowed: false, count: 0, unlock: 3600)], visibleProviders: ["codex"], now: now)[0]
        XCTAssertEqual(locked.lines.map(\.text), ["Locked until \(BankedDisplay.dayText(now.addingTimeInterval(3600), now: now)) · none banked"])
        XCTAssertFalse(locked.canUseReset, "no button without a banked reset")
        let held = BankedDisplay.rows(snapshots: [try codex(allowed: false, count: 2, unlock: 3600)], visibleProviders: ["codex"], now: now)[0]
        XCTAssertTrue(held.lines[0].text.hasSuffix("2 resets banked, Use a reset unlocks it now"))
        XCTAssertTrue(held.canUseReset)
        XCTAssertEqual(held.spendable?.about, "Resets your weekly limit.")
        let open = BankedDisplay.rows(snapshots: [try codex(allowed: true, count: 1, unlock: nil)], visibleProviders: ["codex"], now: now)[0]
        XCTAssertEqual(open.lines, [], "nothing to say while ordinary use is allowed")
        let old = BankedDisplay.rows(snapshots: [try codex(allowed: false, count: 1, unlock: 3600, checked: -5 * 3600)], visibleProviders: ["codex"], now: now)[0]
        XCTAssertEqual(old.lines, [], "an old reading never says locked as now")
        XCTAssertFalse(old.canUseReset, "an old reading never offers to spend")
    }

    func testClaudeShowsWhatItAlreadyGives() throws {
        let row = BankedDisplay.rows(snapshots: [try claude(slots: ["promo_credits": false])], visibleProviders: ["claude"], now: now,
                                     claudeBaseline: [])[0]
        XCTAssertEqual(row.lines.map(\.text), [
            "Credit balance $12.50 · auto-reload off",
            "Fable: 3 of its 50 points of the week",
            "Week by surface: Claude Code 12%, Chats 0% of the limit",
        ])
        let old = BankedDisplay.rows(snapshots: [try claude(slots: [:], checked: -4 * 3600)], visibleProviders: ["claude"], now: now, claudeBaseline: [])[0]
        XCTAssertEqual(old.lines.map(\.text), ["More from Claude: old reading, 4h ago"])
    }

    func testAnEmptySlotThatCarriesAValueIsNewsOnce() throws {
        let defaults = UserDefaults(suiteName: "r1154-\(UUID().uuidString)")!
        let first = try claude(slots: ["promo_credits": false, "pace": true, "spend": true])
        XCTAssertEqual(ClaudeNews.observe(first.reported, now: now, defaults: defaults), [], "the first reading is the baseline")
        XCTAssertEqual(ClaudeNews.baseline(defaults), ["pace", "spend"])
        let later = try claude(slots: ["promo_credits": true, "pace": true, "spend": true, "five_hour": true],
                               values: ["promo_credits": "amount 500, expires at 2026-12-01"])
        XCTAssertEqual(ClaudeNews.observe(later.reported, now: now, defaults: defaults), ["promo_credits"], "five_hour is shown as a window, never news")
        XCTAssertEqual(ClaudeNews.observe(later.reported, now: now, defaults: defaults), [], "told once")
        let row = BankedDisplay.rows(snapshots: [later], visibleProviders: ["claude"], now: now, claudeBaseline: ClaudeNews.baseline(defaults))[0]
        XCTAssertEqual(row.lines.first?.text, "Claude reports something new: promo_credits: amount 500, expires at 2026-12-01")
        XCTAssertEqual(row.lines.first?.warn, true)
    }

    func testUseAResetSpeaksToAFakeAppServerWithAFreshKey() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r1154-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("asked.jsonl")
        let fake = dir.appendingPathComponent("codex")
        try """
            #!/usr/bin/env python3
            import json, sys
            for line in sys.stdin:
                r = json.loads(line)
                if r.get('id') == 1: print(json.dumps({'id': 1, 'result': {}}), flush=True)
                elif r.get('id') == 2:
                    open('\(log.path)', 'a').write(json.dumps(r) + '\\n')
                    print(json.dumps({'id': 2, 'result': {'outcome': 'reset' if r['params'].get('creditId') else 'noCredit'}}), flush=True)
            """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let helper = repo.appendingPathComponent("bin/bloom-usage-codex-use-reset")
        var env = ProcessInfo.processInfo.environment
        env["CODEX_BIN"] = fake.path
        XCTAssertEqual(CodexResetSpender.spend(creditId: "made-up-1", key: "tap-1", helper: helper, environment: env), .reset)
        XCTAssertEqual(CodexResetSpender.spend(creditId: nil, key: "tap-2", helper: helper, environment: env), .noCredit)
        let asked = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
            .map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertEqual(asked.map { $0["method"] as? String }, ["account/rateLimitResetCredit/consume", "account/rateLimitResetCredit/consume"])
        XCTAssertEqual(asked.map { ($0["params"] as? [String: Any])?["idempotencyKey"] as? String }, ["tap-1", "tap-2"])
        XCTAssertEqual(CodexResetSpender.words(.reset).title, "Codex is reset")
        XCTAssertEqual(CodexResetSpender.outcome(from: Data("{\"error\": \"Codex CLI not found.\"}\n".utf8)), .failed("Codex CLI not found."))
    }

    func testTheHelperRefusesWithoutATap() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", repo.appendingPathComponent("bin/bloom-usage-codex-use-reset").path, "--key", "k"]
        var env = ProcessInfo.processInfo.environment
        env["CODEX_BIN"] = "/usr/bin/false"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "")
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 2)
    }
}
