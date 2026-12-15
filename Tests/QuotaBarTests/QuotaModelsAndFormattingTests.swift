import XCTest
@testable import QuotaBarCore

final class QuotaModelsAndFormattingTests: XCTestCase {
    func testQuotaWindowClampsAndComputesSeverity() {
        XCTAssertEqual(QuotaWindow(remainingPercent: -5, resetsAt: nil).remainingPercent, 0)
        XCTAssertEqual(QuotaWindow(remainingPercent: 105.4, resetsAt: nil).remainingPercent, 100)
        XCTAssertEqual(QuotaWindow(remainingPercent: .nan, resetsAt: nil).remainingPercent, 0)

        XCTAssertEqual(QuotaWindow(remainingPercent: 30.1, resetsAt: nil).severity, .normal)
        XCTAssertEqual(QuotaWindow(remainingPercent: 30.0, resetsAt: nil).severity, .warning)
        XCTAssertEqual(QuotaWindow(remainingPercent: 10.1, resetsAt: nil).severity, .warning)
        XCTAssertEqual(QuotaWindow(remainingPercent: 10.0, resetsAt: nil).severity, .critical)
        XCTAssertEqual(QuotaWindow(remainingPercent: 0.0, resetsAt: nil).severity, .critical)
    }

    func testParseISO8601HandlesFractionalAndWholeSeconds() {
        XCTAssertNotNil(QuotaFormatting.parseISO8601("2026-12-16T03:59:59.947342+00:00"))
        XCTAssertNotNil(QuotaFormatting.parseISO8601("2026-12-21T01:44:46Z"))
        XCTAssertNil(QuotaFormatting.parseISO8601(""))
        XCTAssertNil(QuotaFormatting.parseISO8601(nil))
    }

    func testResetTextFormatsVietnameseCountdownsAndEdgeCases() {
        let tz = TimeZone(secondsFromGMT: 7 * 3600)!
        let now = QuotaFormatting.parseISO8601("2026-12-15T08:50:00Z")!

        // Inactive 5h session (resetsAt == nil, 100% remaining)
        let inactive = QuotaWindow(remainingPercent: 100, resetsAt: nil)
        XCTAssertEqual(QuotaFormatting.resetText(for: inactive, now: now, timeZone: tz, includeClockTime: false), "Chưa bắt đầu phiên")

        // Past reset timestamp (rollover lag)
        let past = QuotaWindow(remainingPercent: 50, resetsAt: now.addingTimeInterval(-180))
        XCTAssertEqual(QuotaFormatting.resetText(for: past, now: now, timeZone: tz, includeClockTime: false), "Sắp reset")

        // Hours + minutes (2h 55m)
        let fiveHour = QuotaWindow(remainingPercent: 87, resetsAt: now.addingTimeInterval(2 * 3600 + 55 * 60))
        XCTAssertEqual(QuotaFormatting.resetText(for: fiveHour, now: now, timeZone: tz, includeClockTime: false), "Reset sau 2g 55p")

        // Days + hours with local clock time (2026-12-21T01:44:46Z = 08:44 Mon ICT -> T2 08:44)
        let weekly = QuotaWindow(remainingPercent: 56, resetsAt: QuotaFormatting.parseISO8601("2026-12-21T01:44:46Z")!)
        XCTAssertEqual(QuotaFormatting.resetText(for: weekly, now: now, timeZone: tz, includeClockTime: true), "Reset sau 5n 16g · T2 08:44")
    }

    func testRelativeUpdatedTextAndTooltip() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(QuotaFormatting.relativeUpdatedText(from: now.addingTimeInterval(-20), now: now), "Vừa xong")
        XCTAssertEqual(QuotaFormatting.relativeUpdatedText(from: now.addingTimeInterval(-180), now: now), "3p trước")
        XCTAssertEqual(QuotaFormatting.relativeUpdatedText(from: nil, now: now), "Chưa cập nhật")

        let c = ProviderState(quota: ProviderQuota(fiveHour: .init(remainingPercent: 63, resetsAt: nil), weekly: .init(remainingPercent: 18, resetsAt: nil), planLabel: "Team", fetchedAt: now))
        let a = ProviderState(quota: ProviderQuota(fiveHour: .init(remainingPercent: 87, resetsAt: nil), weekly: .init(remainingPercent: 56, resetsAt: nil), planLabel: "Gemini", fetchedAt: now))
        XCTAssertEqual(QuotaFormatting.tooltipText(claude: c, antigravity: a), "Claude: 5h còn 63% · Weekly còn 18%\nAntigravity (Gemini): 5h còn 87% · Weekly còn 56%")
    }

    func testProviderQuotaZeroesFiveHourWhenWeeklyExhausted() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let exhausted = ProviderQuota(
            fiveHour: QuotaWindow(remainingPercent: 100, resetsAt: nil),
            weekly: QuotaWindow(remainingPercent: 0, resetsAt: now.addingTimeInterval(3600)),
            planLabel: "Team",
            fetchedAt: now
        )
        XCTAssertEqual(exhausted.fiveHour.remainingPercent, 0)
        XCTAssertEqual(exhausted.fiveHour.severity, .critical)
        XCTAssertEqual(exhausted.weekly.remainingPercent, 0)

        let active = ProviderQuota(
            fiveHour: QuotaWindow(remainingPercent: 80, resetsAt: nil),
            weekly: QuotaWindow(remainingPercent: 25, resetsAt: now.addingTimeInterval(3600)),
            planLabel: "Team",
            fetchedAt: now
        )
        XCTAssertEqual(active.fiveHour.remainingPercent, 80)
        XCTAssertEqual(active.fiveHour.severity, .normal)
    }
}
