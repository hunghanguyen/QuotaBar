import Foundation

public protocol QuotaFetching: Sendable {
    func fetchQuota() async throws -> ProviderQuota
}

public enum AntigravityQuotaError: Error, LocalizedError, Equatable, Sendable {
    case binaryNotFound
    case commandFailed(Int32)
    case timedOut
    case invalidResponse
    case geminiGroupNotFound

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            "Không tìm thấy CLI agy"
        case .commandFailed(let code):
            "Lệnh agy thất bại (mã \(code))"
        case .timedOut:
            "Hết thời gian chờ agy"
        case .invalidResponse:
            "Dữ liệu agy không hợp lệ"
        case .geminiGroupNotFound:
            "Không tìm thấy nhóm Gemini Models"
        }
    }
}

public final class AntigravityQuotaService: QuotaFetching, @unchecked Sendable {
    private let runner: ProcessRunning
    private let binaryPathResolver: @Sendable () -> String?
    private let now: @Sendable () -> Date

    public init(
        runner: ProcessRunning = SystemProcessRunner(),
        binaryPathResolver: @escaping @Sendable () -> String? = {
            AntigravityQuotaService.resolveAgyBinary()
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.runner = runner
        self.binaryPathResolver = binaryPathResolver
        self.now = now
    }

    public static func resolveAgyBinary(
        homeDirectory: String = NSHomeDirectory(),
        pathEnv: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        let normalizedHome = homeDirectory.hasSuffix("/")
            ? String(homeDirectory.dropLast())
            : homeDirectory

        var candidates = [
            "\(normalizedHome)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ]

        for entry in pathEnv.split(separator: ":") {
            let trimmed = entry.hasSuffix("/") ? String(entry.dropLast()) : String(entry)
            guard !trimmed.isEmpty else {
                continue
            }
            candidates.append("\(trimmed)/agy")
        }

        return candidates.first(where: fileExists)
    }

    public func fetchQuota() async throws -> ProviderQuota {
        guard let binaryPath = binaryPathResolver(), !binaryPath.isEmpty else {
            throw AntigravityQuotaError.binaryNotFound
        }

        let result: ProcessResult
        do {
            result = try await runner.run(
                executablePath: binaryPath,
                arguments: ["usage", "--json"],
                timeout: 15
            )
        } catch ProcessRunnerError.timedOut {
            throw AntigravityQuotaError.timedOut
        } catch ProcessRunnerError.launchFailed {
            throw AntigravityQuotaError.binaryNotFound
        }

        guard result.exitCode == 0 else {
            throw AntigravityQuotaError.commandFailed(result.exitCode)
        }

        return try Self.parseResponse(result.stdout, fetchedAt: now())
    }

    private static func parseResponse(_ data: Data, fetchedAt: Date) throws -> ProviderQuota {
        let payload: AgyUsagePayload
        do {
            payload = try JSONDecoder().decode(AgyUsagePayload.self, from: data)
        } catch {
            throw AntigravityQuotaError.invalidResponse
        }

        let groups = payload.command.data.groups
        guard let geminiGroup = groups.first(where: { $0.name == "Gemini Models" })
            ?? groups.first(where: { $0.name.localizedCaseInsensitiveContains("gemini") })
        else {
            throw AntigravityQuotaError.geminiGroupNotFound
        }

        guard
            let fiveHourBucket = geminiGroup.buckets.first(where: { $0.window == "5h" }),
            let weeklyBucket = geminiGroup.buckets.first(where: { $0.window == "weekly" })
        else {
            throw AntigravityQuotaError.invalidResponse
        }

        return ProviderQuota(
            fiveHour: makeWindow(from: fiveHourBucket),
            weekly: makeWindow(from: weeklyBucket),
            planLabel: "Gemini",
            fetchedAt: fetchedAt
        )
    }

    private static func makeWindow(from bucket: AgyUsagePayload.Bucket) -> QuotaWindow {
        let remainingPercent = bucket.remainingFraction * 100.0
        let resetsAt = QuotaFormatting.parseISO8601(bucket.resetTime)
        return QuotaWindow(remainingPercent: remainingPercent, resetsAt: resetsAt)
    }
}

private struct AgyUsagePayload: Decodable {
    struct Command: Decodable {
        struct PayloadData: Decodable {
            let groups: [Group]
        }

        let data: PayloadData
    }

    struct Group: Decodable {
        let name: String
        let buckets: [Bucket]
    }

    struct Bucket: Decodable {
        let id: String?
        let window: String
        let remainingFraction: Double
        let resetTime: String?

        enum CodingKeys: String, CodingKey {
            case id
            case window
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }

    let command: Command
}
