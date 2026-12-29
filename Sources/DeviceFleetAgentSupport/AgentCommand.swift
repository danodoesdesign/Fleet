import DeviceFleetCore
import Foundation

public enum AgentCommand: Sendable, Equatable {
    case list
    case rename(deviceID: String, name: String)
    case resetName(deviceID: String)
    case acquire(target: String, owner: String, ttlSeconds: Double)
    case heartbeat(sessionID: UUID, owner: String, ttlSeconds: Double)
    case release(sessionID: UUID, owner: String)
    case action(AgentActionRequest)
    case jobStatus(jobID: UUID)
    case cancel(jobID: UUID)
    /// Polls a job until it finishes, a device asks for something, or time runs out.
    case waitForJob(jobID: UUID, timeoutSeconds: Double)
    case checklist(device: String)
    case apps(device: String, search: String?)
    case actions(device: String?)
    case addAction(device: String, applicationID: String, name: String?)
    case removeAction(action: String, device: String?)
    case runAction(action: String, device: String?, owner: String, sessionID: UUID?)
}

public struct AgentActionRequest: Sendable, Equatable {
    public var target: String
    public var owner: String
    public var sessionID: UUID?
    public var leaseSessionIDs: [String: UUID]
    public var action: AgentAction

    public init(
        target: String,
        owner: String,
        sessionID: UUID? = nil,
        leaseSessionIDs: [String: UUID] = [:],
        action: AgentAction
    ) {
        self.target = target
        self.owner = owner
        self.sessionID = sessionID
        self.leaseSessionIDs = leaseSessionIDs
        self.action = action
    }
}

public enum AgentAction: Sendable, Equatable {
    case readPreferences
    case setVolume(percent: Double)
    case setBrightness(percent: Double)
    case adjustVolume(DeviceLevelAdjustment)
    case adjustBrightness(DeviceLevelAdjustment)
    case setAppearance(DeviceAppearance)
    case adjustTextSize(TextSizeAdjustment)
    case setTextScale(Double)
    case setAndroidNightMode(AndroidNightMode)
    case openURL(String)
    case install(path: String, applicationID: String)
    case launch(applicationID: String)
    case inspect
    case screenshot(outputPath: String?)
    case tap(x: Double, y: Double)
    case type(String)
    case scroll(direction: ScrollDirection, amount: Double)
    case lock
    case unlock
    case restart
    case shutdown
}

func trimmedAgentURLInput(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespacesAndNewlines)
}

public enum ScrollDirection: String, Sendable, Equatable, Codable, CaseIterable {
    case up
    case down
    case left
    case right
}

public struct AgentCommandResult: Sendable, Equatable {
    public var payload: JSONValue
    public var summary: String
    public var isError: Bool
    public var errorCode: String?

    public init(payload: JSONValue, summary: String, isError: Bool = false, errorCode: String? = nil) {
        self.payload = payload
        self.summary = summary
        self.isError = isError
        self.errorCode = errorCode
    }

    public static func failure(code: String, message: String, details: JSONValue? = nil) -> AgentCommandResult {
        var error: [String: JSONValue] = ["code": .string(code), "message": .string(message)]
        if let details { error["details"] = details }
        return AgentCommandResult(
            payload: .object(["error": .object(error)]), summary: message, isError: true, errorCode: code)
    }
}

public protocol AgentCommandExecuting: Sendable {
    func execute(_ command: AgentCommand) async -> AgentCommandResult
}
