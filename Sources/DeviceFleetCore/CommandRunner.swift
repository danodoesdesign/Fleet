import Foundation

public struct CommandInvocation: Codable, Equatable, Sendable {
    public var executableURL: URL
    public var arguments: [String]
    public var environment: [String: String]?

    public init(executableURL: URL, arguments: [String], environment: [String: String]? = nil) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
    }
}

public struct CommandResult: Codable, Equatable, Sendable {
    public var exitCode: Int32
    public var standardOutput: Data
    public var standardError: Data

    public init(exitCode: Int32, standardOutput: Data = Data(), standardError: Data = Data()) {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
    }

    public var standardOutputString: String {
        String(decoding: standardOutput, as: UTF8.self)
    }

    public var standardErrorString: String {
        String(decoding: standardError, as: UTF8.self)
    }

    public func requireSuccess(for command: CommandInvocation) throws -> CommandResult {
        guard exitCode == 0 else {
            let detail = standardErrorString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw DeviceFleetError.commandFailed(
                executable: command.executableURL.lastPathComponent,
                exitCode: exitCode,
                message: detail.isEmpty ? "No error output" : detail
            )
        }
        return self
    }
}

public protocol CommandRunning: Sendable {
    func run(_ command: CommandInvocation) async throws -> CommandResult
}

/// Executes tools directly with an argument vector. It never invokes a shell,
/// so device names, URLs, text, and paths cannot be interpreted as shell code.
public struct ProcessCommandRunner: CommandRunning {
    public init() {}

    public func run(_ command: CommandInvocation) async throws -> CommandResult {
        guard command.executableURL.isFileURL, command.executableURL.path.hasPrefix("/") else {
            throw DeviceFleetError.transport("Command executable must be an absolute file URL")
        }

        let processBox = ProcessTerminationBox()
        return try await withTaskCancellationHandler {
            let result = try await Task.detached(priority: nil) {
                try Task.checkCancellation()

                let process = Process()
                let output = Pipe()
                let error = Pipe()
                process.executableURL = command.executableURL
                process.arguments = command.arguments
                if let environment = command.environment {
                    process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, supplied in
                        supplied
                    }
                }
                process.standardOutput = output
                process.standardError = error

                do {
                    try process.run()
                    processBox.install(process)
                } catch {
                    throw DeviceFleetError.transport(
                        "Could not start \(command.executableURL.path): \(error.localizedDescription)")
                }

                async let outputData = output.fileHandleForReading.readToEnd() ?? Data()
                async let errorData = error.fileHandleForReading.readToEnd() ?? Data()
                process.waitUntilExit()
                processBox.clear(process)
                let result = CommandResult(
                    exitCode: process.terminationStatus,
                    standardOutput: try await outputData,
                    standardError: try await errorData
                )
                try Task.checkCancellation()
                return result
            }.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            processBox.terminate()
        }
    }
}

private final class ProcessTerminationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var isCancelled = false

    func install(_ process: Process) {
        lock.lock()
        self.process = process
        let shouldTerminate = isCancelled
        lock.unlock()
        if shouldTerminate, process.isRunning { process.terminate() }
    }

    func clear(_ process: Process) {
        lock.lock()
        if self.process === process { self.process = nil }
        lock.unlock()
    }

    func terminate() {
        lock.lock()
        isCancelled = true
        let process = process
        lock.unlock()
        if process?.isRunning == true { process?.terminate() }
    }
}
