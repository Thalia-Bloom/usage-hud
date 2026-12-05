import XCTest
@testable import CodexUsageHUD

final class PercentFormatTests: XCTestCase {
    func testPanelAndSetupUseMenuBarPercentRules() {
        let cases: [(Double, String)] = [
            (99.6, "99%"),
            (0.3, "<1%"),
            (42, "42%"),
            (100, "100%"),
            (.nan, "--")
        ]

        for (value, expected) in cases {
            XCTAssertEqual(formatPercent(value), expected, "Panel percent for \(value)")
            XCTAssertEqual(LaneSetupScoring.percentText(value), expected, "Setup percent for \(value)")
        }
    }

    func testSmallUsageStaysVisibleAcrossSecondaryDisplays() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let lanes = [
            HeroVerdict.Lane(name: "Claude", used: 85, paceStatus: "RUNNING HOT", fresh: true),
            HeroVerdict.Lane(name: "Gemini", used: 0.02, paceStatus: "ON PACE", fresh: true),
        ]
        XCTAssertEqual(HeroVerdict.alternative(mode: "yellow", primary: "Claude", lanes: lanes),
                       "Gemini has room · <1% used")

        let ping = ResetPingTracker.Ping(id: "gemini:week:1", provider: "gemini", label: "weekly window",
                                         date: now, used: 0.2, nextReset: nil)
        XCTAssertEqual(ResetPingTracker.words(ping, now: now).body, "<1% used.")

        XCTAssertEqual(LaneSpeech.spokenPercent(0.02), "less than 1 percent")
        XCTAssertEqual(LaneSpeech.spokenPercent(99.6), "99 percent")

        let cloudSmall = ICloudUsageSnapshot.Window.make(label: "Week", usedPct: 0.02, resetAt: nil, readAt: now, now: now)
        let cloudNearFull = ICloudUsageSnapshot.Window.make(label: "Week", usedPct: 99.96, resetAt: nil, readAt: now, now: now)
        XCTAssertEqual(cloudSmall.usedPct, 0.1)
        XCTAssertEqual(cloudNearFull.usedPct, 99.9)

        XCTAssertEqual(AgentSummary.round1(0.02), 0.1)
        XCTAssertEqual(AgentSummary.round1(99.96), 99.9)
        XCTAssertEqual(AgentRoomAdvice.formatPercent(0.02), "<0.1%")
        XCTAssertEqual(AgentRoomAdvice.formatPercent(99.96), "99.9%")
    }
}
