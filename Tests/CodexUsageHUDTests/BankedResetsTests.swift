import XCTest
@testable import CodexUsageHUD

/// Banked resets and credits (r1151). Made-up readings only.
final class BankedResetsTests: XCTestCase {
    private let now = UsageInsights.parseDate("2026-11-18T12:00:00Z")!

    private func iso(_ offset: TimeInterval) -> String { now.addingTimeInterval(offset).ISO8601Format() }

    private func snapshot(_ provider: String, banked: String?) throws -> UsageSnapshot {
        let block = banked.map { ", \"banked\": \($0)" } ?? ""
        let json = "{\"provider\": \"\(provider)\", \"capturedAt\": \"\(iso(-60))\"\(block)}"
        return try JSONDecoder().decode(UsageSnapshot.self, from: Data(json.utf8))
    }

    private func codex(_ ids: [(String, TimeInterval?)], checked: TimeInterval = -60, count: Int? = nil) throws -> UsageSnapshot {
        let items = ids.map { id, exp in
            "{\"id\": \"\(id)\", \"title\": \"Reset \(id)\", \"status\": \"available\", \"expiresAt\": \(exp.map { "\"\(iso($0))\"" } ?? "null")}"
        }.joined(separator: ", ")
        return try snapshot("codex", banked: """
            {"checkedAt": "\(iso(checked))", "resets": {"count": \(count ?? ids.count), "items": [\(items)]},
             "credits": {"kind": "prepaid", "balance": 120, "unit": "credits", "unlimited": false}}
            """)
    }

    func testEachLaneSaysWhatItHasAndWhatItDoesNotReport() throws {
        let codexSnap = try codex([("a", 2 * 86_400), ("b", 3600)])
        let claude = try snapshot("claude", banked: """
            {"checkedAt": "\(iso(-60))", "resets": null, "credits": {"kind": "extra-usage", "enabled": true,
             "used": 1250, "limit": 5000, "unit": "USD", "decimals": 2, "empty": false}}
            """)
        let grok = try snapshot("grok", banked: """
            {"checkedAt": "\(iso(-60))", "resets": null, "credits": {"kind": "prepaid", "balance": 0, "unit": null}}
            """)
        let gemini = try snapshot("gemini", banked: nil)
        let rows = BankedDisplay.rows(snapshots: [codexSnap, claude, grok, gemini],
                                      visibleProviders: ["claude", "codex", "gemini", "grok", "local"], now: now)
        let by = Dictionary(uniqueKeysWithValues: rows.map { ($0.provider, $0) })
        XCTAssertEqual(rows.map(\.provider), ["claude", "codex", "gemini", "grok"], "Local has no subscription to bank")
        XCTAssertEqual(by["codex"]?.banked, 2)
        XCTAssertEqual(by["codex"]?.resets, "2 banked · next expires \(BankedDisplay.dayText(now.addingTimeInterval(3600), now: now))")
        XCTAssertEqual(by["codex"]?.items.map(\.id), ["b", "a"], "soonest expiry first")
        XCTAssertEqual(by["codex"]?.items.first?.soon, true)
        XCTAssertEqual(by["codex"]?.credits, "120 credits")
        XCTAssertEqual(by["claude"]?.resets, "no banked resets reported")
        XCTAssertEqual(by["claude"]?.credits, "extra usage on · $12.50 of $50.00 this month", "the endpoint reports cents")
        XCTAssertEqual(by["grok"]?.credits, "no prepaid balance")
        XCTAssertEqual(by["gemini"]?.resets, "none reported")
        XCTAssertEqual(by["gemini"]?.banked, 0)
    }

    func testAnOldReadingSaysSoAndShowsNoCount() throws {
        let old = try codex([("a", 86_400)], checked: -5 * 3600)
        let row = BankedDisplay.row(provider: "codex", banked: old.banked, now: now)
        XCTAssertTrue(row.old)
        XCTAssertEqual(row.banked, 0)
        XCTAssertTrue(row.items.isEmpty)
        XCTAssertEqual(row.resets, "old reading, 5h ago")
        XCTAssertEqual(BankedDisplay.creditsText(.init(kind: "extra-usage", enabled: false, empty: true)), "extra usage off · out of credits")
        XCTAssertEqual(BankedDisplay.resetsText(.init(count: 0, items: [])), "none banked")
        XCTAssertEqual(BankedDisplay.resetsText(.init(count: 1, items: nil)), "1 banked · expiry not given")
    }

    func testPingsWhenAResetIsBankedUsedOrExpiresAndNeverOnFirstSight() throws {
        var tracker = BankedPingTracker()
        XCTAssertTrue(tracker.observe([try codex([("a", 600)], checked: -120)], enabled: ["codex"], snoozed: false, now: now).isEmpty,
                      "what is already banked is the baseline")
        let added = tracker.observe([try codex([("a", 600), ("b", 86_400)], checked: -60)], enabled: ["codex"], snoozed: false, now: now)
        XCTAssertEqual(added.map(\.kind), [.added])
        XCTAssertEqual(added.first?.id, "banked.codex.b.added")
        XCTAssertEqual(BankedPingTracker.words(added[0], now: now).title, "Codex banked a reset")
        XCTAssertTrue(tracker.observe([try codex([("a", 600), ("b", 86_400)], checked: -60)], enabled: ["codex"], snoozed: false, now: now).isEmpty,
                      "the same reading never pings twice")
        tracker = try JSONDecoder().decode(BankedPingTracker.self, from: JSONEncoder().encode(tracker))
        let later = now.addingTimeInterval(1200)
        let gone = tracker.observe([try codex([], checked: 1100)], enabled: ["codex"], snoozed: false, now: later)
        XCTAssertEqual(Set(gone.map(\.id)), ["banked.codex.a.expired", "banked.codex.b.used"])
        XCTAssertEqual(BankedPingTracker.words(gone.first { $0.kind == .used }!, now: later).body, "Reset b is gone · 0 banked resets left.")
    }

    func testSwitchSnoozeAndOldReadingsHoldPings() throws {
        var tracker = BankedPingTracker()
        _ = tracker.observe([try codex([], checked: -300)], enabled: ["codex"], snoozed: false, now: now)
        XCTAssertTrue(tracker.observe([try codex([("x", nil)], checked: -200)], enabled: [], snoozed: false, now: now).isEmpty, "lane switched off")
        XCTAssertTrue(tracker.observe([try codex([("x", nil), ("y", nil)], checked: -100)], enabled: ["codex"], snoozed: true, now: now).isEmpty, "snoozed")
        XCTAssertTrue(tracker.observe([try codex([("x", nil), ("y", nil), ("z", nil)], checked: -5 * 3600)], enabled: ["codex"], snoozed: false, now: now).isEmpty,
                      "an old reading changes nothing")
        let counted = tracker.observe([try codex([], checked: -10, count: 3)].map { s -> UsageSnapshot in
            var s = s; s.banked?.resets?.items = nil; return s
        }, enabled: ["codex"], snoozed: false, now: now)
        XCTAssertEqual(counted.map(\.kind), [.added], "a count without details still pings once")
    }

    func testWeeklyWindowsPingOnEveryResetButFiveHourOnlyAfterEighty() {
        var tracker = ResetPingTracker()
        let reset = now.addingTimeInterval(60)
        func snap(_ week: Double, _ five: Double, at: Date, weekReset: Date, fiveReset: Date) -> UsageSnapshot {
            UsageSnapshot(provider: "claude", capturedAt: at.ISO8601Format(),
                          currentSession: .init(usedPct: five, resetAt: fiveReset.ISO8601Format()),
                          week: .init(usedPct: week, resetAt: weekReset.ISO8601Format()),
                          contributors: [], skills: [], subagents: [])
        }
        _ = tracker.observe([snap(12, 30, at: now, weekReset: reset, fiveReset: reset)], enabled: ["claude"], snoozed: false, now: now)
        XCTAssertEqual(Set(tracker.watches.keys), ["claude.week"], "a 30% five-hour window is not watched")
        let moved = snap(13, 0, at: now, weekReset: reset.addingTimeInterval(7200), fiveReset: reset)
        XCTAssertTrue(tracker.observe([moved], enabled: ["claude"], snoozed: false, now: now).isEmpty,
                      "a low week whose reset time only moved is not a reset")
        let after = reset.addingTimeInterval(7230)
        let pings = tracker.observe([snap(0, 0, at: after, weekReset: after.addingTimeInterval(7 * 86_400), fiveReset: after.addingTimeInterval(18_000))],
                                    enabled: ["claude"], snoozed: false, now: after)
        XCTAssertEqual(pings.map(\.label), ["weekly window"])
    }

    func testResetPingRejectsJitterNonDropRepeatsAndPreservesSnoozedNonZeroReset() throws {
        var tracker = ResetPingTracker()
        let reset = now.addingTimeInterval(60)
        func gemini(_ used: Double, at: Date, resetAt: Date, label: String = "Gemini weekly") -> UsageSnapshot {
            UsageSnapshot(provider: "gemini", capturedAt: at.ISO8601Format(),
                          week: .init(label: label, usedPct: used, resetAt: resetAt.ISO8601Format()),
                          contributors: [], skills: [], subagents: [])
        }
        // Start watching a 50% used weekly window.
        XCTAssertTrue(tracker.observe([gemini(50, at: now, resetAt: reset)], enabled: ["gemini"], snoozed: false, now: now).isEmpty)
        // Small reset-time jitter (< 1 hour) right after the previous reset time is NOT a reset.
        let jitterAt = reset.addingTimeInterval(10)
        XCTAssertTrue(tracker.observe([gemini(50, at: jitterAt, resetAt: reset.addingTimeInterval(120))],
                                      enabled: ["gemini"], snoozed: false, now: jitterAt).isEmpty,
                      "reset jitter under 1 hour must not ping")
        // A >1 hour reset shift where usage stayed high / climbed is NOT a reset.
        let shiftedAt = reset.addingTimeInterval(180)
        XCTAssertTrue(tracker.observe([gemini(55, at: shiftedAt, resetAt: shiftedAt.addingTimeInterval(7200))],
                                      enabled: ["gemini"], snoozed: false, now: shiftedAt).isEmpty,
                      "shifted reset without dropped or fresh usage must not ping")
        // Snoozed rollover with non-zero post-reset usage (2%) keeps the pending watch until snooze ends.
        let realReset = shiftedAt.addingTimeInterval(7260)
        let nextCycle = realReset.addingTimeInterval(7 * 86_400)
        let fresh = gemini(2, at: realReset, resetAt: nextCycle)
        XCTAssertTrue(tracker.observe([fresh], enabled: ["gemini"], snoozed: true, now: realReset).isEmpty)
        XCTAssertNotNil(tracker.watches["gemini.week"], "snoozed rollover with >0% usage must keep watch intact")
        let fired = tracker.observe([fresh], enabled: ["gemini"], snoozed: false, now: realReset.addingTimeInterval(30))
        XCTAssertEqual(fired.count, 1)
        let words = ResetPingTracker.words(fired[0], now: realReset.addingTimeInterval(30))
        XCTAssertEqual(words.title, "Gemini weekly window reset")
        XCTAssertTrue(words.body.contains("2% used"))
        XCTAssertTrue(words.body.contains("next reset"))
        XCTAssertFalse(words.body.contains("Weekly limits"))
        // Cooldown blocks a second ping on the same window within 3 hours even if resetAt flaps.
        let flapAt = realReset.addingTimeInterval(600)
        _ = tracker.observe([gemini(85, at: flapAt, resetAt: nextCycle)], enabled: ["gemini"], snoozed: false, now: flapAt)
        let flapped = tracker.observe([gemini(0, at: flapAt.addingTimeInterval(60), resetAt: nextCycle.addingTimeInterval(2 * 86_400))],
                                      enabled: ["gemini"], snoozed: false, now: flapAt.addingTimeInterval(60))
        XCTAssertTrue(flapped.isEmpty, "3-hour cooldown must block repeat storm on the same window")
        // Gemini daily label + 0% wording + short-window caveat.
        let dailyPing = ResetPingTracker.Ping(id: "gemini.week:1", provider: "gemini", label: "daily window",
                                              date: now, used: 0, nextReset: now.addingTimeInterval(86_400))
        let dailyWords = ResetPingTracker.words(dailyPing, now: now)
        XCTAssertEqual(dailyWords.title, "Gemini daily window reset")
        XCTAssertTrue(dailyWords.body.hasPrefix("Fresh window ready (0% used)"))
        let shortPing = ResetPingTracker.Ping(id: "claude.session:1", provider: "claude", label: "short window",
                                              date: now, used: 0, nextReset: now.addingTimeInterval(18_000))
        XCTAssertTrue(ResetPingTracker.words(shortPing, now: now).body.contains("Weekly limits may still apply."))
        // Legacy 1.3.9 watch JSON (no lastUsed) decodes cleanly.
        let legacyJSON = #"{"watches":{"codex.week":{"id":"codex.week","provider":"codex","label":"weekly window","reset":817436574,"exhaustedAt":816831735}},"history":[],"completed":[]}"#
        let decoded = try JSONDecoder().decode(ResetPingTracker.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.watches["codex.week"]?.provider, "codex")
        XCTAssertNil(decoded.watches["codex.week"]?.lastUsed)
    }

    func testEarlyWeeklyResetWhileLowMatchesDeskRules() {
        var tracker = ResetPingTracker()
        let weekReset = now.addingTimeInterval(4 * 86_400)
        func claude(_ week: Double, at: Date, resetAt: Date) -> UsageSnapshot {
            UsageSnapshot(provider: "claude", capturedAt: at.ISO8601Format(),
                          week: .init(usedPct: week, resetAt: resetAt.ISO8601Format()),
                          contributors: [], skills: [], subagents: [])
        }
        // Start watching a low weekly window (40%).
        let t0 = now
        XCTAssertTrue(tracker.observe([claude(40, at: t0, resetAt: weekReset)], enabled: ["claude"], snoozed: false, now: t0).isEmpty)
        XCTAssertEqual(tracker.watches["claude.week"]?.low, true)
        // Unchanged capturedAt with shifted reset and low reading does NOT fire as early rollover.
        XCTAssertTrue(tracker.observe([claude(0, at: t0, resetAt: weekReset.addingTimeInterval(3 * 86_400))],
                                      enabled: ["claude"], snoozed: false, now: t0.addingTimeInterval(60)).isEmpty,
                      "stale capturedAt must not trigger an early reset")
        // Tiny drop (40 -> 39) with shifted reset before watch.reset is NOT an early reset.
        let t1 = now.addingTimeInterval(120)
        XCTAssertTrue(tracker.observe([claude(39, at: t1, resetAt: weekReset.addingTimeInterval(2 * 86_400))],
                                      enabled: ["claude"], snoozed: false, now: t1).isEmpty,
                      "tiny drop while low must not fire early reset")
        // Real >=20-point drop (60 -> 35) after watch advances above 25% STILL counts as early rollover.
        let t2 = t1.addingTimeInterval(120)
        XCTAssertTrue(tracker.observe([claude(60, at: t2, resetAt: weekReset.addingTimeInterval(2 * 86_400))],
                                      enabled: ["claude"], snoozed: false, now: t2).isEmpty)
        let t3 = t2.addingTimeInterval(120)
        let nextCycle = weekReset.addingTimeInterval(7 * 86_400)
        // Snoozed first: keeps pending watch until snooze ends.
        XCTAssertTrue(tracker.observe([claude(35, at: t3, resetAt: nextCycle)],
                                      enabled: ["claude"], snoozed: true, now: t3).isEmpty)
        let fired = tracker.observe([claude(35, at: t3, resetAt: nextCycle)],
                                    enabled: ["claude"], snoozed: false, now: t3.addingTimeInterval(30))
        XCTAssertEqual(fired.count, 1)
        XCTAssertEqual(ResetPingTracker.words(fired[0], now: t3.addingTimeInterval(30)).title, "Claude weekly window reset")
        // Drop to <25% (say 22% -> 5%) also counts as early weekly reset after cooldown.
        let t4 = t3.addingTimeInterval(4 * 3600)
        _ = tracker.observe([claude(22, at: t4, resetAt: nextCycle)], enabled: ["claude"], snoozed: false, now: t4)
        let t5 = t4.addingTimeInterval(120)
        let underTwentyFive = tracker.observe([claude(5, at: t5, resetAt: nextCycle.addingTimeInterval(7 * 86_400))],
                                              enabled: ["claude"], snoozed: false, now: t5)
        XCTAssertEqual(underTwentyFive.count, 1)
    }

    func testAntigravityClaudeGptSubPoolResetPingsAndV2Windows() throws {
        func geminiJSON(capturedAt: Date,
                        weeklyRemaining: Double, weeklyReset: Date,
                        fiveRemaining: Double, fiveReset: Date,
                        antiCapturedAt: Date? = nil) throws -> UsageSnapshot {
            let antiDate = (antiCapturedAt ?? capturedAt).ISO8601Format()
            let json = """
            {
              "provider": "gemini",
              "capturedAt": "\(capturedAt.ISO8601Format())",
              "week": {"label": "Gemini weekly", "usedPct": 10, "resetAt": "\(weeklyReset.ISO8601Format())"},
              "antigravity": {
                "capturedAt": "\(antiDate)",
                "quota": {
                  "groups": [
                    {
                      "name": "Gemini Models",
                      "buckets": [
                        {"bucketId": "gemini-weekly", "remainingFraction": 0.9, "resetTime": "\(weeklyReset.ISO8601Format())"},
                        {"bucketId": "gemini-5h", "remainingFraction": 0.9, "resetTime": "\(fiveReset.ISO8601Format())"}
                      ]
                    },
                    {
                      "name": "Claude and GPT models",
                      "buckets": [
                        {"bucketId": "3p-weekly", "remainingFraction": \(weeklyRemaining), "resetTime": "\(weeklyReset.ISO8601Format())"},
                        {"bucketId": "3p-5h", "remainingFraction": \(fiveRemaining), "resetTime": "\(fiveReset.ISO8601Format())"}
                      ]
                    }
                  ]
                }
              }
            }
            """
            return try JSONDecoder().decode(UsageSnapshot.self, from: Data(json.utf8))
        }

        var tracker = ResetPingTracker()
        let weekReset = now.addingTimeInterval(5 * 86_400)
        let fiveReset = now.addingTimeInterval(3 * 3600)
        // Stale antigravity.capturedAt (> 6h) & sentinel epoch reset must be ignored.
        let stale = try geminiJSON(capturedAt: now, weeklyRemaining: 0.6, weeklyReset: Date(timeIntervalSince1970: 0),
                                   fiveRemaining: 0.1, fiveReset: fiveReset,
                                   antiCapturedAt: now.addingTimeInterval(-7 * 3600))
        XCTAssertTrue(tracker.observe([stale], enabled: ["gemini"], snoozed: false, now: now).isEmpty)
        XCTAssertTrue(tracker.watches.isEmpty)

        // Fresh read: 3p-weekly (40% used) is watched; 3p-5h (30% used) is ignored until >= 80%.
        let s0 = try geminiJSON(capturedAt: now, weeklyRemaining: 0.6, weeklyReset: weekReset,
                                fiveRemaining: 0.7, fiveReset: fiveReset)
        XCTAssertTrue(tracker.observe([s0], enabled: ["gemini"], snoozed: false, now: now).isEmpty)
        XCTAssertTrue(tracker.watches.keys.contains("gemini.claude-gpt.week"))
        XCTAssertFalse(tracker.watches.keys.contains("gemini.claude-gpt.5h"))

        // Early reset on 3p-weekly before weekReset (5% used) + high 3p-5h (85% used).
        let t1 = now.addingTimeInterval(300)
        let s1 = try geminiJSON(capturedAt: t1, weeklyRemaining: 0.95, weeklyReset: weekReset.addingTimeInterval(7 * 86_400),
                                fiveRemaining: 0.15, fiveReset: fiveReset)
        let weeklyPing = tracker.observe([s1], enabled: ["gemini"], snoozed: false, now: t1)
        XCTAssertEqual(weeklyPing.count, 1)
        let weeklyWords = ResetPingTracker.words(weeklyPing[0], now: t1)
        XCTAssertEqual(weeklyWords.title, "Gemini Claude and GPT weekly window reset")
        XCTAssertTrue(weeklyWords.body.contains("5% used"))
        XCTAssertFalse(weeklyWords.body.contains("Weekly limits"))
        XCTAssertTrue(tracker.watches.keys.contains("gemini.claude-gpt.5h"))

        // Scheduled reset on 3p-5h (0% used) includes weekly-limits caveat.
        let t2 = fiveReset.addingTimeInterval(60)
        let s2 = try geminiJSON(capturedAt: t2, weeklyRemaining: 0.95, weeklyReset: weekReset.addingTimeInterval(7 * 86_400),
                                fiveRemaining: 1.0, fiveReset: t2.addingTimeInterval(18_000))
        let fivePing = tracker.observe([s2], enabled: ["gemini"], snoozed: false, now: t2)
        XCTAssertEqual(fivePing.count, 1)
        let fiveWords = ResetPingTracker.words(fivePing[0], now: t2)
        XCTAssertEqual(fiveWords.title, "Gemini Claude and GPT 5-hour window reset")
        XCTAssertTrue(fiveWords.body.hasPrefix("Fresh window ready (0% used)"))
        XCTAssertTrue(fiveWords.body.contains("Weekly limits may still apply."))

        // Schema-v2 `windows` with `3p-weekly` also triggers sub-pool watch and clears when gemini disabled.
        let v2Reset = t2.addingTimeInterval(4 * 86_400)
        let v2JSON = """
        {
          "schemaVersion": 2,
          "provider": "gemini",
          "capturedAt": "\(t2.addingTimeInterval(120).ISO8601Format())",
          "windows": [
            {"id": "3p-weekly", "label": "Claude and GPT weekly", "kind": "weekly", "usedPct": 45, "resetAt": "\(v2Reset.ISO8601Format())"}
          ]
        }
        """
        let v2Snap = try JSONDecoder().decode(UsageSnapshot.self, from: Data(v2JSON.utf8))
        var v2Tracker = ResetPingTracker()
        XCTAssertTrue(v2Tracker.observe([v2Snap], enabled: ["gemini"], snoozed: false, now: t2.addingTimeInterval(120)).isEmpty)
        XCTAssertTrue(v2Tracker.watches.keys.contains("gemini.claude-gpt.week"))
        _ = v2Tracker.observe([], enabled: ["codex"], snoozed: false, now: t2.addingTimeInterval(180))
        XCTAssertFalse(v2Tracker.watches.keys.contains("gemini.claude-gpt.week"))
    }
}
