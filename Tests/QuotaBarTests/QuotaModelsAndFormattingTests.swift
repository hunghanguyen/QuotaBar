import XCTest
@testable import QuotaBarCore

final class QuotaModelsAndFormattingTests: XCTestCase {
    func testQuotaWindowClampsAndComputesSeverity() {
        XCTAssertEqual(QuotaWindow(usedPercent: -5, resetsAt: nil).usedPercent, 0)
        XCTAssertEqual(QuotaWindow(usedPercent: 105.4, resetsAt: nil).usedPercent, 100)
        XCTAssertEqual(QuotaWindow(usedPercent: .nan, resetsAt: nil).usedPercent, 0)

        XCTAssertEqual(QuotaWindow(usedPercent: 69.9, resetsAt: nil).severity, .normal)
        XCTAssertEqual(QuotaWindow(usedPercent: 70.0, resetsAt: nil).severity, .warning)
        XCTAssertEqual(QuotaWindow(usedPercent: 89.9, resetsAt: nil).severity, .warning)
        XCTAssertEqual(QuotaWindow(usedPercent: 90.0, resetsAt: nil).severity, .critical)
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

        // Inactive 5h session (resetsAt == nil, 0% used)
        let inactive = QuotaWindow(usedPercent: 0, resetsAt: nil)
        XCTAssertEqual(QuotaFormatting.resetText(for: inactive, now: now, timeZone: tz, includeClockTime: false), "Chưa bắt đầu phiên")

        // Past reset timestamp (rollover lag)
        let past = QuotaWindow(usedPercent: 50, resetsAt: now.addingTimeInterval(-180))
        XCTAssertEqual(QuotaFormatting.resetText(for: past, now: now, timeZone: tz, includeClockTime: false), "Sắp reset")

        // Hours + minutes (2h 55m)
        let fiveHour = QuotaWindow(usedPercent: 13, resetsAt: now.addingTimeInterval(2 * 3600 + 55 * 60))
        XCTAssertEqual(QuotaFormatting.resetText(for: fiveHour, now: now, timeZone: tz, includeClockTime: false), "Reset sau 2g 55p")

        // Days + hours with local clock time (2026-12-21T01:44:46Z = 08:44 Mon ICT -> T2 08:44)
        let weekly = QuotaWindow(usedPercent: 44, resetsAt: QuotaFormatting.parseISO8601("2026-12-21T01:44:46Z")!)
        XCTAssertEqual(QuotaFormatting.resetText(for: weekly, now: now, timeZone: tz, includeClockTime: true), "Reset sau 5n 16g · T2 08:44")
    }

    func testRelativeUpdatedTextAndTooltip() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(QuotaFormatting.relativeUpdatedText(from: now.addingTimeInterval(-20), now: now), "Vừa xong")
        XCTAssertEqual(QuotaFormatting.relativeUpdatedText(from: now.addingTimeInterval(-180), now: now), "3p trước")
        XCTAssertEqual(QuotaFormatting.relativeUpdatedText(from: nil, now: now), "Chưa cập nhật")

        let c = ProviderState(quota: ProviderQuota(fiveHour: .init(usedPercent: 37, resetsAt: nil), weekly: .init(usedPercent: 82, resetsAt: nil), planLabel: "Team", fetchedAt: now))
        let a = ProviderState(quota: ProviderQuota(fiveHour: .init(usedPercent: 13, resetsAt: nil), weekly: .init(usedPercent: 44, resetsAt: nil), planLabel: "Gemini", fetchedAt: now))
        XCTAssertEqual(QuotaFormatting.tooltipText(claude: c, antigravity: a), "Claude: 5h 37% · Weekly 82%\nAntigravity (Gemini): 5h 13% · Weekly 44%")
    }
}
