import AppKit
import Foundation

/// What the providers report beyond their windows, put to use (r1154):
/// - Codex: a plain locked line (ordinary use not allowed, its unlock time and
///   the resets banked), and a Use a reset button that spends one only on the
///   person's own tap, after a message box.
/// - Claude: credits and auto-reload from `spend`, Fable's share of the week,
///   where the week went by surface, a locked reason, and any top-level slot
///   that was empty at the first reading and now carries a value, as news.
/// A part the provider does not report says so; an old reading says how old.
extension UsageSnapshot {
    struct Reported: Decodable, Sendable, Equatable {
        var checkedAt: String?
        var slots: [String: Bool]?
        var values: [String: String]?
        var credits: Credits?
        var fableShare: Share?
        var breakdown: Breakdown?
        var lockedReason: String?

        struct Credits: Decodable, Sendable, Equatable {
            var enabled: Bool?
            var balance: Amount?
            var autoReload: Bool?
            var canBuy: Bool?
        }

        struct Amount: Decodable, Sendable, Equatable {
            var minor: Double
            var unit: String?
            var decimals: Int?
        }

        struct Share: Decodable, Sendable, Equatable {
            var used: Double
            var allowance: Double
        }

        struct Breakdown: Decodable, Sendable, Equatable {
            var since: String?
            var rows: [Row]
        }

        struct Row: Decodable, Sendable, Equatable {
            var name: String
            var share: Double?
            var ofLimit: Double
        }
    }
}

enum ProviderExtras {
    static func lines(provider: String, snapshot: UsageSnapshot?, row: BankedDisplay.Row, now: Date = Date(),
                      claudeBaseline: Set<String>?) -> [BankedDisplay.Line] {
        switch provider {
        case "codex": return codexLines(snapshot?.banked, row: row, now: now)
        case "claude": return claudeLines(snapshot?.reported, now: now, baseline: claudeBaseline)
        default: return []
        }
    }

    /// "Locked until today 5:40 PM · none banked", only from a fresh reading.
    static func codexLines(_ banked: UsageSnapshot.Banked?, row: BankedDisplay.Row, now: Date) -> [BankedDisplay.Line] {
        guard !row.old, let access = banked?.access else { return [] }
        var out: [BankedDisplay.Line] = []
        if access.ordinaryAllowed == false {
            let unlock = UsageInsights.parseDate(access.unlockAt).flatMap { $0 > now ? $0 : nil }
            let until = unlock.map { "Locked until \(BankedDisplay.dayText($0, now: now))" } ?? "Locked · unlock time not given"
            let held = row.banked == 0 ? "none banked" : row.banked == 1 ? "1 reset banked, Use a reset unlocks it now"
                : "\(row.banked) resets banked, Use a reset unlocks it now"
            out.append(.init(text: "\(until) · \(held)", warn: true))
        }
        if access.spendControl == true { out.append(.init(text: "Spend limit reached", warn: true)) }
        return out
    }

    static func claudeLines(_ reported: UsageSnapshot.Reported?, now: Date, baseline: Set<String>?) -> [BankedDisplay.Line] {
        guard let reported else { return [] }
        let checked = UsageInsights.parseDate(reported.checkedAt)
        guard let checked, now.timeIntervalSince(checked) <= BankedDisplay.oldAfter else {
            let age = checked.map { "old reading, \(LaneFreshness.short(max(60, now.timeIntervalSince($0)))) ago" } ?? "no read time"
            return [.init(text: "More from Claude: \(age)", warn: true)]
        }
        var out: [BankedDisplay.Line] = ClaudeNews.newSlots(reported, baseline: baseline).map { name in
            let value = reported.values?[name].map { ": \($0)" } ?? ""
            return .init(text: "Claude reports something new: \(name)\(value)", warn: true)
        }
        if let reason = reported.lockedReason, !reason.isEmpty { out.append(.init(text: "Locked: \(reason)", warn: true)) }
        if let c = reported.credits {
            let balance = c.balance.map(money) ?? "not reported"
            let reload = c.autoReload.map { $0 ? "on" : "off" } ?? "not reported"
            out.append(.init(text: "Credit balance \(balance) · auto-reload \(reload)"))
        }
        if let share = reported.fableShare {
            out.append(.init(text: "Fable: \(number(share.used)) of its \(number(share.allowance)) points of the week"))
        }
        if let rows = reported.breakdown?.rows, !rows.isEmpty {
            out.append(.init(text: "Week by surface: " + rows.map { "\($0.name) \(number($0.ofLimit))%" }.joined(separator: ", ") + " of the limit"))
        }
        return out
    }

    static func money(_ amount: UsageSnapshot.Reported.Amount) -> String {
        let value = amount.minor / pow(10, Double(amount.decimals ?? 2))
        if amount.unit == "USD" { return String(format: "$%.2f", value) }
        return "\(String(format: "%.2f", value)) \(amount.unit ?? "")".trimmingCharacters(in: .whitespaces)
    }

    static func number(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }
}

/// The names of Claude's top-level slots that carried a value at the first
/// reading on this Mac. A slot outside that set that carries a value now is news.
enum ClaudeNews {
    /// Slots the HUD already shows in its own words; never news.
    static let shown: Set<String> = ["limits", "five_hour", "seven_day", "extra_usage", "spend", "seven_day_breakdown",
                                     "weekly_scoped_shares", "member_dashboard_available"]
    static let baselineKey = "usageHUD.claudeSlots.baseline"
    static let toldKey = "usageHUD.claudeSlots.told"

    static func baseline(_ defaults: UserDefaults = .standard) -> Set<String>? {
        defaults.stringArray(forKey: baselineKey).map(Set.init)
    }

    static func newSlots(_ reported: UsageSnapshot.Reported, baseline: Set<String>?) -> [String] {
        guard let baseline, let slots = reported.slots else { return [] }
        return slots.filter { $0.value && !baseline.contains($0.key) && !shown.contains($0.key) }.map(\.key).sorted()
    }

    /// Records the baseline on the first fresh reading, and returns the slots
    /// that are news and not yet told. Each is told once, ever.
    static func observe(_ reported: UsageSnapshot.Reported?, now: Date, defaults: UserDefaults = .standard) -> [String] {
        guard let reported, let slots = reported.slots, let checked = UsageInsights.parseDate(reported.checkedAt),
              now.timeIntervalSince(checked) <= BankedDisplay.oldAfter else { return [] }
        guard let base = baseline(defaults) else {
            defaults.set(slots.filter(\.value).map(\.key).sorted(), forKey: baselineKey)
            return []
        }
        var told = Set(defaults.stringArray(forKey: toldKey) ?? [])
        let fresh = newSlots(reported, baseline: base).filter { !told.contains($0) }
        told.formUnion(fresh)
        if !fresh.isEmpty { defaults.set(told.sorted(), forKey: toldKey) }
        return fresh
    }
}

/// Spends one banked Codex reset through the signed-in Codex CLI, with a fresh
/// idempotency key per tap. Only UseResetFlow calls it, after his Use it.
enum CodexResetSpender {
    enum Outcome: Equatable {
        case reset, nothingToReset, noCredit, alreadyRedeemed
        case failed(String)
    }

    static func helper(fileManager fm: FileManager = .default) -> URL? {
        [BundledHelpers.bundledBinDirectory()?.appendingPathComponent("bloom-usage-codex-use-reset"),
         UsagePaths.supportDirectory.appendingPathComponent("bin/bloom-usage-codex-use-reset")]
            .compactMap { $0 }.first { fm.isExecutableFile(atPath: $0.path) }
    }

    static func spend(creditId: String?, key: String = UUID().uuidString, helper: URL,
                      environment: [String: String] = ProcessInfo.processInfo.environment,
                      timeout: TimeInterval = 30) -> Outcome {
        let process = Process()
        let node = helper.deletingLastPathComponent().appendingPathComponent("bloom-node")
        if FileManager.default.isExecutableFile(atPath: node.path) {
            process.executableURL = node
            process.arguments = [helper.path]
        } else {
            process.executableURL = helper
            process.arguments = []
        }
        process.arguments! += ["--tap", "--key", key] + (creditId.map { ["--credit", $0] } ?? [])
        var env = environment
        let home = UsagePaths.home.path
        env["PATH"] = [helper.deletingLastPathComponent().path, "\(home)/.local/bin", "\(home)/.npm-global/bin",
                       "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", env["PATH"] ?? ""].joined(separator: ":")
        process.environment = env
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return .failed("Usage HUD could not start its Codex helper.") }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning { process.terminate(); return .failed("Codex did not answer in time.") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        return outcome(from: data)
    }

    static func outcome(from data: Data) -> Outcome {
        guard let line = String(data: data, encoding: .utf8)?.split(separator: "\n").last,
              let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            return .failed("Codex gave no answer.")
        }
        switch json["outcome"] as? String {
        case "reset": return .reset
        case "nothingToReset": return .nothingToReset
        case "noCredit": return .noCredit
        case "alreadyRedeemed": return .alreadyRedeemed
        default: return .failed((json["error"] as? String) ?? "Codex gave no answer.")
        }
    }

    static func words(_ outcome: Outcome) -> (title: String, body: String) {
        switch outcome {
        case .reset: return ("Codex is reset", "One banked reset was used. Codex's limits start fresh now.")
        case .nothingToReset: return ("Nothing to reset", "Codex has no limit to reset right now, so your banked reset was kept.")
        case .noCredit: return ("No banked reset", "Codex says there is no banked reset to use.")
        case .alreadyRedeemed: return ("Already used", "This tap's reset was already used.")
        case .failed(let why): return ("The reset was not used", "\(why) Nothing was spent.")
        }
    }
}

/// The message box behind Use a reset. Only this tap spends one.
@MainActor
enum UseResetFlow {
    static func confirm(row: BankedDisplay.Row, state: UsageState) {
        guard row.canUseReset else { return }
        AppMenu.bringAppForward()
        let pick = row.spendable
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Use a banked Codex reset?"
        let name = pick.map { "\($0.title), \($0.detail)." } ?? "Codex did not name the reset; it picks the next one."
        let what = pick?.about ?? "It resets Codex's usage limits now, so you can keep working before the usual reset."
        let left = row.banked == 1 ? "This is your only banked reset." : "You have \(row.banked) banked."
        alert.informativeText = "\(name)\n\n\(what) \(left) It can't be undone."
        alert.addButton(withTitle: "Use it")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let helper = CodexResetSpender.helper() else {
            return tell(.failed("This copy of Usage HUD has no Codex helper. Open Settings and choose Set up."), state: state)
        }
        let credit = pick?.id
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                CodexResetSpender.spend(creditId: credit, helper: helper)
            }.value
            tell(outcome, state: state)
        }
    }

    private static func tell(_ outcome: CodexResetSpender.Outcome, state: UsageState) {
        let words = CodexResetSpender.words(outcome)
        let alert = NSAlert()
        alert.alertStyle = outcome == .reset ? .informational : .warning
        alert.messageText = words.title
        alert.informativeText = words.body
        alert.addButton(withTitle: "OK")
        alert.runModal()
        state.forceBudgetRefresh()
    }
}
