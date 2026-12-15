import Foundation

public enum QuotaSeverity: Equatable, Sendable {
    case normal
    case warning
    case critical
}

public struct QuotaWindow: Equatable, Sendable {
    public let remainingPercent: Double
    public let resetsAt: Date?

    public init(remainingPercent: Double, resetsAt: Date?) {
        if remainingPercent.isFinite {
            self.remainingPercent = min(max(remainingPercent, 0), 100)
        } else {
            self.remainingPercent = 0
        }
        self.resetsAt = resetsAt
    }

    public var roundedPercent: Int {
        Int(remainingPercent.rounded())
    }

    public var severity: QuotaSeverity {
        if remainingPercent > 30 {
            return .normal
        }
        if remainingPercent > 10 {
            return .warning
        }
        return .critical
    }
}

public struct ProviderQuota: Equatable, Sendable {
    public let fiveHour: QuotaWindow
    public let weekly: QuotaWindow
    public let planLabel: String?
    public let fetchedAt: Date

    public init(
        fiveHour: QuotaWindow,
        weekly: QuotaWindow,
        planLabel: String?,
        fetchedAt: Date
    ) {
        if weekly.roundedPercent == 0 {
            self.fiveHour = QuotaWindow(remainingPercent: 0, resetsAt: fiveHour.resetsAt)
        } else {
            self.fiveHour = fiveHour
        }
        self.weekly = weekly
        self.planLabel = planLabel
        self.fetchedAt = fetchedAt
    }
}

public struct ProviderState: Equatable, Sendable {
    public var quota: ProviderQuota?
    public var isLoading: Bool
    public var errorMessage: String?
    public var backoffUntil: Date?

    public init(
        quota: ProviderQuota? = nil,
        isLoading: Bool = false,
        errorMessage: String? = nil,
        backoffUntil: Date? = nil
    ) {
        self.quota = quota
        self.isLoading = isLoading
        self.errorMessage = errorMessage
        self.backoffUntil = backoffUntil
    }
}
