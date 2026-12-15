import Foundation
import XCTest
@testable import QuotaBarCore

private final class StubProcessRunner: ProcessRunning, @unchecked Sendable {
    struct RecordedCall: Equatable {
        let executablePath: String
        let arguments: [String]
        let timeout: TimeInterval
    }

    private let lock = NSLock()
    private let handler: @Sendable (String, [String], TimeInterval) throws -> ProcessResult
    private var recordedCalls: [RecordedCall] = []

    init(handler: @escaping @Sendable (String, [String], TimeInterval) throws -> ProcessResult) {
        self.handler = handler
    }

    var calls: [RecordedCall] {
        lock.withLock { recordedCalls }
    }

    func run(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessResult {
        lock.withLock {
            recordedCalls.append(
                RecordedCall(
                    executablePath: executablePath,
                    arguments: arguments,
                    timeout: timeout
                )
            )
        }
        return try handler(executablePath, arguments, timeout)
    }
}

private final class StubHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)
    private var recordedRequests: [URLRequest] = []

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    var requests: [URLRequest] {
        lock.withLock { recordedRequests }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            recordedRequests.append(request)
        }
        return try handler(request)
    }
}

private final class SequenceState: @unchecked Sendable {
    private let lock = NSLock()
    private var index = 0
    private let responses: [(Data, HTTPURLResponse)]

    init(responses: [(Data, HTTPURLResponse)]) {
        self.responses = responses
    }

    func next() -> (Data, HTTPURLResponse) {
        lock.lock()
        defer { lock.unlock() }
        let item = responses[index]
        index += 1
        return item
    }
}

final class ClaudeQuotaServiceTests: XCTestCase {
    private static let usageEndpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    private static var verifiedUsageJSON: Data {
        let json = """
        {
          "five_hour": {
            "utilization": 0.0,
            "resets_at": null
          },
          "seven_day": {
            "utilization": 100.0,
            "resets_at": "2026-12-16T03:59:59.947342+00:00"
          }
        }
        """
        return Data(json.utf8)
    }

    private static func credentialsJSON(
        accessToken: String = "sk-ant-oat01-SECRET_TEST",
        subscriptionType: String? = "team"
    ) -> Data {
        let subscriptionField = subscriptionType.map { "\"subscriptionType\": \"\($0)\"," } ?? ""
        let json = """
        {
          "claudeAiOauth": {
            \(subscriptionField)
            "accessToken": "\(accessToken)"
          }
        }
        """
        return Data(json.utf8)
    }

    private static func makeResponse(
        statusCode: Int,
        headers: [String: String]? = nil
    ) -> HTTPURLResponse {
        HTTPURLResponse(
            url: usageEndpoint,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
    }

    func testFetchSuccessReadsKeychainAndSendsRequiredHeaders() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let runner = StubProcessRunner { executablePath, arguments, _ in
            if executablePath == "/usr/bin/security" {
                XCTAssertEqual(
                    arguments,
                    ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
                )
                return ProcessResult(
                    exitCode: 0,
                    stdout: Self.credentialsJSON(),
                    stderr: Data()
                )
            }
            if executablePath == "/opt/homebrew/bin/claude" {
                XCTAssertEqual(arguments, ["--version"])
                return ProcessResult(
                    exitCode: 0,
                    stdout: Data("2.1.345 (Claude Code)\n".utf8),
                    stderr: Data()
                )
            }
            XCTFail("Unexpected executable \(executablePath)")
            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
        }

        let transport = StubHTTPTransport { _ in
            (Self.verifiedUsageJSON, Self.makeResponse(statusCode: 200))
        }

        let service = ClaudeQuotaService(
            runner: runner,
            transport: transport,
            credentialsFilePath: "/nonexistent/.credentials.json",
            claudeBinaryPathResolver: { "/opt/homebrew/bin/claude" },
            now: { fixedNow }
        )

        let quota = try await service.fetchQuota()

        XCTAssertEqual(transport.requests.count, 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/api/oauth/usage")
        XCTAssertEqual(request.timeoutInterval, 15)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer sk-ant-oat01-SECRET_TEST"
        )
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "anthropic-beta"),
            "oauth-2025-04-20"
        )
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "User-Agent"),
            "claude-code/2.1.345"
        )
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Accept"),
            "application/json"
        )

        XCTAssertEqual(quota.planLabel, "Team")
        // Weekly is 0% remaining (100% utilized), so effective 5h remaining is also 0%.
        XCTAssertEqual(quota.fiveHour.remainingPercent, 0)
        XCTAssertEqual(quota.fiveHour.severity, .critical)
        XCTAssertNil(quota.fiveHour.resetsAt)
        XCTAssertEqual(quota.weekly.remainingPercent, 0)
        XCTAssertNotNil(quota.weekly.resetsAt)
        XCTAssertEqual(
            quota.weekly.resetsAt,
            QuotaFormatting.parseISO8601("2026-12-16T03:59:59.947342+00:00")
        )
        XCTAssertEqual(quota.fetchedAt, fixedNow)
    }

    func testFallsBackToCredentialsFileWhenKeychainFails() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeQuotaTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credentialsURL = tempDir.appendingPathComponent(".credentials.json")
        try Self.credentialsJSON(accessToken: "sk-ant-oat01-FILE_TOKEN", subscriptionType: "max")
            .write(to: credentialsURL)

        let runner = StubProcessRunner { executablePath, _, _ in
            if executablePath == "/usr/bin/security" {
                return ProcessResult(
                    exitCode: 44,
                    stdout: Data(),
                    stderr: Data("security: SecKeychainSearchCopyNext: item not found".utf8)
                )
            }
            return ProcessResult(
                exitCode: 0,
                stdout: Data("2.1.400 (Claude Code)".utf8),
                stderr: Data()
            )
        }

        let transport = StubHTTPTransport { _ in
            (Self.verifiedUsageJSON, Self.makeResponse(statusCode: 200))
        }

        let service = ClaudeQuotaService(
            runner: runner,
            transport: transport,
            credentialsFilePath: credentialsURL.path,
            claudeBinaryPathResolver: { "/opt/homebrew/bin/claude" },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        let quota = try await service.fetchQuota()
        _ = try await service.fetchQuota()

        XCTAssertEqual(quota.planLabel, "Max")
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer sk-ant-oat01-FILE_TOKEN"
        )
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "User-Agent"),
            "claude-code/2.1.400"
        )

        // CLI version is cached across calls.
        let versionCalls = runner.calls.filter { $0.executablePath == "/opt/homebrew/bin/claude" }
        XCTAssertEqual(versionCalls.count, 1)
    }

    func testHandles401AndMissingCredentialsWithoutLeakingToken() async {
        let secretToken = "sk-ant-oat01-SECRET_TEST"
        let runner = StubProcessRunner { executablePath, _, _ in
            if executablePath == "/usr/bin/security" {
                return ProcessResult(
                    exitCode: 0,
                    stdout: Self.credentialsJSON(accessToken: secretToken, subscriptionType: "team"),
                    stderr: Data()
                )
            }
            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
        }

        let unauthorizedTransport = StubHTTPTransport { _ in
            (Data(), Self.makeResponse(statusCode: 401))
        }

        let unauthorizedService = ClaudeQuotaService(
            runner: runner,
            transport: unauthorizedTransport,
            credentialsFilePath: "/nonexistent/.credentials.json",
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        do {
            _ = try await unauthorizedService.fetchQuota()
            XCTFail("Expected ClaudeQuotaError.unauthorized")
        } catch let error as ClaudeQuotaError {
            XCTAssertEqual(error, .unauthorized)
            XCTAssertEqual(error.localizedDescription, "Cần đăng nhập lại Claude CLI")
            XCTAssertFalse(error.localizedDescription.contains(secretToken))
            XCTAssertFalse(String(describing: error).contains(secretToken))
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        let forbiddenTransport = StubHTTPTransport { _ in
            (Data(), Self.makeResponse(statusCode: 403))
        }
        let forbiddenService = ClaudeQuotaService(
            runner: runner,
            transport: forbiddenTransport,
            credentialsFilePath: "/nonexistent/.credentials.json",
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        do {
            _ = try await forbiddenService.fetchQuota()
            XCTFail("Expected ClaudeQuotaError.unauthorized for 403")
        } catch let error as ClaudeQuotaError {
            XCTAssertEqual(error, .unauthorized)
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        let missingCredsRunner = StubProcessRunner { _, _, _ in
            ProcessResult(exitCode: 44, stdout: Data(), stderr: Data())
        }
        let missingCredsService = ClaudeQuotaService(
            runner: missingCredsRunner,
            transport: unauthorizedTransport,
            credentialsFilePath: "/nonexistent/\(UUID().uuidString)/.credentials.json",
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        do {
            _ = try await missingCredsService.fetchQuota()
            XCTFail("Expected ClaudeQuotaError.credentialsMissing")
        } catch let error as ClaudeQuotaError {
            XCTAssertEqual(error, .credentialsMissing)
            XCTAssertFalse((error.errorDescription ?? "").isEmpty)
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        let leakyTransport = StubHTTPTransport { _ in
            throw NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorTimedOut,
                userInfo: [
                    NSLocalizedDescriptionKey: "Request failed with Bearer \(secretToken)"
                ]
            )
        }
        let leakyService = ClaudeQuotaService(
            runner: runner,
            transport: leakyTransport,
            credentialsFilePath: "/nonexistent/.credentials.json",
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        do {
            _ = try await leakyService.fetchQuota()
            XCTFail("Expected ClaudeQuotaError.networkError")
        } catch let error as ClaudeQuotaError {
            guard case .networkError = error else {
                XCTFail("Expected .networkError, got \(error)")
                return
            }
            XCTAssertFalse(error.localizedDescription.contains(secretToken))
            XCTAssertFalse(String(describing: error).contains(secretToken))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testHandles429RetryAfterHeaderAndExponentialBackoff() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let runner = StubProcessRunner { executablePath, _, _ in
            if executablePath == "/usr/bin/security" {
                return ProcessResult(
                    exitCode: 0,
                    stdout: Self.credentialsJSON(),
                    stderr: Data()
                )
            }
            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
        }

        // First 429 with Retry-After: 420 returns .rateLimited(retryAfter: now + 420s).
        let retryAfterTransport = StubHTTPTransport { _ in
            (Data(), Self.makeResponse(statusCode: 429, headers: ["Retry-After": "420"]))
        }
        let retryAfterService = ClaudeQuotaService(
            runner: runner,
            transport: retryAfterTransport,
            credentialsFilePath: "/nonexistent/.credentials.json",
            now: { baseNow }
        )

        do {
            _ = try await retryAfterService.fetchQuota()
            XCTFail("Expected rateLimited error")
        } catch let error as ClaudeQuotaError {
            XCTAssertEqual(error, .rateLimited(retryAfter: baseNow.addingTimeInterval(420)))
        }

        // Subsequent 429s without Retry-After compute backoff: 300s -> 600s -> 1200s -> 1800s (cap).
        let sequence = SequenceState(responses: [
            (Data(), Self.makeResponse(statusCode: 429)),
            (Data(), Self.makeResponse(statusCode: 429)),
            (Data(), Self.makeResponse(statusCode: 429)),
            (Data(), Self.makeResponse(statusCode: 429)),
            (Data(), Self.makeResponse(statusCode: 429)),
            (Self.verifiedUsageJSON, Self.makeResponse(statusCode: 200)),
            (Data(), Self.makeResponse(statusCode: 429))
        ])

        let backoffTransport = StubHTTPTransport { _ in
            sequence.next()
        }
        let backoffService = ClaudeQuotaService(
            runner: runner,
            transport: backoffTransport,
            credentialsFilePath: "/nonexistent/.credentials.json",
            now: { baseNow }
        )

        let expectedDelays: [TimeInterval] = [300, 600, 1200, 1800, 1800]
        for expectedDelay in expectedDelays {
            do {
                _ = try await backoffService.fetchQuota()
                XCTFail("Expected rateLimited error")
            } catch let error as ClaudeQuotaError {
                XCTAssertEqual(
                    error,
                    .rateLimited(retryAfter: baseNow.addingTimeInterval(expectedDelay))
                )
            }
        }

        // Successful 200 resets consecutive 429 counter back to 0.
        _ = try await backoffService.fetchQuota()

        do {
            _ = try await backoffService.fetchQuota()
            XCTFail("Expected rateLimited error after reset")
        } catch let error as ClaudeQuotaError {
            XCTAssertEqual(error, .rateLimited(retryAfter: baseNow.addingTimeInterval(300)))
        }
    }

    func testVersionFallbackWhenClaudeBinaryUnavailable() async throws {
        let runner = StubProcessRunner { executablePath, _, _ in
            if executablePath == "/usr/bin/security" {
                return ProcessResult(
                    exitCode: 0,
                    stdout: Self.credentialsJSON(),
                    stderr: Data()
                )
            }
            throw ProcessRunnerError.launchFailed("No such file")
        }

        let transport = StubHTTPTransport { _ in
            (Self.verifiedUsageJSON, Self.makeResponse(statusCode: 200))
        }

        let service = ClaudeQuotaService(
            runner: runner,
            transport: transport,
            credentialsFilePath: "/nonexistent/.credentials.json",
            claudeBinaryPathResolver: { "/opt/homebrew/bin/claude" },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        let quota = try await service.fetchQuota()
        XCTAssertEqual(quota.planLabel, "Team")
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "User-Agent"),
            "claude-code/2.1.345"
        )
    }

    func testResolveClaudeBinarySearchesStandardPaths() {
        let home = "/Users/tester"
        let allPaths: Set<String> = [
            "\(home)/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude"
        ]

        XCTAssertEqual(
            ClaudeQuotaService.resolveClaudeBinary(
                homeDirectory: home,
                pathEnv: "",
                fileExists: { allPaths.contains($0) }
            ),
            "\(home)/.local/bin/claude"
        )

        let withoutLocal = allPaths.subtracting(["\(home)/.local/bin/claude"])
        XCTAssertEqual(
            ClaudeQuotaService.resolveClaudeBinary(
                homeDirectory: home,
                pathEnv: "",
                fileExists: { withoutLocal.contains($0) }
            ),
            "/opt/homebrew/bin/claude"
        )

        let withoutHomebrew = withoutLocal.subtracting(["/opt/homebrew/bin/claude"])
        XCTAssertEqual(
            ClaudeQuotaService.resolveClaudeBinary(
                homeDirectory: home,
                pathEnv: "",
                fileExists: { withoutHomebrew.contains($0) }
            ),
            "/usr/local/bin/claude"
        )
    }

    func testURLSessionTransportUsesSharedEphemeralSession() {
        let firstTransport = URLSessionTransport()
        let secondTransport = URLSessionTransport()

        XCTAssertTrue(firstTransport.session === URLSessionTransport.defaultSession)
        XCTAssertTrue(secondTransport.session === URLSessionTransport.defaultSession)
        XCTAssertFalse(firstTransport.session === URLSession.shared)

        let config = firstTransport.session.configuration
        XCTAssertEqual(config.urlCache?.diskCapacity ?? 0, 0)
        XCTAssertFalse(config.urlCache === URLCache.shared)
        XCTAssertFalse(config.httpCookieStorage === HTTPCookieStorage.shared)
        XCTAssertFalse(config.urlCredentialStorage === URLCredentialStorage.shared)
    }

    func testFetchMapsURLErrorCancelledAndCancelledTaskFallbackToCancellationError() async {
        let runner = StubProcessRunner { executablePath, _, _ in
            if executablePath == "/usr/bin/security" {
                return ProcessResult(
                    exitCode: 0,
                    stdout: Self.credentialsJSON(),
                    stderr: Data()
                )
            }
            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
        }

        let cancelledTransport = StubHTTPTransport { _ in
            throw URLError(.cancelled)
        }
        let cancelledService = ClaudeQuotaService(
            runner: runner,
            transport: cancelledTransport,
            credentialsFilePath: "/nonexistent/.credentials.json",
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        do {
            _ = try await cancelledService.fetchQuota()
            XCTFail("Expected CancellationError when transport throws URLError.cancelled")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let fallbackTransport = StubHTTPTransport { _ in
            throw URLError(.timedOut)
        }
        let fallbackService = ClaudeQuotaService(
            runner: runner,
            transport: fallbackTransport,
            credentialsFilePath: "/nonexistent/.credentials.json",
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        let cancelledTask = Task {
            try await fallbackService.fetchQuota()
        }
        cancelledTask.cancel()

        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError when Task is cancelled")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }
}
