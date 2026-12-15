import Foundation

public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    public static let defaultSession: URLSession = URLSession(configuration: .ephemeral)

    let session: URLSession

    public init(session: URLSession = URLSessionTransport.defaultSession) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ClaudeQuotaError.invalidResponse
        }
        return (data, httpResponse)
    }
}

public enum ClaudeQuotaError: Error, LocalizedError, Equatable, Sendable {
    case credentialsMissing
    case unauthorized
    case rateLimited(retryAfter: Date?)
    case httpError(Int)
    case networkError(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .credentialsMissing:
            "Chưa đăng nhập Claude CLI"
        case .unauthorized:
            "Cần đăng nhập lại Claude CLI"
        case .rateLimited:
            "Claude API bị giới hạn tốc độ"
        case .httpError(let statusCode):
            "Lỗi HTTP \(statusCode) từ Claude API"
        case .networkError(let message):
            "Lỗi mạng Claude API: \(message)"
        case .invalidResponse:
            "Dữ liệu Claude API không hợp lệ"
        }
    }
}

public final class ClaudeQuotaService: QuotaFetching, @unchecked Sendable {
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let keychainService = "Claude Code-credentials"
    private static let anthropicBetaHeader = "oauth-2025-04-20"
    private static let fallbackCLIVersion = "2.1.345"
    private static let baseBackoffSeconds: TimeInterval = 300
    private static let maxBackoffSeconds: TimeInterval = 1800

    private let runner: ProcessRunning
    private let transport: HTTPTransport
    private let credentialsFilePath: String
    private let claudeBinaryPathResolver: @Sendable () -> String?
    private let now: @Sendable () -> Date

    private let stateLock = NSLock()
    private var cachedCLIVersion: String?
    private var consecutiveRateLimitCount = 0

    public init(
        runner: ProcessRunning = SystemProcessRunner(),
        transport: HTTPTransport = URLSessionTransport(),
        credentialsFilePath: String = ClaudeQuotaService.defaultCredentialsFilePath(),
        claudeBinaryPathResolver: @escaping @Sendable () -> String? = {
            ClaudeQuotaService.resolveClaudeBinary()
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.runner = runner
        self.transport = transport
        self.credentialsFilePath = credentialsFilePath
        self.claudeBinaryPathResolver = claudeBinaryPathResolver
        self.now = now
    }

    public static func defaultCredentialsFilePath(homeDirectory: String = NSHomeDirectory()) -> String {
        let normalizedHome = homeDirectory.hasSuffix("/")
            ? String(homeDirectory.dropLast())
            : homeDirectory
        return "\(normalizedHome)/.claude/.credentials.json"
    }

    public static func resolveClaudeBinary(
        homeDirectory: String = NSHomeDirectory(),
        pathEnv: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        let normalizedHome = homeDirectory.hasSuffix("/")
            ? String(homeDirectory.dropLast())
            : homeDirectory

        var candidates = [
            "\(normalizedHome)/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude"
        ]

        for entry in pathEnv.split(separator: ":") {
            let trimmed = entry.hasSuffix("/") ? String(entry.dropLast()) : String(entry)
            guard !trimmed.isEmpty else {
                continue
            }
            candidates.append("\(trimmed)/claude")
        }

        return candidates.first(where: fileExists)
    }

    public func fetchQuota() async throws -> ProviderQuota {
        let credentials = try await loadCredentials()
        let cliVersion = try await resolveCLIVersion()

        var request = URLRequest(url: Self.usageURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.anthropicBetaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-code/\(cliVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let error as ClaudeQuotaError {
            throw error
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            let sanitized = Self.sanitize(error.localizedDescription, secret: credentials.accessToken)
            throw ClaudeQuotaError.networkError(sanitized)
        }

        switch response.statusCode {
        case 200..<300:
            resetRateLimitCount()
            return try Self.parseUsagePayload(
                data,
                planLabel: credentials.planLabel,
                fetchedAt: now()
            )
        case 401, 403:
            throw ClaudeQuotaError.unauthorized
        case 429:
            let count = incrementRateLimitCount()
            let delay = Self.rateLimitDelay(from: response, consecutiveCount: count)
            throw ClaudeQuotaError.rateLimited(retryAfter: now().addingTimeInterval(delay))
        default:
            throw ClaudeQuotaError.httpError(response.statusCode)
        }
    }

    private func loadCredentials() async throws -> OAuthCredentials {
        if let keychainCreds = try await readCredentialsFromKeychain() {
            return keychainCreds
        }

        if let fileCreds = readCredentialsFromFile() {
            return fileCreds
        }

        throw ClaudeQuotaError.credentialsMissing
    }

    private func readCredentialsFromKeychain() async throws -> OAuthCredentials? {
        do {
            let result = try await runner.run(
                executablePath: "/usr/bin/security",
                arguments: ["find-generic-password", "-s", Self.keychainService, "-w"],
                timeout: 10
            )
            guard result.exitCode == 0 else {
                return nil
            }
            guard let rawString = String(data: result.stdout, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !rawString.isEmpty
            else {
                return nil
            }
            return Self.decodeCredentials(from: Data(rawString.utf8))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func readCredentialsFromFile() -> OAuthCredentials? {
        let url = URL(fileURLWithPath: credentialsFilePath)
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return Self.decodeCredentials(from: data)
    }

    private static func decodeCredentials(from data: Data) -> OAuthCredentials? {
        guard let payload = try? JSONDecoder().decode(CredentialsPayload.self, from: data) else {
            return nil
        }
        let token = payload.claudeAiOauth.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            return nil
        }
        let rawPlan = payload.claudeAiOauth.subscriptionType?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let planLabel = (rawPlan?.isEmpty == false) ? rawPlan?.capitalized : nil
        return OAuthCredentials(accessToken: token, planLabel: planLabel)
    }

    private func resolveCLIVersion() async throws -> String {
        if let cached = getCachedCLIVersion() {
            return cached
        }

        var resolved = Self.fallbackCLIVersion
        if let binaryPath = claudeBinaryPathResolver(), !binaryPath.isEmpty {
            do {
                let result = try await runner.run(
                    executablePath: binaryPath,
                    arguments: ["--version"],
                    timeout: 5
                )
                if result.exitCode == 0,
                   let output = String(data: result.stdout, encoding: .utf8),
                   let parsed = Self.parseLeadingSemver(from: output)
                {
                    resolved = parsed
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Keep fallback version when claude binary execution fails.
            }
        }

        return storeCachedCLIVersionIfNeeded(resolved)
    }

    private func getCachedCLIVersion() -> String? {
        stateLock.withLock { cachedCLIVersion }
    }

    private func storeCachedCLIVersionIfNeeded(_ version: String) -> String {
        stateLock.withLock {
            if let existing = cachedCLIVersion {
                return existing
            }
            cachedCLIVersion = version
            return version
        }
    }

    private func incrementRateLimitCount() -> Int {
        stateLock.withLock {
            consecutiveRateLimitCount += 1
            return consecutiveRateLimitCount
        }
    }

    private func resetRateLimitCount() {
        stateLock.withLock {
            consecutiveRateLimitCount = 0
        }
    }

    private static func parseLeadingSemver(from output: String) -> String? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let firstToken = trimmed.split(whereSeparator: \.isWhitespace).first else {
            return nil
        }
        var token = String(firstToken)
        if token.hasPrefix("v") || token.hasPrefix("V") {
            token.removeFirst()
        }
        let semverPattern = #"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$"#
        guard token.range(of: semverPattern, options: .regularExpression) != nil else {
            return nil
        }
        return token
    }

    private static func rateLimitDelay(from response: HTTPURLResponse, consecutiveCount: Int) -> TimeInterval {
        if let rawRetryAfter = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let seconds = TimeInterval(rawRetryAfter),
           seconds.isFinite,
           seconds > 0
        {
            return seconds
        }

        let exponent = min(max(consecutiveCount - 1, 0), 10)
        return min(baseBackoffSeconds * Double(1 << exponent), maxBackoffSeconds)
    }

    private static func parseUsagePayload(
        _ data: Data,
        planLabel: String?,
        fetchedAt: Date
    ) throws -> ProviderQuota {
        let payload: ClaudeUsagePayload
        do {
            payload = try JSONDecoder().decode(ClaudeUsagePayload.self, from: data)
        } catch {
            throw ClaudeQuotaError.invalidResponse
        }

        let fiveHourRemaining = payload.fiveHour.utilization.isFinite
            ? 100.0 - payload.fiveHour.utilization
            : 0
        let weeklyRemaining = payload.sevenDay.utilization.isFinite
            ? 100.0 - payload.sevenDay.utilization
            : 0

        let fiveHour = QuotaWindow(
            remainingPercent: fiveHourRemaining,
            resetsAt: QuotaFormatting.parseISO8601(payload.fiveHour.resetsAt)
        )
        let weekly = QuotaWindow(
            remainingPercent: weeklyRemaining,
            resetsAt: QuotaFormatting.parseISO8601(payload.sevenDay.resetsAt)
        )

        return ProviderQuota(
            fiveHour: fiveHour,
            weekly: weekly,
            planLabel: planLabel,
            fetchedAt: fetchedAt
        )
    }

    private static func sanitize(_ message: String, secret: String) -> String {
        guard !secret.isEmpty else {
            return message
        }
        return message.replacingOccurrences(of: secret, with: "[REDACTED]")
    }
}

private struct OAuthCredentials {
    let accessToken: String
    let planLabel: String?
}

private struct CredentialsPayload: Decodable {
    struct OAuthDetails: Decodable {
        let accessToken: String
        let subscriptionType: String?
    }

    let claudeAiOauth: OAuthDetails
}

private struct ClaudeUsagePayload: Decodable {
    struct WindowPayload: Decodable {
        let utilization: Double
        let resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case utilization
            case resetsAt = "resets_at"
        }
    }

    let fiveHour: WindowPayload
    let sevenDay: WindowPayload

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
    }
}
