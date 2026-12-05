import AppKit
import Foundation
import SwiftUI
import UserNotifications

/// Tracks observed exhaustion, never infers restored quota from the clock alone.
struct ResetPingTracker: Codable {
    /// Minimum forward jump in a window's reset time to count as a new cycle
    /// (blocks seconds/minutes of provider reset-time jitter).
    static let minimumResetAdvance: TimeInterval = 3600
    /// Minimum spacing between two reset pings for the same window.
    static let repeatCooldown: TimeInterval = 3 * 3600

    struct Watch: Codable, Identifiable {
        var id: String
        var provider: String
        var label: String
        var reset: Date
        var exhaustedAt: Date
        /// Set below 80% on weekly/sub-pool-weekly watches (r1151, r2321).
        var low: Bool? = nil
        var lastUsed: Double? = nil
        var observedAt: Date? = nil
        var token: String { "\(id):\(reset.timeIntervalSince1970)" }
    }
    struct Ping: Codable, Identifiable {
        var id: String
        var provider: String
        var label: String
        var date: Date
        var used: Double
        var nextReset: Date? = nil
    }
    var watches: [String: Watch] = [:]
    var history: [Ping] = []
    var completed: [String] = []

    private func recentlyPinged(_ windowId: String, now: Date) -> Bool {
        history.contains { ping in
            guard ping.id.split(separator: ":").first.map(String.init) == windowId else { return false }
            let elapsed = now.timeIntervalSince(ping.date)
            return elapsed >= 0 && elapsed < Self.repeatCooldown
        }
    }

    static func words(_ ping: Ping, now: Date = Date()) -> (title: String, body: String) {
        let provider = UsageInsights.label(for: ping.provider)
        let title = "\(provider) \(ping.label) reset"
        var body = ping.used <= 0 ? "Fresh window ready (0% used)" : "\(StatusItemText.percent(ping.used)) used"
        if let next = ping.nextReset, next > now {
            body += " · next reset \(BankedDisplay.dayText(next, now: now))"
        }
        body += "."
        if ping.label == "short window" || ping.label.hasSuffix("5-hour window") {
            body += " Weekly limits may still apply."
        }
        return (title, body)
    }

    private struct TrackedWindow {
        var role: String
        var label: String
        var isShort: Bool
        var metric: UsageSnapshot.WindowMetric
    }

    private static func poolDescriptor(id rawId: String?, name rawName: String?) -> (role: String, name: String)? {
        let lowerId = (rawId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleaned = (rawName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+models$"#, with: "", options: [.regularExpression, .caseInsensitive])
        let lowerName = cleaned.lowercased()
        if lowerId == "gemini" || lowerId.hasPrefix("gemini-") || lowerName == "gemini" { return nil }
        if lowerId == "claude-gpt" || lowerId.hasPrefix("3p-") || (lowerName.contains("claude") && lowerName.contains("gpt")) {
            return ("claude-gpt", cleaned.isEmpty || lowerName.contains("(agy)") ? "Claude and GPT" : cleaned)
        }
        let basis = lowerId.isEmpty ? lowerName : lowerId
        let slug = basis.replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !slug.isEmpty else { return nil }
        return (slug, cleaned.isEmpty ? slug.capitalized : cleaned)
    }

    private static func trackedWindows(for snapshot: UsageSnapshot) -> [TrackedWindow] {
        let geminiDaily = snapshot.provider == "gemini"
            && snapshot.week?.label != nil
            && snapshot.week?.label?.lowercased().contains("week") != true
        var result: [TrackedWindow] = []
        var seenRoles: Set<String> = ["session", "week", "fable"]
        let base: [(String, String, Bool, UsageSnapshot.WindowMetric?)] = [
            ("session", "short window", true, snapshot.currentSession),
            ("week", geminiDaily ? "daily window" : "weekly window", false, snapshot.week),
            ("fable", "Fable weekly window", false, snapshot.weekFable)
        ]
        for (role, label, isShort, metric) in base {
            if let metric { result.append(.init(role: role, label: label, isShort: isShort, metric: metric)) }
        }
        let agCapture = snapshot.antigravity?.capturedAt ?? snapshot.eventAt ?? snapshot.capturedAt ?? snapshot.updatedAt
        for group in snapshot.antigravity?.quota?.groups ?? [] {
            for bucket in group.buckets ?? [] {
                guard let pool = poolDescriptor(id: bucket.bucketId ?? bucket.id ?? group.id, name: group.displayName) else { continue }
                let win = (bucket.window ?? bucket.bucketId ?? bucket.id ?? "").lowercased()
                let isShort = win.contains("5h") || win.contains("session")
                guard isShort || win.contains("week"),
                      let rem = bucket.remainingFraction, rem.isFinite, rem >= 0, rem <= 1 else { continue }
                let role = "\(pool.role).\(isShort ? "5h" : "week")"
                guard seenRoles.insert(role).inserted else { continue }
                let label = "\(pool.name) \(isShort ? "5-hour" : "weekly") window"
                let metric = UsageSnapshot.WindowMetric(
                    label: label, usedPct: max(0, min(100, (1 - rem) * 100)),
                    resetAt: bucket.resetTime ?? bucket.resetAt,
                    id: bucket.bucketId ?? bucket.id,
                    eventAt: agCapture
                )
                result.append(.init(role: role, label: label, isShort: isShort, metric: metric))
            }
        }
        for window in snapshot.windows where UsageSnapshot.isForeignPoolWindow(window, provider: snapshot.provider) {
            guard let pool = poolDescriptor(id: window.id, name: window.label) else { continue }
            let text = "\(window.id ?? "") \(window.label ?? "")".lowercased()
            let isShort = text.contains("5h") || text.contains("session")
            let role = "\(pool.role).\(isShort ? "5h" : "week")"
            guard seenRoles.insert(role).inserted else { continue }
            let label = "\(pool.name) \(isShort ? "5-hour" : "weekly") window"
            result.append(.init(role: role, label: label, isShort: isShort, metric: window))
        }
        for poolRow in snapshot.pools ?? [] {
            guard let pool = poolDescriptor(id: poolRow.role ?? poolRow.id, name: poolRow.name) else { continue }
            let win = (poolRow.window ?? "").lowercased()
            let isShort = win.contains("5h") || win.contains("session")
            let role = "\(pool.role).\(isShort ? "5h" : "week")"
            guard seenRoles.insert(role).inserted,
                  let used = poolRow.usedPct ?? poolRow.remainingFraction.map({ (1 - $0) * 100 }) else { continue }
            let label = "\(pool.name) \(isShort ? "5-hour" : "weekly") window"
            let metric = UsageSnapshot.WindowMetric(label: label, usedPct: max(0, min(100, used)), resetAt: poolRow.resetAt, eventAt: agCapture)
            result.append(.init(role: role, label: label, isShort: isShort, metric: metric))
        }
        return result
    }

    mutating func observe(_ snapshots: [UsageSnapshot], enabled: Set<String>, snoozed: Bool, now: Date) -> [Ping] {
        watches = watches.filter { enabled.contains($0.value.provider) && now.timeIntervalSince($0.value.reset) < 24 * 3600 }
        var pings: [Ping] = []
        for snapshot in snapshots where enabled.contains(snapshot.provider) {
            for item in Self.trackedWindows(for: snapshot) {
                let metric = item.metric
                guard !metric.isExpired, !metric.isUnknown,
                      let used = metric.usedPct, used.isFinite, used >= 0,
                      let observed = UsageInsights.parseDate(metric.eventAt ?? metric.capturedAt ?? snapshot.eventAt ?? snapshot.capturedAt ?? snapshot.updatedAt),
                      observed <= now, now.timeIntervalSince(observed) <= 15 * 60,
                      let reset = UsageInsights.resetDate(for: metric, now: now), reset > now
                else { continue }
                let id = "\(snapshot.provider).\(item.role)"
                if let watch = watches[id] {
                    let resetAdvanced = reset.timeIntervalSince(watch.reset) > Self.minimumResetAdvance
                    let droppedOrFresh = watch.lastUsed.map { used < $0 || used < 25 } ?? true
                    let passedReset = now >= watch.reset && observed >= watch.reset && resetAdvanced && used < 100 && droppedOrFresh
                    let freshRead = watch.observedAt.map { observed > $0 } ?? true
                    let droppedEarly: Bool = {
                        guard let prevUsed = watch.lastUsed else { return watch.low != true && used < 25 }
                        return used < prevUsed && (used < 25 || (prevUsed - used) >= 20)
                    }()
                    let earlyRollover = freshRead && resetAdvanced && used < 100 && droppedEarly
                    if passedReset || earlyRollover {
                        if snoozed {
                            // Keep the pending watch intact until snooze ends, even if the new cycle is already >0% used.
                            continue
                        }
                        if !completed.contains(watch.token) && !recentlyPinged(id, now: now) {
                            let ping = Ping(id: watch.token, provider: snapshot.provider, label: item.label,
                                            date: now, used: used, nextReset: reset)
                            pings.append(ping)
                            history.insert(ping, at: 0)
                            completed.append(watch.token)
                        }
                        watches.removeValue(forKey: id)
                    }
                }
                if used >= 80 || (!item.isShort && used > 0) {
                    let prior = watches[id]
                    let sameCycle = prior.map { abs(reset.timeIntervalSince($0.reset)) <= Self.minimumResetAdvance } ?? false
                    let watch = Watch(id: id, provider: snapshot.provider, label: item.label, reset: reset,
                                      exhaustedAt: prior?.exhaustedAt ?? now,
                                      low: (sameCycle && prior?.low == nil) ? nil : (used < 80 ? true : nil),
                                      lastUsed: used, observedAt: observed)
                    if !completed.contains(watch.token) { watches[id] = watch }
                }
            }
        }
        history = Array(history.prefix(20))
        completed = Array(completed.suffix(100))
        return pings
    }
}

@MainActor
final class ResetPingController: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let providers = ["claude", "codex", "gemini", "grok"]
    @Published private(set) var enabled: Set<String>
    @Published private(set) var tracker: ResetPingTracker
    @Published private(set) var banked: BankedPingTracker
    @Published private(set) var snoozeUntil: Date?
    @Published private(set) var notice: String?
    /// True once the person has turned banners off in System Settings: only
    /// they can turn them back on there. False while macOS was never asked.
    @Published private(set) var needsSystemSettings = false
    private let defaults: UserDefaults
    private var checking = false
    private var askedThisLaunch = false
    static let deniedNotice = "Banners for Usage HUD are off in System Settings › Notifications."
    static let notAskedNotice = "Usage HUD hasn't been allowed to show reset banners yet."
    private static let notificationsSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
    private let key = "usageHUD.resetPing."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = Set(defaults.stringArray(forKey: "usageHUD.resetPing.enabled") ?? [])
        tracker = defaults.data(forKey: "usageHUD.resetPing.tracker")
            .flatMap { try? JSONDecoder().decode(ResetPingTracker.self, from: $0) } ?? ResetPingTracker()
        banked = defaults.data(forKey: "usageHUD.resetPing.banked")
            .flatMap { try? JSONDecoder().decode(BankedPingTracker.self, from: $0) } ?? BankedPingTracker()
        snoozeUntil = defaults.object(forKey: "usageHUD.resetPing.snooze") as? Date
        super.init()
    }

    func setEnabled(_ provider: String, _ value: Bool) {
        if value {
            enabled.insert(provider)
            Task { await requestPermission() }
        } else {
            enabled.remove(provider)
            tracker.watches = tracker.watches.filter { $0.value.provider != provider }
        }
        save()
    }

    func disableAll() {
        enabled.removeAll()
        tracker.watches.removeAll()
        snoozeUntil = nil
        save()
    }

    /// The panel's fix button. macOS lists an app under Notifications only
    /// after it asks, so a never-asked app is asked now (the system prompt);
    /// one the person switched off goes to the Settings page instead.
    func fixPermission() {
        Task {
            // Ask first even when macOS reports "denied": an app it never
            // registered also reads as denied, and only an ask lists it.
            await requestPermission()
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            if status == .denied, let url = Self.notificationsSettingsURL {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func requestPermission() async {
        do {
            let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
            needsSystemSettings = !allowed
            notice = allowed ? nil : Self.deniedNotice
        } catch {
            // Keep the real reason: an unsigned or ad-hoc build is refused
            // here and never appears in System Settings at all.
            needsSystemSettings = false
            notice = "macOS would not register Usage HUD for banners: \(error.localizedDescription)"
        }
    }

    func snooze(now: Date = Date()) {
        snoozeUntil = now.addingTimeInterval(3600)
        save()
    }

    func resume() {
        snoozeUntil = nil
        save()
    }

    /// Called from the running app's existing refresh, including while its panel is closed.
    func process(_ snapshots: [UsageSnapshot]) {
        guard !enabled.isEmpty, !checking else { return }
        checking = true
        Task {
            defer { checking = false }
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            var status = await center.notificationSettings().authorizationStatus
            // Pings were switched on but macOS was never asked (or the ask was
            // lost to an earlier build, which reads as "denied"): ask once per
            // launch so the app gets listed in System Settings. A real "off"
            // in Settings makes this ask return false with no prompt.
            if status == .notDetermined || status == .denied, !askedThisLaunch {
                askedThisLaunch = true
                await requestPermission()
                status = await center.notificationSettings().authorizationStatus
            }
            let authorized = status == .authorized || status == .provisional
            switch status {
            case .authorized, .provisional:
                notice = nil
                needsSystemSettings = false
            case .denied:
                notice = Self.deniedNotice
                needsSystemSettings = true
            default:
                // Keep a specific refusal reason from requestPermission.
                if notice == nil || notice == Self.deniedNotice { notice = Self.notAskedNotice }
                needsSystemSettings = false
            }
            let now = Date()
            let connected = ProviderPreferences.selection().connected
            let held = !authorized || (snoozeUntil.map { $0 > now } ?? false)
            let pings = tracker.observe(snapshots, enabled: enabled.intersection(connected), snoozed: held, now: now)
            let bankedPings = banked.observe(snapshots, enabled: enabled.intersection(connected), snoozed: held, now: now)
            // Claude's first reading is the baseline; a slot that later carries a value is told once (r1154).
            let claude = UsageInsights.snapshot(for: "claude", in: snapshots)?.reported
            let slotNews = ClaudeNews.observe(claude, now: now)
            // Persist deduplication before submission so a restart cannot repeat a ping.
            save()
            for ping in pings {
                guard enabled.contains(ping.provider) else { continue }
                let words = ResetPingTracker.words(ping, now: now)
                let content = UNMutableNotificationContent()
                content.title = words.title
                content.body = words.body
                // Intentionally no sound or badge.
                do {
                    try await center.add(UNNotificationRequest(identifier: "reset.\(ping.id)", content: content, trigger: nil))
                } catch {
                    notice = "Reset detected, but the banner could not be delivered: \(error.localizedDescription)"
                }
            }
            for ping in bankedPings where enabled.contains(ping.provider) {
                let words = BankedPingTracker.words(ping, now: now)
                let content = UNMutableNotificationContent()
                content.title = words.title
                content.body = words.body
                do {
                    try await center.add(UNNotificationRequest(identifier: ping.id, content: content, trigger: nil))
                } catch {
                    notice = "Banked reset changed, but the banner could not be delivered: \(error.localizedDescription)"
                }
            }
            for name in slotNews where enabled.contains("claude") && connected.contains("claude") && !held {
                let content = UNMutableNotificationContent()
                content.title = "Claude reports something new: \(name)"
                content.body = claude?.values?[name] ?? "A part of Claude's usage reply that was empty now carries a value."
                do {
                    try await center.add(UNNotificationRequest(identifier: "claude.slot.\(name)", content: content, trigger: nil))
                } catch {
                    notice = "Claude reported something new, but the banner could not be delivered: \(error.localizedDescription)"
                }
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    private func save() {
        defaults.set(Array(enabled).sorted(), forKey: key + "enabled")
        defaults.set(try? JSONEncoder().encode(tracker), forKey: key + "tracker")
        defaults.set(try? JSONEncoder().encode(banked), forKey: key + "banked")
        defaults.set(snoozeUntil, forKey: key + "snooze")
    }
}

/// Reset-ping rows for the Settings window's grouped form: one labeled
/// switch per lane, then snooze, live watches, any notice and today's resets.
struct ResetPingCard: View {
    @ObservedObject var controller: ResetPingController
    let providers: [String]

    var body: some View {
        ForEach(providers, id: \.self) { provider in
            Toggle("Ping when \(UsageInsights.label(for: provider)) resets or banks a reset", isOn: Binding(
                get: { controller.enabled.contains(provider) },
                set: { controller.setEnabled(provider, $0) }
            ))
        }
        if providers.isEmpty {
            Text("Show a lane to get reset pings for it.")
                .foregroundStyle(.secondary)
        }
        if !controller.enabled.isEmpty {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if let until = controller.snoozeUntil, until > context.date {
                    LabeledContent {
                        Button("Resume") { controller.resume() }
                    } label: {
                        Text("Pings snoozed")
                        Text("Until \(until.formatted(date: .omitted, time: .shortened))")
                    }
                } else {
                    LabeledContent {
                        Button("Snooze 1 hour") { controller.snooze() }
                    } label: {
                        Text("Snooze")
                        Text("Holds every ping for one hour.")
                    }
                }
            }
            if controller.enabled.count > 1 {
                LabeledContent {
                    Button("Turn all off") { controller.disableAll() }
                } label: {
                    Text("All reset pings")
                    Text("Quiet this app if another tool notifies you.")
                }
            }
        }
        ForEach(controller.tracker.watches.values.sorted { $0.reset < $1.reset }) { watch in
            LabeledContent("\(UsageInsights.label(for: watch.provider)) · \(watch.label)") {
                if watch.reset > Date() {
                    Text(watch.reset, style: .timer).monospacedDigit()
                } else {
                    Text("Waiting for a fresh reading").foregroundStyle(.secondary)
                }
            }
        }
        if let notice = controller.notice {
            LabeledContent {
                Button(controller.needsSystemSettings ? "Open Settings" : "Allow") { controller.fixPermission() }
            } label: {
                Label {
                    Text(notice).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
        }
        let today = controller.tracker.history.filter { Calendar.current.isDateInToday($0.date) }
        if !today.isEmpty {
            LabeledContent("Resets today") {
                VStack(alignment: .trailing, spacing: 2) {
                    ForEach(today.prefix(3)) { ping in
                        Text("\(ping.date.formatted(date: .omitted, time: .shortened)) · \(UsageInsights.label(for: ping.provider)) \(ping.label)")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

