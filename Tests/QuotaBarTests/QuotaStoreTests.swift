import Foundation
import XCTest
@testable import QuotaBarCore

private final class StubQuotaService: QuotaFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: @Sendable () async throws -> ProviderQuota
    private var recordedCallCount = 0

    init(handler: @escaping @Sendable () async throws -> ProviderQuota) {
        self.handler = handler
    }

    var callCount: Int {
        lock.withLock { recordedCallCount }
    }

    func setHandler(_ newHandler: @escaping @Sendable () async throws -> ProviderQuota) {
        lock.withLock {
            handler = newHandler
        }
    }

    func fetchQuota() async throws -> ProviderQuota {
        let currentHandler: @Sendable () async throws -> ProviderQuota = lock.withLock {
            recordedCallCount += 1
            return handler
        }
        return try await currentHandler()
    }
}

private final class StubLaunchAtLoginService: LaunchAtLoginManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var supported: Bool
    private var enabled: Bool
    private var recordedCalls: [Bool] = []
    private var errorToThrow: Error?

    init(isSupported: Bool = true, isEnabled: Bool = false, errorToThrow: Error? = nil) {
        self.supported = isSupported
        self.enabled = isEnabled
        self.errorToThrow = errorToThrow
    }

    var isSupported: Bool {
        lock.withLock { supported }
    }

    var isEnabled: Bool {
        lock.withLock { enabled }
    }

    var calls: [Bool] {
        lock.withLock { recordedCalls }
    }

    func setEnabled(_ newValue: Bool) throws {
        try lock.withLock {
            recordedCalls.append(newValue)
            if let errorToThrow {
                throw errorToThrow
            }
            enabled = newValue
        }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var currentDate: Date

    init(_ initialDate: Date) {
        self.currentDate = initialDate
    }

    var now: Date {
        lock.withLock { currentDate }
    }

    func set(_ date: Date) {
        lock.withLock {
            currentDate = date
        }
    }

    func advance(by interval: TimeInterval) {
        lock.withLock {
            currentDate = currentDate.addingTimeInterval(interval)
        }
    }
}

@MainActor
final class QuotaStoreTests: XCTestCase {
    private func makeDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "QuotaStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return (defaults, suiteName)
    }

    private nonisolated static func makeQuota(
        fiveHourPercent: Double = 25,
        weeklyPercent: Double = 40,
        planLabel: String? = "Pro",
        fetchedAt: Date
    ) -> ProviderQuota {
        ProviderQuota(
            fiveHour: QuotaWindow(remainingPercent: fiveHourPercent, resetsAt: fetchedAt.addingTimeInterval(3600)),
            weekly: QuotaWindow(remainingPercent: weeklyPercent, resetsAt: fetchedAt.addingTimeInterval(86400)),
            planLabel: planLabel,
            fetchedAt: fetchedAt
        )
    }

    func testIndependentConcurrentRefreshPreservesWorkingProviderWhenOtherFails() async {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(baseDate)
        let expectedAntigravity = Self.makeQuota(
            fiveHourPercent: 30,
            weeklyPercent: 15,
            planLabel: "Gemini",
            fetchedAt: baseDate
        )

        let claudeService = StubQuotaService {
            throw ClaudeQuotaError.unauthorized
        }
        let antigravityService = StubQuotaService {
            expectedAntigravity
        }
        let (defaults, _) = makeDefaults()

        let store = QuotaStore(
            claudeService: claudeService,
            antigravityService: antigravityService,
            launchAtLogin: StubLaunchAtLoginService(),
            defaults: defaults,
            now: { clock.now }
        )

        await store.refresh(manual: false)

        XCTAssertEqual(store.antigravity.quota, expectedAntigravity)
        XCTAssertNil(store.antigravity.errorMessage)
        XCTAssertFalse(store.antigravity.isLoading)

        XCTAssertNil(store.claude.quota)
        XCTAssertEqual(store.claude.errorMessage, "Cần đăng nhập lại Claude CLI")
        XCTAssertFalse(store.claude.isLoading)
        XCTAssertFalse(store.isRefreshing)
    }

    func testRefreshFailurePreservesExistingCachedQuota() async {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(baseDate)
        let initialClaudeQuota = Self.makeQuota(fiveHourPercent: 42, weeklyPercent: 18, planLabel: "Max", fetchedAt: baseDate)
        let initialAntigravityQuota = Self.makeQuota(fiveHourPercent: 12, weeklyPercent: 8, planLabel: "Gemini", fetchedAt: baseDate)

        let claudeService = StubQuotaService { initialClaudeQuota }
        let antigravityService = StubQuotaService { initialAntigravityQuota }
        let (defaults, _) = makeDefaults()

        let store = QuotaStore(
            claudeService: claudeService,
            antigravityService: antigravityService,
            launchAtLogin: StubLaunchAtLoginService(),
            defaults: defaults,
            now: { clock.now }
        )

        await store.refresh(manual: false)
        XCTAssertEqual(store.claude.quota, initialClaudeQuota)

        clock.advance(by: 120)
        let retryAfter = clock.now.addingTimeInterval(300)
        claudeService.setHandler {
            throw ClaudeQuotaError.rateLimited(retryAfter: retryAfter)
        }
        let updatedAntigravityQuota = Self.makeQuota(
            fiveHourPercent: 20,
            weeklyPercent: 10,
            planLabel: "Gemini",
            fetchedAt: clock.now
        )
        antigravityService.setHandler { updatedAntigravityQuota }

        await store.refresh(manual: false)

        XCTAssertEqual(store.claude.quota, initialClaudeQuota)
        XCTAssertNotNil(store.claude.errorMessage)
        XCTAssertEqual(store.claude.backoffUntil, retryAfter)
        XCTAssertEqual(store.antigravity.quota, updatedAntigravityQuota)
        XCTAssertNil(store.antigravity.errorMessage)
    }

    func testBackoffSkipsClaudeAutoRefreshUntilExpiryAndManualDebounce() async {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(baseDate)
        let (defaults, _) = makeDefaults()

        let backoffTarget = baseDate.addingTimeInterval(300)
        let claudeService = StubQuotaService {
            throw ClaudeQuotaError.rateLimited(retryAfter: backoffTarget)
        }
        let antigravityService = StubQuotaService {
            Self.makeQuota(planLabel: "Gemini", fetchedAt: clock.now)
        }

        let store = QuotaStore(
            claudeService: claudeService,
            antigravityService: antigravityService,
            launchAtLogin: StubLaunchAtLoginService(),
            defaults: defaults,
            now: { clock.now }
        )

        await store.refresh(manual: false)
        XCTAssertEqual(claudeService.callCount, 1)
        XCTAssertEqual(antigravityService.callCount, 1)
        XCTAssertEqual(store.claude.backoffUntil, backoffTarget)

        // While now < backoffUntil, both auto and manual refresh skip Claude, while Antigravity still runs.
        clock.advance(by: 100)
        await store.refresh(manual: false)
        await store.refresh(manual: true)
        XCTAssertEqual(claudeService.callCount, 1)
        XCTAssertEqual(antigravityService.callCount, 3)

        // Once now >= backoffUntil, Claude fetches again.
        clock.set(backoffTarget)
        let recoveredQuota = Self.makeQuota(fiveHourPercent: 55, weeklyPercent: 22, planLabel: "Pro", fetchedAt: clock.now)
        claudeService.setHandler { recoveredQuota }

        await store.refresh(manual: false)
        XCTAssertEqual(claudeService.callCount, 2)
        XCTAssertEqual(antigravityService.callCount, 4)
        XCTAssertEqual(store.claude.quota, recoveredQuota)
        XCTAssertNil(store.claude.errorMessage)
        XCTAssertNil(store.claude.backoffUntil)

        // Manual refresh within 15s of a successful Claude fetch skips Claude, while Antigravity refreshes.
        clock.advance(by: 10)
        await store.refresh(manual: true)
        XCTAssertEqual(claudeService.callCount, 2)
        XCTAssertEqual(antigravityService.callCount, 5)

        // After 15s, manual refresh invokes Claude again.
        clock.advance(by: 5)
        await store.refresh(manual: true)
        XCTAssertEqual(claudeService.callCount, 3)
        XCTAssertEqual(antigravityService.callCount, 6)

        // If Claude's last state had a non-429 error, manual refresh succeeds immediately without 15s debounce.
        clock.advance(by: 2)
        claudeService.setHandler {
            throw ClaudeQuotaError.unauthorized
        }
        await store.refresh(manual: false)
        XCTAssertEqual(claudeService.callCount, 4)
        XCTAssertEqual(store.claude.errorMessage, "Cần đăng nhập lại Claude CLI")
        XCTAssertNil(store.claude.backoffUntil)

        clock.advance(by: 1)
        claudeService.setHandler { recoveredQuota }
        await store.refresh(manual: true)
        XCTAssertEqual(claudeService.callCount, 5)
        XCTAssertNil(store.claude.errorMessage)
    }

    func testWakeCooldownSkipsRefreshWithin60Seconds() async {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(baseDate)
        let (defaults, _) = makeDefaults()

        let claudeService = StubQuotaService {
            Self.makeQuota(planLabel: "Pro", fetchedAt: clock.now)
        }
        let antigravityService = StubQuotaService {
            Self.makeQuota(planLabel: "Gemini", fetchedAt: clock.now)
        }

        let store = QuotaStore(
            claudeService: claudeService,
            antigravityService: antigravityService,
            launchAtLogin: StubLaunchAtLoginService(),
            defaults: defaults,
            now: { clock.now }
        )

        await store.refresh(manual: false)
        XCTAssertEqual(claudeService.callCount, 1)
        XCTAssertEqual(antigravityService.callCount, 1)

        clock.set(baseDate.addingTimeInterval(30))
        await store.handleSystemWake()
        XCTAssertEqual(claudeService.callCount, 1)
        XCTAssertEqual(antigravityService.callCount, 1)

        clock.set(baseDate.addingTimeInterval(61))
        await store.handleSystemWake()
        XCTAssertEqual(claudeService.callCount, 2)
        XCTAssertEqual(antigravityService.callCount, 2)
    }

    func testShowPercentageInMenuBarPersistsToUserDefaults() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let (defaults, _) = makeDefaults()
        let claudeService = StubQuotaService { Self.makeQuota(fetchedAt: baseDate) }
        let antigravityService = StubQuotaService { Self.makeQuota(fetchedAt: baseDate) }
        let launchAtLogin = StubLaunchAtLoginService()

        let store1 = QuotaStore(
            claudeService: claudeService,
            antigravityService: antigravityService,
            launchAtLogin: launchAtLogin,
            defaults: defaults,
            now: { baseDate }
        )

        XCTAssertFalse(store1.showPercentageInMenuBar)

        store1.showPercentageInMenuBar = true
        XCTAssertTrue(defaults.bool(forKey: "showPercentageInMenuBar"))

        let store2 = QuotaStore(
            claudeService: claudeService,
            antigravityService: antigravityService,
            launchAtLogin: launchAtLogin,
            defaults: defaults,
            now: { baseDate }
        )

        XCTAssertTrue(store2.showPercentageInMenuBar)
    }

    func testLaunchAtLoginDelegatesToService() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let (defaults, _) = makeDefaults()
        let claudeService = StubQuotaService { Self.makeQuota(fetchedAt: baseDate) }
        let antigravityService = StubQuotaService { Self.makeQuota(fetchedAt: baseDate) }
        let launchAtLogin = StubLaunchAtLoginService(isSupported: true, isEnabled: false)

        let store = QuotaStore(
            claudeService: claudeService,
            antigravityService: antigravityService,
            launchAtLogin: launchAtLogin,
            defaults: defaults,
            now: { baseDate }
        )

        XCTAssertTrue(store.isLaunchAtLoginSupported)
        XCTAssertFalse(store.launchAtLoginEnabled)

        store.setLaunchAtLogin(true)

        XCTAssertEqual(launchAtLogin.calls, [true])
        XCTAssertTrue(store.launchAtLoginEnabled)

        store.setLaunchAtLogin(false)

        XCTAssertEqual(launchAtLogin.calls, [true, false])
        XCTAssertFalse(store.launchAtLoginEnabled)
    }

    func testSystemLaunchAtLoginServiceIsSupportedMatchesAppBundleExtension() throws {
        let appService = SystemLaunchAtLoginService(bundleURL: URL(fileURLWithPath: "/Applications/QuotaBar.app"))
        XCTAssertTrue(appService.isSupported)

        let cliService = SystemLaunchAtLoginService(bundleURL: URL(fileURLWithPath: "/usr/local/bin/quotabar"))
        XCTAssertFalse(cliService.isSupported)
        XCTAssertFalse(cliService.isEnabled)
        try cliService.setEnabled(true)
    }

    func testLastUpdatedAtTracksMostRecentFetchedQuota() async {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(baseDate)
        let (defaults, _) = makeDefaults()

        let claudeService = StubQuotaService {
            Self.makeQuota(planLabel: "Pro", fetchedAt: baseDate)
        }
        let antigravityService = StubQuotaService {
            Self.makeQuota(planLabel: "Gemini", fetchedAt: baseDate.addingTimeInterval(5))
        }

        let store = QuotaStore(
            claudeService: claudeService,
            antigravityService: antigravityService,
            launchAtLogin: StubLaunchAtLoginService(),
            defaults: defaults,
            now: { clock.now }
        )

        XCTAssertNil(store.lastUpdatedAt)
        await store.refresh(manual: false)
        XCTAssertEqual(store.lastUpdatedAt, baseDate.addingTimeInterval(5))
    }

    func testRefreshIgnoresURLErrorCancelledAndPreservesState() async {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(baseDate)
        let initialClaudeQuota = Self.makeQuota(
            fiveHourPercent: 42,
            weeklyPercent: 18,
            planLabel: "Max",
            fetchedAt: baseDate
        )
        let initialAntigravityQuota = Self.makeQuota(
            fiveHourPercent: 12,
            weeklyPercent: 8,
            planLabel: "Gemini",
            fetchedAt: baseDate
        )

        let claudeService = StubQuotaService { initialClaudeQuota }
        let antigravityService = StubQuotaService { initialAntigravityQuota }
        let (defaults, _) = makeDefaults()

        let store = QuotaStore(
            claudeService: claudeService,
            antigravityService: antigravityService,
            launchAtLogin: StubLaunchAtLoginService(),
            defaults: defaults,
            now: { clock.now }
        )

        await store.refresh(manual: false)
        XCTAssertEqual(store.claude.quota, initialClaudeQuota)
        XCTAssertNil(store.claude.errorMessage)

        clock.advance(by: 60)
        claudeService.setHandler {
            throw URLError(.cancelled)
        }
        let updatedAntigravityQuota = Self.makeQuota(
            fiveHourPercent: 25,
            weeklyPercent: 12,
            planLabel: "Gemini",
            fetchedAt: clock.now
        )
        antigravityService.setHandler { updatedAntigravityQuota }

        await store.refresh(manual: false)

        XCTAssertEqual(store.claude.quota, initialClaudeQuota)
        XCTAssertNil(store.claude.errorMessage)
        XCTAssertNil(store.claude.backoffUntil)
        XCTAssertFalse(store.claude.isLoading)
        XCTAssertEqual(store.antigravity.quota, updatedAntigravityQuota)
        XCTAssertNil(store.antigravity.errorMessage)
    }

    func testPollingIntervalIsThreeMinutes() {
        XCTAssertEqual(QuotaStore.pollingIntervalSeconds, 180)
    }
}
