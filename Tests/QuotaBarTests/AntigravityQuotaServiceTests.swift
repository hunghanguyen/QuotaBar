import Foundation
import XCTest
@testable import QuotaBarCore

private final class StubProcessRunner: ProcessRunning, @unchecked Sendable {
    struct RecordedCall: Equatable {
        let executablePath: String
        let arguments: [String]
        let timeout: TimeInterval
    }

    private let handler: (String, [String], TimeInterval) throws -> ProcessResult
    private(set) var calls: [RecordedCall] = []

    init(handler: @escaping (String, [String], TimeInterval) throws -> ProcessResult) {
        self.handler = handler
    }

    func run(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessResult {
        calls.append(
            RecordedCall(
                executablePath: executablePath,
                arguments: arguments,
                timeout: timeout
            )
        )
        return try handler(executablePath, arguments, timeout)
    }
}

final class AntigravityQuotaServiceTests: XCTestCase {
    func testResolveAgyBinaryPrefersLocalBinThenHomebrewThenUsrLocalThenPath() {
        let home = "/Users/tester"
        let pathEnv = "/custom/bin:/another/bin/"
        let allPaths: Set<String> = [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/another/bin/agy"
        ]

        XCTAssertEqual(
            AntigravityQuotaService.resolveAgyBinary(
                homeDirectory: home,
                pathEnv: pathEnv,
                fileExists: { allPaths.contains($0) }
            ),
            "\(home)/.local/bin/agy"
        )

        let withoutLocal = allPaths.subtracting(["\(home)/.local/bin/agy"])
        XCTAssertEqual(
            AntigravityQuotaService.resolveAgyBinary(
                homeDirectory: home,
                pathEnv: pathEnv,
                fileExists: { withoutLocal.contains($0) }
            ),
            "/opt/homebrew/bin/agy"
        )

        let withoutHomebrew = withoutLocal.subtracting(["/opt/homebrew/bin/agy"])
        XCTAssertEqual(
            AntigravityQuotaService.resolveAgyBinary(
                homeDirectory: home,
                pathEnv: pathEnv,
                fileExists: { withoutHomebrew.contains($0) }
            ),
            "/usr/local/bin/agy"
        )

        let onlyPath = withoutHomebrew.subtracting(["/usr/local/bin/agy"])
        XCTAssertEqual(
            AntigravityQuotaService.resolveAgyBinary(
                homeDirectory: home,
                pathEnv: pathEnv,
                fileExists: { onlyPath.contains($0) }
            ),
            "/another/bin/agy"
        )

        XCTAssertNil(
            AntigravityQuotaService.resolveAgyBinary(
                homeDirectory: home,
                pathEnv: pathEnv,
                fileExists: { _ in false }
            )
        )
    }

    func testParseGeminiGroupIgnoresThirdPartyAndReportsRemainingPercent() async throws {
        let fixture = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "claude-5h",
                      "window": "5h",
                      "remaining_fraction": 1,
                      "reset_time": "2026-12-15T12:00:00Z"
                    },
                    {
                      "id": "claude-weekly",
                      "window": "weekly",
                      "remaining_fraction": 1,
                      "reset_time": "2026-12-20T00:00:00Z"
                    }
                  ]
                },
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "window": "weekly",
                      "remaining_fraction": 0.56058,
                      "reset_time": "2026-12-21T01:44:46Z"
                    },
                    {
                      "id": "gemini-5h",
                      "window": "5h",
                      "remaining_fraction": 0.86567,
                      "reset_time": "2026-12-15T11:45:00.123456Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """

        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let runner = StubProcessRunner { _, _, _ in
            ProcessResult(
                exitCode: 0,
                stdout: Data(fixture.utf8),
                stderr: Data()
            )
        }
        let service = AntigravityQuotaService(
            runner: runner,
            binaryPathResolver: { "/Users/tester/.local/bin/agy" },
            now: { fixedNow }
        )

        let quota = try await service.fetchQuota()

        XCTAssertEqual(
            runner.calls,
            [
                StubProcessRunner.RecordedCall(
                    executablePath: "/Users/tester/.local/bin/agy",
                    arguments: ["usage", "--json"],
                    timeout: 15
                )
            ]
        )
        XCTAssertEqual(quota.fiveHour.remainingPercent, 86.567, accuracy: 0.01)
        XCTAssertEqual(quota.weekly.remainingPercent, 56.058, accuracy: 0.01)
        XCTAssertEqual(quota.planLabel, "Gemini")
        XCTAssertEqual(quota.fetchedAt, fixedNow)
        XCTAssertEqual(
            quota.fiveHour.resetsAt,
            QuotaFormatting.parseISO8601("2026-12-15T11:45:00.123456Z")
        )
        XCTAssertEqual(
            quota.weekly.resetsAt,
            QuotaFormatting.parseISO8601("2026-12-21T01:44:46Z")
        )
    }

    func testClampsOutOfRangeRemainingFractionsAndHandlesMissingResetTime() async throws {
        let overOneFixture = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-5h",
                      "window": "5h",
                      "remaining_fraction": 1.05
                    },
                    {
                      "id": "gemini-weekly",
                      "window": "weekly",
                      "remaining_fraction": 0.5
                    }
                  ]
                }
              ]
            }
          }
        }
        """

        let overOneService = AntigravityQuotaService(
            runner: StubProcessRunner { _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(overOneFixture.utf8), stderr: Data())
            },
            binaryPathResolver: { "/opt/homebrew/bin/agy" },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        let overOneQuota = try await overOneService.fetchQuota()
        XCTAssertEqual(overOneQuota.fiveHour.remainingPercent, 100)
        XCTAssertNil(overOneQuota.fiveHour.resetsAt)
        XCTAssertEqual(overOneQuota.weekly.remainingPercent, 50)
        XCTAssertNil(overOneQuota.weekly.resetsAt)

        let negativeWeeklyFixture = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-5h",
                      "window": "5h",
                      "remaining_fraction": 0.8
                    },
                    {
                      "id": "gemini-weekly",
                      "window": "weekly",
                      "remaining_fraction": -0.05
                    }
                  ]
                }
              ]
            }
          }
        }
        """

        let negativeWeeklyService = AntigravityQuotaService(
            runner: StubProcessRunner { _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(negativeWeeklyFixture.utf8), stderr: Data())
            },
            binaryPathResolver: { "/opt/homebrew/bin/agy" },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        let exhaustedQuota = try await negativeWeeklyService.fetchQuota()
        XCTAssertEqual(exhaustedQuota.weekly.remainingPercent, 0)
        XCTAssertEqual(exhaustedQuota.fiveHour.remainingPercent, 0)
        XCTAssertNil(exhaustedQuota.weekly.resetsAt)
    }

    func testFailureModesReturnTypedErrors() async {
        let missingBinaryService = AntigravityQuotaService(
            runner: StubProcessRunner { _, _, _ in
                XCTFail("Runner should not be called when binary is missing")
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            },
            binaryPathResolver: { nil },
            now: { Date() }
        )
        await assertThrowsAntigravityError(.binaryNotFound) {
            _ = try await missingBinaryService.fetchQuota()
        }

        let commandFailedService = AntigravityQuotaService(
            runner: StubProcessRunner { _, _, _ in
                ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("boom".utf8))
            },
            binaryPathResolver: { "/usr/local/bin/agy" },
            now: { Date() }
        )
        await assertThrowsAntigravityError(.commandFailed(1)) {
            _ = try await commandFailedService.fetchQuota()
        }

        let timedOutService = AntigravityQuotaService(
            runner: StubProcessRunner { _, _, _ in
                throw ProcessRunnerError.timedOut
            },
            binaryPathResolver: { "/usr/local/bin/agy" },
            now: { Date() }
        )
        await assertThrowsAntigravityError(.timedOut) {
            _ = try await timedOutService.fetchQuota()
        }

        let noGeminiJSON = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Claude and GPT models",
                  "buckets": []
                }
              ]
            }
          }
        }
        """
        let missingGroupService = AntigravityQuotaService(
            runner: StubProcessRunner { _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(noGeminiJSON.utf8), stderr: Data())
            },
            binaryPathResolver: { "/usr/local/bin/agy" },
            now: { Date() }
        )
        await assertThrowsAntigravityError(.geminiGroupNotFound) {
            _ = try await missingGroupService.fetchQuota()
        }

        let malformedService = AntigravityQuotaService(
            runner: StubProcessRunner { _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data("{not valid json".utf8), stderr: Data())
            },
            binaryPathResolver: { "/usr/local/bin/agy" },
            now: { Date() }
        )
        await assertThrowsAntigravityError(.invalidResponse) {
            _ = try await malformedService.fetchQuota()
        }
    }

    func testSystemProcessRunnerHandlesLargeOutputAndTimeout() async throws {
        let runner = SystemProcessRunner()

        let largeResult = try await runner.run(
            executablePath: "/bin/sh",
            arguments: ["-c", "yes 1234567890 | head -c 100000"],
            timeout: 5
        )
        XCTAssertEqual(largeResult.exitCode, 0)
        XCTAssertEqual(largeResult.stdout.count, 100_000)

        let startedAt = Date()
        do {
            _ = try await runner.run(
                executablePath: "/bin/sleep",
                arguments: ["5"],
                timeout: 0.2
            )
            XCTFail("Expected ProcessRunnerError.timedOut")
        } catch let error as ProcessRunnerError {
            XCTAssertEqual(error, .timedOut)
            XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1.5)
        }
    }

    func testSystemProcessRunnerTaskCancellationInFlightAndImmediate() async throws {
        let runner = SystemProcessRunner()

        // In-flight cancellation terminates the running subprocess promptly.
        let inFlightStarted = Date()
        let inFlightTask = Task {
            try await runner.run(
                executablePath: "/bin/sleep",
                arguments: ["5"],
                timeout: 5
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        inFlightTask.cancel()
        do {
            _ = try await inFlightTask.value
            XCTFail("Expected CancellationError for in-flight task cancellation")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(inFlightStarted), 1.5)
        }

        // Immediate cancellation across repeated starts must never crash on a suspended DispatchSource.
        for iteration in 0..<25 {
            let immediateTask = Task {
                try await runner.run(
                    executablePath: "/bin/sleep",
                    arguments: ["5"],
                    timeout: 5
                )
            }
            if iteration.isMultiple(of: 2) {
                await Task.yield()
            }
            immediateTask.cancel()
            do {
                _ = try await immediateTask.value
                XCTFail("Expected CancellationError for immediately cancelled task")
            } catch is CancellationError {
                // Expected cancellation.
            }
        }
    }

    private func assertThrowsAntigravityError(
        _ expected: AntigravityQuotaError,
        file: StaticString = #filePath,
        line: UInt = #line,
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected \(expected), but succeeded", file: file, line: line)
        } catch let error as AntigravityQuotaError {
            XCTAssertEqual(error, expected, file: file, line: line)
            XCTAssertFalse(
                (error.errorDescription ?? "").isEmpty,
                "Expected non-empty Vietnamese errorDescription for \(error)",
                file: file,
                line: line
            )
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }
}
