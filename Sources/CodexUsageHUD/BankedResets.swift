import Foundation

/// Banked resets and credits each subscription reports. Writers fill a
/// `banked` block from the provider's own account data:
/// - Codex: `rateLimitResetCredits` (count, each reset's expiry) and prepaid credits.
/// - Claude: no banked resets in its usage endpoint; credits are extra usage (cents).
/// - Grok: no banked resets; credits are the prepaid balance (unit not given).
/// - Gemini: nothing; the lane says "none reported".
/// A missing part is never shown as zero, and an old reading says it is old.
extension UsageSnapshot {
    struct Banked: Decodable, Sendable, Equatable {
        var checkedAt: String?
        var resets: Resets?
        var credits: Credits?
        /// Codex only (r1154): whether ordinary use is allowed and when it unlocks.
        var access: Access?

        struct Access: Decodable, Sendable, Equatable {
            var ordinaryAllowed: Bool?
            var reached: String?
            var spendControl: Bool?
            var unlockAt: String?
        }

        struct Resets: Decodable, Sendable, Equatable {
            var count: Int
            var items: [Item]?
        }

        struct Item: Decodable, Sendable, Equatable {
            var id: String
            var title: String?
            var description: String?
            var status: String?
            var grantedAt: String?
            var expiresAt: String?
        }

        struct Credits: Decodable, Sendable, Equatable {
            var kind: String?
            var balance: Double?
            var unit: String?
            var unlimited: Bool?
            var enabled: Bool?
            var used: Double?
            var limit: Double?
            var decimals: Int?
            var empty: Bool?
        }
    }
}

enum BankedDisplay {
    /// A banked reading older than this is shown as old, never as now.
    static let oldAfter: TimeInterval = 3 * 3600

    struct Reset: Identifiable, Equatable, Sendable {
        var id: String
        var title: String
        var expires: Date?
        var soon: Bool
        var detail: String
        var about: String? = nil
    }

    struct Row: Identifiable, Equatable, Sendable {
        var id: String { provider }
        var provider: String
        var name: String
        var resets: String
        var credits: String
        var banked: Int
        var old: Bool
        var items: [Reset]
        /// More the provider reports, one plain line each (r1154): Codex's locked
        /// line, Claude's credits, Fable's share, the week by surface and news.
        var lines: [Line] = []
        var detail: String { [resets, credits].joined(separator: " · ") }
        /// Codex, with a fresh reading and at least one reset banked: the one the
        /// Use a reset button would spend (soonest to expire).
        var spendable: Reset? { provider == "codex" && !old && banked > 0 ? items.first : nil }
        var canUseReset: Bool { provider == "codex" && !old && banked > 0 }
    }

    struct Line: Hashable, Sendable {
        var text: String
        var warn: Bool = false
    }

    static func rows(snapshots: [UsageSnapshot], visibleProviders: [String], now: Date = Date(),
                     claudeBaseline: Set<String>? = ClaudeNews.baseline()) -> [Row] {
        visibleProviders.map { $0.lowercased() }.filter { $0 != "local" }.map { pid in
            let snapshot = UsageInsights.snapshot(for: pid, in: snapshots)
            var out = row(provider: pid, banked: snapshot?.banked, now: now)
            out.lines = ProviderExtras.lines(provider: pid, snapshot: snapshot, row: out, now: now, claudeBaseline: claudeBaseline)
            return out
        }
    }

    static func row(provider: String, banked: UsageSnapshot.Banked?, now: Date = Date()) -> Row {
        let name = UsageInsights.label(for: provider)
        guard let banked else {
            return Row(provider: provider, name: name, resets: "none reported", credits: "", banked: 0, old: false, items: [])
        }
        let checked = UsageInsights.parseDate(banked.checkedAt)
        let age = checked.map { now.timeIntervalSince($0) }
        let old = age.map { $0 > oldAfter } ?? true
        var resets = resetsText(banked.resets, now: now)
        if old {
            resets = age.map { "old reading, \(LaneFreshness.short(max(60, $0))) ago" } ?? "no read time"
        }
        let items = old ? [] : (banked.resets?.items ?? []).map { item -> Reset in
            let expires = UsageInsights.parseDate(item.expiresAt)
            let soon = expires.map { $0.timeIntervalSince(now) <= 24 * 3600 } ?? false
            let when = expires.map { "expires \(dayText($0, now: now))" } ?? "no expiry given"
            return Reset(id: item.id, title: item.title?.isEmpty == false ? item.title! : "Banked reset",
                         expires: expires, soon: soon, detail: when,
                         about: item.description?.isEmpty == false ? item.description : nil)
        }.sorted { ($0.expires ?? .distantFuture) < ($1.expires ?? .distantFuture) }
        return Row(provider: provider, name: name, resets: resets,
                   credits: old ? "" : creditsText(banked.credits),
                   banked: old ? 0 : (banked.resets?.count ?? 0), old: old, items: items)
    }

    static func resetsText(_ resets: UsageSnapshot.Banked.Resets?, now: Date = Date()) -> String {
        guard let resets else { return "no banked resets reported" }
        if resets.count <= 0 { return "none banked" }
        let dates = (resets.items ?? []).compactMap { UsageInsights.parseDate($0.expiresAt) }.filter { $0 > now }.sorted()
        let next = dates.first.map { " · next expires \(dayText($0, now: now))" }
            ?? (resets.items == nil ? " · expiry not given" : " · no expiry given")
        return "\(resets.count) banked" + next
    }

    static func creditsText(_ credits: UsageSnapshot.Banked.Credits?) -> String {
        guard let credits else { return "credits not reported" }
        if credits.kind == "extra-usage" {
            guard let enabled = credits.enabled else { return "extra usage not given" }
            if !enabled { return credits.empty == true ? "extra usage off · out of credits" : "extra usage off" }
            let used = credits.used.map { money($0, credits) }
            let limit = credits.limit.map { money($0, credits) }
            switch (used, limit) {
            case let (u?, l?): return "extra usage on · \(u) of \(l) this month"
            case let (u?, nil): return "extra usage on · \(u) this month"
            default: return "extra usage on"
            }
        }
        if credits.unlimited == true { return "unlimited credits" }
        guard let balance = credits.balance else { return "credit balance not given" }
        if let unit = credits.unit { return "\(number(balance)) \(unit)" }
        return balance == 0 ? "no prepaid balance" : "prepaid balance \(number(balance)), unit not given"
    }

    private static func money(_ minor: Double, _ credits: UsageSnapshot.Banked.Credits) -> String {
        let value = minor / pow(10, Double(credits.decimals ?? 2))
        if credits.unit == "USD" { return String(format: "$%.2f", value) }
        return "\(String(format: "%.2f", value)) \(credits.unit ?? "")".trimmingCharacters(in: .whitespaces)
    }

    private static func number(_ value: Double) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 2
        return f.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// "today 3 PM", "tomorrow 9:30 AM", else "Fri Nov 21, 3 PM".
    static func dayText(_ date: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US")
        time.dateFormat = cal.component(.minute, from: date) == 0 ? "h a" : "h:mm a"
        if cal.isDate(date, inSameDayAs: now) { return "today \(time.string(from: date))" }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(date, inSameDayAs: tomorrow) {
            return "tomorrow \(time.string(from: date))"
        }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US")
        day.dateFormat = "EEE MMM d"
        return "\(day.string(from: date)), \(time.string(from: date))"
    }
}

/// Notices when a banked reset is added, used or expires. The first reading of
/// a lane is the baseline, so nothing already banked pings on first sight, and
/// only a fresh reading newer than the last one can change anything.
struct BankedPingTracker: Codable, Equatable {
    struct Lane: Codable, Equatable {
        var checkedAt: Date
        var count: Int
        var items: [String: Date?]
        var titles: [String: String]
    }
    struct Ping: Codable, Equatable, Identifiable {
        enum Kind: String, Codable { case added, used, expired }
        var id: String
        var provider: String
        var kind: Kind
        var title: String
        var expires: Date?
        var count: Int
    }
    var lanes: [String: Lane] = [:]

    mutating func observe(_ snapshots: [UsageSnapshot], enabled: Set<String>, snoozed: Bool, now: Date) -> [Ping] {
        var pings: [Ping] = []
        for snapshot in snapshots {
            let pid = snapshot.provider.lowercased()
            guard let banked = snapshot.banked, let resets = banked.resets,
                  let checked = UsageInsights.parseDate(banked.checkedAt),
                  checked <= now.addingTimeInterval(60), now.timeIntervalSince(checked) <= BankedDisplay.oldAfter
            else { continue }
            if let prior = lanes[pid], checked <= prior.checkedAt { continue }
            var next = Lane(checkedAt: checked, count: max(0, resets.count), items: [:], titles: [:])
            for item in resets.items ?? [] {
                next.items.updateValue(UsageInsights.parseDate(item.expiresAt), forKey: item.id)
                next.titles[item.id] = item.title?.isEmpty == false ? item.title! : "Banked reset"
            }
            defer { lanes[pid] = next }
            guard let prior = lanes[pid], enabled.contains(pid), !snoozed else { continue }
            let stamp = Int(checked.timeIntervalSince1970)
            if resets.items != nil && !(prior.items.isEmpty && prior.count > 0) {
                for (id, expires) in next.items where !prior.items.keys.contains(id) {
                    pings.append(Ping(id: "banked.\(pid).\(id).added", provider: pid, kind: .added,
                                      title: next.titles[id] ?? "Banked reset", expires: expires, count: next.count))
                }
                for (id, expires) in prior.items where !next.items.keys.contains(id) {
                    let gone: Ping.Kind = (expires.map { $0 <= now } ?? false) ? .expired : .used
                    pings.append(Ping(id: "banked.\(pid).\(id).\(gone.rawValue)", provider: pid, kind: gone,
                                      title: prior.titles[id] ?? "Banked reset", expires: expires, count: next.count))
                }
            } else if next.count != prior.count {
                let kind: Ping.Kind = next.count > prior.count ? .added : .used
                pings.append(Ping(id: "banked.\(pid).count.\(stamp)", provider: pid, kind: kind,
                                  title: "Banked reset", expires: nil, count: next.count))
            }
        }
        return pings
    }

    static func words(_ ping: Ping, now: Date = Date()) -> (title: String, body: String) {
        let name = UsageInsights.label(for: ping.provider)
        let left = ping.count == 1 ? "1 banked reset left" : "\(ping.count) banked resets left"
        switch ping.kind {
        case .added:
            let when = ping.expires.map { "expires \(BankedDisplay.dayText($0, now: now))" } ?? "no expiry given"
            let total = ping.count == 1 ? "1 banked now" : "\(ping.count) banked now"
            return ("\(name) banked a reset", "\(ping.title) · \(when) · \(total).")
        case .used:
            return ("\(name) used a banked reset", "\(ping.title) is gone · \(left).")
        case .expired:
            return ("A banked \(name) reset expired", "\(ping.title) expired unused · \(left).")
        }
    }
}
