import Foundation

public struct ProcessResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum ProcessRunnerError: Error, Equatable, Sendable {
    case timedOut
    case launchFailed(String)
}

public protocol ProcessRunning: Sendable {
    func run(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessResult
}

public struct SystemProcessRunner: ProcessRunning {
    public init() {}

    public func run(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessResult {
        try Task.checkCancellation()
        guard timeout > 0 else {
            throw ProcessRunnerError.timedOut
        }

        let state = RunState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard state.setContinuation(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                DispatchQueue.global(qos: .userInitiated).async {
                    launchAndWait(
                        executablePath: executablePath,
                        arguments: arguments,
                        timeout: timeout,
                        state: state
                    )
                }
            }
        } onCancel: {
            state.terminateAndFinish(with: CancellationError())
        }
    }

    private func launchAndWait(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval,
        state: RunState
    ) {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            state.finish(with: .failure(ProcessRunnerError.launchFailed(error.localizedDescription)))
            return
        }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + timeout, leeway: .milliseconds(10))
        timer.setEventHandler {
            state.terminateAndFinish(with: ProcessRunnerError.timedOut)
        }

        guard state.attach(process: process, timer: timer) else {
            if process.isRunning {
                process.terminate()
            }
            return
        }
        timer.resume()

        let readGroup = DispatchGroup()
        let stdoutBox = DataBox()
        let stderrBox = DataBox()

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        process.waitUntilExit()
        readGroup.wait()

        state.finish(
            with: .success(
                ProcessResult(
                    exitCode: process.terminationStatus,
                    stdout: stdoutBox.data,
                    stderr: stderrBox.data
                )
            )
        )
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}

private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ProcessResult, Error>?
    private var process: Process?
    private var timer: (any DispatchSourceTimer)?
    private var cancelledBeforeStart = false

    func setContinuation(_ continuation: CheckedContinuation<ProcessResult, Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelledBeforeStart {
            return false
        }
        self.continuation = continuation
        return true
    }

    func attach(process: Process, timer: any DispatchSourceTimer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if continuation == nil {
            timer.cancel()
            return false
        }
        self.process = process
        self.timer = timer
        return true
    }

    func finish(with result: Result<ProcessResult, Error>) {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        let timer = self.timer
        self.timer = nil
        self.process = nil
        lock.unlock()

        timer?.cancel()
        continuation.resume(with: result)
    }

    func terminateAndFinish(with error: Error) {
        lock.lock()
        guard let continuation else {
            cancelledBeforeStart = true
            lock.unlock()
            return
        }
        self.continuation = nil
        let process = self.process
        let timer = self.timer
        self.process = nil
        self.timer = nil
        lock.unlock()

        timer?.cancel()
        if let process, process.isRunning {
            process.terminate()
        }
        continuation.resume(throwing: error)
    }
}
