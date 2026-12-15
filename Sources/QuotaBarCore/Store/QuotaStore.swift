import Foundation

@MainActor
public final class QuotaStore: ObservableObject {
    private static let showPercentageKey = "showPercentageInMenuBar"
    private static let pollingIntervalSeconds: TimeInterval = 300
    private static let wakeCooldownSeconds: TimeInterval = 60
    private static let claudeManualDebounceSeconds: TimeInterval = 15
    private static let defaultRateLimitBackoffSeconds: TimeInterval = 300

    @Published public private(set) var claude = ProviderState()
    @Published public private(set) var antigravity = ProviderState()
    @Published public var showPercentageInMenuBar: Bool {
        didSet {
            defaults.set(showPercentageInMenuBar, forKey: Self.showPercentageKey)
        }
    }
    @Published public private(set) var launchAtLoginEnabled: Bool

    public var isLaunchAtLoginSupported: Bool {
        launchAtLogin.isSupported
    }

    public var lastUpdatedAt: Date? {
        [claude.quota?.fetchedAt, antigravity.quota?.fetchedAt]
            .compactMap { $0 }
            .max()
    }

    public var isRefreshing: Bool {
        claude.isLoading || antigravity.isLoading
    }

    private let claudeService: QuotaFetching
    private let antigravityService: QuotaFetching
    private let launchAtLogin: LaunchAtLoginManaging
    private let defaults: UserDefaults
    private let now: @Sendable () -> Date

    private var pollingTask: Task<Void, Never>?
    private var lastRefreshAt: Date?
    private var lastClaudeSuccessAt: Date?

    public init(
        claudeService: QuotaFetching = ClaudeQuotaService(),
        antigravityService: QuotaFetching = AntigravityQuotaService(),
        launchAtLogin: LaunchAtLoginManaging = SystemLaunchAtLoginService(),
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.claudeService = claudeService
        self.antigravityService = antigravityService
        self.launchAtLogin = launchAtLogin
        self.defaults = defaults
        self.now = now
        self.showPercentageInMenuBar = defaults.bool(forKey: Self.showPercentageKey)
        self.launchAtLoginEnabled = launchAtLogin.isEnabled
    }

    public func startPolling() {
        guard pollingTask == nil else {
            return
        }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.pollingIntervalSeconds))
                guard !Task.isCancelled, let self else {
                    break
                }
                await self.refresh(manual: false)
            }
        }
    }

    public func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    public func refresh(manual: Bool) async {
        guard !isRefreshing else {
            return
        }

        let currentTime = now()
        lastRefreshAt = currentTime

        let shouldFetchClaude = shouldFetchClaudeProvider(manual: manual, at: currentTime)
        if shouldFetchClaude {
            claude.isLoading = true
        }
        antigravity.isLoading = true

        defer {
            claude.isLoading = false
            antigravity.isLoading = false
        }

        let claudeFetcher = claudeService
        let antigravityFetcher = antigravityService

        await withTaskGroup(of: Void.self) { group in
            if shouldFetchClaude {
                group.addTask {
                    let outcome = await Self.fetch(using: claudeFetcher)
                    await self.applyClaudeOutcome(outcome)
                }
            }

            group.addTask {
                let outcome = await Self.fetch(using: antigravityFetcher)
                await self.applyAntigravityOutcome(outcome)
            }
        }
    }

    public func handleSystemWake() async {
        let currentTime = now()
        if let lastRefreshAt {
            let elapsed = currentTime.timeIntervalSince(lastRefreshAt)
            if elapsed >= 0 && elapsed < Self.wakeCooldownSeconds {
                return
            }
        }
        await refresh(manual: false)
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        guard launchAtLogin.isSupported else {
            launchAtLoginEnabled = false
            return
        }
        do {
            try launchAtLogin.setEnabled(enabled)
            launchAtLoginEnabled = enabled
        } catch {
            launchAtLoginEnabled = launchAtLogin.isEnabled
        }
    }

    private func shouldFetchClaudeProvider(manual: Bool, at currentTime: Date) -> Bool {
        if let backoffUntil = claude.backoffUntil, currentTime < backoffUntil {
            return false
        }

        if manual,
           claude.errorMessage == nil,
           let lastClaudeSuccessAt
        {
            let elapsed = currentTime.timeIntervalSince(lastClaudeSuccessAt)
            if elapsed >= 0 && elapsed < Self.claudeManualDebounceSeconds {
                return false
            }
        }

        return true
    }

    private func applyClaudeOutcome(_ outcome: FetchOutcome) {
        claude.isLoading = false
        switch outcome {
        case .success(let quota):
            claude.quota = quota
            claude.errorMessage = nil
            claude.backoffUntil = nil
            lastClaudeSuccessAt = now()
        case .failure(let message, let isRateLimited, let retryAfter):
            claude.errorMessage = message
            if isRateLimited {
                claude.backoffUntil = retryAfter ?? now().addingTimeInterval(Self.defaultRateLimitBackoffSeconds)
            } else {
                claude.backoffUntil = nil
            }
            lastClaudeSuccessAt = nil
        case .cancelled:
            break
        }
    }

    private func applyAntigravityOutcome(_ outcome: FetchOutcome) {
        antigravity.isLoading = false
        switch outcome {
        case .success(let quota):
            antigravity.quota = quota
            antigravity.errorMessage = nil
            antigravity.backoffUntil = nil
        case .failure(let message, _, _):
            antigravity.errorMessage = message
            antigravity.backoffUntil = nil
        case .cancelled:
            break
        }
    }

    private nonisolated static func fetch(using service: QuotaFetching) async -> FetchOutcome {
        if Task.isCancelled {
            return .cancelled
        }

        do {
            let quota = try await service.fetchQuota()
            if Task.isCancelled {
                return .cancelled
            }
            return .success(quota)
        } catch is CancellationError {
            return .cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            return .cancelled
        } catch let claudeError as ClaudeQuotaError {
            if Task.isCancelled {
                return .cancelled
            }
            let message = claudeError.errorDescription ?? claudeError.localizedDescription
            if case .rateLimited(let retryAfter) = claudeError {
                return .failure(message: message, isRateLimited: true, retryAfter: retryAfter)
            }
            return .failure(message: message, isRateLimited: false, retryAfter: nil)
        } catch {
            if Task.isCancelled {
                return .cancelled
            }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return .failure(message: message, isRateLimited: false, retryAfter: nil)
        }
    }
}

private enum FetchOutcome: Sendable {
    case success(ProviderQuota)
    case failure(message: String, isRateLimited: Bool, retryAfter: Date?)
    case cancelled
}
