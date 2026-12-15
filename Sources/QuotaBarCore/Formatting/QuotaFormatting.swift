import Foundation

public enum QuotaFormatting {
    public static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else {
            return nil
        }

        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractionalFormatter.date(from: raw) {
            return date
        }

        let wholeFormatter = ISO8601DateFormatter()
        wholeFormatter.formatOptions = [.withInternetDateTime]
        if let date = wholeFormatter.date(from: raw) {
            return date
        }

        if let normalized = trimSubMillisecondDigits(in: raw) {
            return fractionalFormatter.date(from: normalized)
        }

        return nil
    }

    public static func resetText(
        for window: QuotaWindow,
        now: Date = Date(),
        timeZone: TimeZone = .current,
        includeClockTime: Bool
    ) -> String? {
        guard let resetsAt = window.resetsAt else {
            return window.roundedPercent == 100 ? "Chưa bắt đầu phiên" : nil
        }

        let remainingSeconds = resetsAt.timeIntervalSince(now)
        if remainingSeconds <= 0 {
            return "Sắp reset"
        }

        let countdown = formatCountdown(seconds: Int(remainingSeconds))
        guard includeClockTime else {
            return "Reset sau \(countdown)"
        }

        let clock = formatLocalClock(date: resetsAt, timeZone: timeZone)
        return "Reset sau \(countdown) · \(clock)"
    }

    public static func relativeUpdatedText(from date: Date?, now: Date = Date()) -> String {
        guard let date else {
            return "Chưa cập nhật"
        }

        let elapsed = max(0, Int(now.timeIntervalSince(date)))
        if elapsed < 60 {
            return "Vừa xong"
        }
        if elapsed < 3600 {
            return "\(elapsed / 60)p trước"
        }
        return "\(elapsed / 3600)g trước"
    }

    public static func tooltipText(claude: ProviderState, antigravity: ProviderState) -> String {
        let claudeLine = providerTooltipLine(prefix: "Claude", quota: claude.quota)
        let antigravityLine = providerTooltipLine(
            prefix: "Antigravity (Gemini)",
            quota: antigravity.quota
        )
        return "\(claudeLine)\n\(antigravityLine)"
    }

    private static func providerTooltipLine(prefix: String, quota: ProviderQuota?) -> String {
        guard let quota else {
            return "\(prefix): --"
        }
        return "\(prefix): 5h còn \(quota.fiveHour.roundedPercent)% · Weekly còn \(quota.weekly.roundedPercent)%"
    }

    private static func formatCountdown(seconds: Int) -> String {
        let totalMinutes = seconds / 60
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60

        if days > 0 {
            return hours > 0 ? "\(days)n \(hours)g" : "\(days)n"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)g \(minutes)p" : "\(hours)g"
        }
        return "\(max(1, minutes))p"
    }

    private static func formatLocalClock(date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.weekday, .hour, .minute], from: date)

        let weekdayLabel = vietnameseWeekday(for: components.weekday ?? 1)
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        return String(format: "%@ %02d:%02d", weekdayLabel, hour, minute)
    }

    private static func vietnameseWeekday(for weekday: Int) -> String {
        switch weekday {
        case 1: "CN"
        case 2: "T2"
        case 3: "T3"
        case 4: "T4"
        case 5: "T5"
        case 6: "T6"
        case 7: "T7"
        default: "T2"
        }
    }

    private static func trimSubMillisecondDigits(in raw: String) -> String? {
        guard let dotIndex = raw.firstIndex(of: ".") else {
            return nil
        }
        let afterDot = raw.index(after: dotIndex)
        var fractionEnd = afterDot
        while fractionEnd < raw.endIndex, raw[fractionEnd].isNumber {
            fractionEnd = raw.index(after: fractionEnd)
        }
        let digitCount = raw.distance(from: afterDot, to: fractionEnd)
        guard digitCount > 3 else {
            return nil
        }
        let truncatedEnd = raw.index(afterDot, offsetBy: 3)
        return String(raw[..<truncatedEnd]) + String(raw[fractionEnd...])
    }
}
