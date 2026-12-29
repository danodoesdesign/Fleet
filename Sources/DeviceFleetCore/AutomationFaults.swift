import Foundation

/// A fault on this Mac that stops full control. No device can cause or cure one,
/// so these never mark a device as needing attention.
public enum MacFault: String, Codable, CaseIterable, Sendable {
    case nodeMissing = "mac_node_missing"
    case nodeTooOld = "mac_node_too_old"
    case helperMissing = "mac_helper_missing"
    case helperStopped = "mac_helper_stopped"
    case helperSlow = "mac_helper_slow"
    case signingMissing = "mac_signing_missing"
    case buildFailed = "mac_build_failed"
    case olderPhoneToolsMissing = "mac_older_phone_tools_missing"
    case developerFilesMissing = "mac_developer_files_missing"

    public var summary: String {
        switch self {
        case .nodeMissing:
            "Fleet can’t start the helper that taps and types, because it can’t find Node on this Mac."
        case .nodeTooOld:
            "Fleet can’t start the helper that taps and types, because the Node on this Mac is too old for it."
        case .helperMissing:
            "The helper that taps and types isn’t installed on this Mac."
        case .helperStopped:
            "The helper that taps and types stopped as soon as Fleet started it."
        case .helperSlow:
            "The helper that taps and types took too long to start on this Mac."
        case .signingMissing:
            "This copy of Fleet isn’t signed with an Apple Development team, so it can’t put its helper on the device."
        case .buildFailed:
            "Xcode couldn’t build the helper that Fleet puts on the device."
        case .olderPhoneToolsMissing:
            "This Mac doesn’t have libimobiledevice and ideviceinstaller, which Fleet uses for phones before iOS 17."
        case .developerFilesMissing:
            "Opening apps and taking screenshots on this phone need Apple’s developer files for its version of iOS, "
                + "and this Mac doesn’t have them."
        }
    }
}

/// Something only the person holding the device can do.
public enum DeviceNeed: String, Codable, CaseIterable, Sendable {
    case unlock = "device_locked"
    case developerMode = "device_developer_mode_off"
    case trustDeveloper = "device_developer_not_trusted"
    case enableUIAutomation = "device_ui_automation_off"

    public func summary(deviceName: String) -> String {
        switch self {
        case .unlock: "\(deviceName) is locked. Unlock it and leave the screen on."
        case .developerMode: "Developer Mode is off on \(deviceName)."
        case .trustDeveloper: "\(deviceName) doesn’t trust Fleet’s helper yet."
        case .enableUIAutomation: "\(deviceName) needs its passcode before it allows full control."
        }
    }
}

/// Why full control isn't working, kept with the device it was tried on.
public struct AutomationIssue: Codable, Equatable, Sendable {
    public enum Cause: String, Codable, Sendable {
        case mac
        case device
        /// Fleet has the real error but can't tell which side it came from.
        case unknown
    }

    public var cause: Cause
    public var code: String
    public var summary: String
    /// The original error, unedited apart from its length.
    public var detail: String?

    public init(cause: Cause, code: String, summary: String, detail: String? = nil) {
        self.cause = cause
        self.code = code
        self.summary = summary
        self.detail = detail
    }

    public init(_ error: any Error) {
        let fleetError = error as? DeviceFleetError
        switch fleetError {
        case let .macFault(fault, detail):
            self.init(cause: .mac, code: fault.rawValue, summary: fault.summary, detail: detail)
        case let .deviceNeeds(need, device, detail):
            self.init(
                cause: .device, code: need.rawValue, summary: need.summary(deviceName: device), detail: detail)
        default:
            self.init(
                cause: .unknown,
                code: fleetError?.code ?? "automation_failed",
                summary: "Full control didn’t start, and the error doesn’t say why.",
                detail: error.localizedDescription
            )
        }
    }

    public static let stoppedCode = "full_control_stopped"
    static let stopped = AutomationIssue(
        cause: .unknown, code: stoppedCode, summary: "Full control was working, then the device stopped answering it.")

    public var macFault: MacFault? { MacFault(rawValue: code) }
    public var deviceNeed: DeviceNeed? { DeviceNeed(rawValue: code) }
}

/// Reads Appium, Xcode, and devicectl output for causes it recognises. Text it
/// doesn't recognise is returned unchanged, never turned into a guess.
enum AutomationFailureClassifier {
    static func serverStartFailure(output: String) -> DeviceFleetError {
        let lowercased = output.lowercased()
        let detail = tail(of: output)
        if lowercased.contains("env: node: no such file") || lowercased.contains("node: command not found") {
            return .macFault(.nodeMissing, detail: detail)
        }
        if lowercased.contains("node version must be") || lowercased.contains("unsupported engine")
            || lowercased.contains("node.js version")
        {
            return .macFault(.nodeTooOld, detail: detail)
        }
        return .macFault(.helperStopped, detail: detail)
    }

    static func sessionFailure(_ message: String, deviceName: String) -> DeviceFleetError {
        let detail = tail(of: message)
        if let need = deviceNeed(in: message) {
            return .deviceNeeds(need, device: deviceName, detail: detail)
        }
        let lowercased = message.lowercased()
        if lowercased.contains("no signing certificate") || lowercased.contains("requires a development team")
            || lowercased.contains("no profiles for") || lowercased.contains("xcodebuild failed with code 65")
            || lowercased.contains("xcodebuild failed with code 70")
        {
            return .macFault(.buildFailed, detail: detail)
        }
        if lowercased.contains("could not find a driver for automationname") {
            return .macFault(.helperMissing, detail: detail)
        }
        return .transport(detail ?? "Appium refused to start a session without saying why")
    }

    static func deviceNeed(in message: String) -> DeviceNeed? {
        let lowercased = message.lowercased()
        let locked = [
            "device was not, or could not be, unlocked", "device was still locked", "device is locked",
            "unlock the device", "has not been unlocked recently", "to continue, unlock",
            "device is passcode protected",
        ]
        if locked.contains(where: lowercased.contains)
            || lowercased.range(of: #"unlock .+ to continue"#, options: .regularExpression) != nil
        {
            return .unlock
        }
        if lowercased.contains("enable ui automation") || lowercased.contains("enabling automation mode") {
            return .enableUIAutomation
        }
        if lowercased.contains("developer mode disabled") || lowercased.contains("developer mode is disabled")
            || lowercased.contains("enable developer mode")
        {
            return .developerMode
        }
        if lowercased.contains("has not been explicitly trusted")
            || lowercased.contains("developer app certificate is not trusted")
        {
            return .trustDeveloper
        }
        return nil
    }

    /// Appium replies `{"value":{"error":…,"message":…,"stacktrace":…}}`.
    static func message(fromAppiumResponse data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let value = json["value"] as? [String: Any],
            let message = value["message"] as? String, !message.isEmpty
        {
            return message
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The last lines carry the reason; the rest is banner and progress.
    static func tail(of output: String, limit: Int = 1_200) -> String? {
        let cleaned = output.replacingOccurrences(
            of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > limit ? "…" + String(cleaned.suffix(limit)) : cleaned
    }
}

/// Drains a child process's output so it can never block on a full pipe, and
/// keeps only the end of it.
final class ProcessOutputTail: @unchecked Sendable {
    let pipe = Pipe()
    private let lock = NSLock()
    private var data = Data()
    private var reachedEnd = false
    private let limit: Int

    init(limit: Int = 32_768) {
        self.limit = limit
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil }
            self?.append(chunk)
        }
    }

    private func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        if chunk.isEmpty { reachedEnd = true }
        data.append(chunk)
        if data.count > limit { data = Data(data.suffix(limit)) }
    }

    private var snapshot: (text: String, finished: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (String(decoding: data, as: UTF8.self), reachedEnd)
    }

    var text: String { snapshot.text }

    /// The process can be gone a moment before its last words are read.
    func finalText() async -> String {
        for _ in 0..<50 {
            if snapshot.finished { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return text
    }
}

public protocol NodeLocating: Sendable {
    /// The folder to put first in `PATH`, or a `macFault` saying what is wrong.
    func nodeDirectory() async throws -> URL
}

/// Finds a Node that Appium accepts. Apps opened from Finder or at login get a
/// bare `PATH`, so Fleet has to look in the places people really install Node.
public struct NodeRuntimeLocator: NodeLocating {
    public let runner: any CommandRunning
    private let candidates: @Sendable () -> [URL]

    public init(
        runner: any CommandRunning = ProcessCommandRunner(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.runner = runner
        self.candidates = { Self.installedCandidates(environment: environment, homeDirectory: homeDirectory) }
    }

    init(runner: any CommandRunning, candidates: [URL]) {
        self.runner = runner
        self.candidates = { candidates }
    }

    public func nodeDirectory() async throws -> URL {
        var rejected: [String] = []
        for candidate in candidates() {
            try Task.checkCancellation()
            let invocation = CommandInvocation(executableURL: candidate, arguments: ["--version"])
            guard let result = try? await runner.run(invocation), result.exitCode == 0 else {
                rejected.append("\(candidate.path) didn’t run")
                continue
            }
            let version = result.standardOutputString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isSupported(version) else {
                rejected.append("\(candidate.path) is \(version)")
                continue
            }
            return Self.directory(for: candidate)
        }
        try Task.checkCancellation()
        if rejected.isEmpty {
            throw DeviceFleetError.macFault(.nodeMissing, detail: "No node program in any of the usual folders")
        }
        throw DeviceFleetError.macFault(
            .nodeTooOld,
            detail: rejected.joined(separator: "\n") + "\nIt needs Node 20.19 or later, 22.12 or later, or 24 or later."
        )
    }

    /// Appium 3's own rule: ^20.19.0 || ^22.12.0 || >=24.0.0.
    static func isSupported(_ version: String) -> Bool {
        let parts = version.drop { $0 == "v" }.split(separator: ".").prefix(2).compactMap { Int($0) }
        guard parts.count == 2 else { return false }
        switch parts[0] {
        case 20: return parts[1] >= 19
        case 22: return parts[1] >= 12
        default: return parts[0] >= 24
        }
    }

    /// Follows a link such as `~/.local/bin/node` to Node's own folder, so the
    /// link's neighbours don't jump the queue in `PATH`. Version-manager shims
    /// point at a differently named program and must be run where they are.
    private static func directory(for candidate: URL) -> URL {
        let resolved = candidate.resolvingSymlinksInPath()
        return (resolved.lastPathComponent == "node" ? resolved : candidate).deletingLastPathComponent()
    }

    static func installedCandidates(
        environment: [String: String],
        homeDirectory: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        var paths: [String] = []
        if let override = environment["DEVICE_FLEET_NODE_PATH"] { paths.append(override) }
        paths += (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/node" }
        let home = homeDirectory.path
        paths += [
            "\(home)/.local/bin/node", "/opt/homebrew/bin/node", "/usr/local/bin/node", "/opt/local/bin/node",
            "\(home)/.volta/bin/node", "\(home)/n/bin/node", "\(home)/.asdf/shims/node",
            "\(home)/.local/share/mise/shims/node",
        ]
        let versioned: [(root: String, suffix: String)] = [
            ("\(home)/.nvm/versions/node", "bin/node"),
            ("\(home)/.local/share/fnm/node-versions", "installation/bin/node"),
            ("\(home)/Library/Application Support/fnm/node-versions", "installation/bin/node"),
            ("\(home)/.nodenv/versions", "bin/node"),
            ("/opt/homebrew/Cellar/node", "bin/node"),
        ]
        for (root, suffix) in versioned {
            let versions = (try? fileManager.contentsOfDirectory(atPath: root)) ?? []
            paths +=
                versions
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { "\(root)/\($0)/\(suffix)" }
        }
        let kegs = (try? fileManager.contentsOfDirectory(atPath: "/opt/homebrew/opt")) ?? []
        paths += kegs.filter { $0.hasPrefix("node@") }.sorted().reversed().map { "/opt/homebrew/opt/\($0)/bin/node" }

        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted && fileManager.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }
}
