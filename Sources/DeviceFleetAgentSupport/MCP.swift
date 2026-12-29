import DeviceFleetCore
import Foundation

public struct MCPServer: Sendable {
    public static let legacyProtocolVersion = "2025-11-25"
    public static let modernProtocolVersion = "2026-07-28"
    private let executor: any AgentCommandExecuting

    public init(executor: any AgentCommandExecuting) {
        self.executor = executor
    }

    /// Processes one JSON-RPC message. Notifications intentionally return nil.
    public func process(line: String) async -> String? {
        let decoder = JSONDecoder()
        let data = Data(line.utf8)
        let rawObject: [String: JSONValue]
        do {
            let value = try decoder.decode(JSONValue.self, from: data)
            guard case .object(let object) = value else {
                return encode(response: .error(id: .null, code: -32600, message: "Invalid Request"))
            }
            rawObject = object
        } catch {
            return encode(response: .error(id: .null, code: -32700, message: "Parse error"))
        }
        let requestID = rawObject.keys.contains("id") ? rawObject["id"] ?? .null : nil
        let request: JSONRPCRequest
        do {
            request = try decoder.decode(JSONRPCRequest.self, from: data)
        } catch {
            return encode(response: .error(id: requestID ?? .null, code: -32600, message: "Invalid Request"))
        }

        guard request.jsonrpc == "2.0", !request.method.isEmpty else {
            return encode(response: .error(id: requestID ?? .null, code: -32600, message: "Invalid Request"))
        }
        guard let id = requestID else { return nil }
        let modern = request.modernProtocolVersion == Self.modernProtocolVersion

        switch request.method {
        case "server/discover":
            return encode(
                response: .success(
                    id: id,
                    result: Self.modernResult(
                        .object([
                            "supportedVersions": .array([.string(Self.modernProtocolVersion)]),
                            "capabilities": .object(["tools": .object([:])]),
                            "instructions": .string(
                                "Use leases before device actions. Jobs report an outcome for every targeted device."),
                        ]),
                        cacheable: true
                    )
                )
            )
        case "initialize":
            return encode(
                response: .success(
                    id: id,
                    result: .object([
                        "protocolVersion": .string(Self.legacyProtocolVersion),
                        "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
                        "serverInfo": .object([
                            "name": .string("fleet"),
                            "version": .string("0.1.0"),
                        ]),
                    ])
                )
            )
        case "ping":
            return encode(response: .success(id: id, result: modern ? Self.modernResult(.object([:])) : .object([:])))
        case "tools/list":
            return encode(
                response: .success(
                    id: id,
                    result: modern
                        ? Self.modernResult(.object(["tools": .array(Self.tools.map(\.jsonValue))]), cacheable: true)
                        : .object(["tools": .array(Self.tools.map(\.jsonValue))])
                )
            )
        case "tools/call":
            do {
                let command = try Self.parseToolCall(request.params)
                let result = await executor.execute(command)
                let toolResult = Self.toolResult(result)
                return encode(response: .success(id: id, result: modern ? Self.modernResult(toolResult) : toolResult))
            } catch {
                return encode(response: .error(id: id, code: -32602, message: String(describing: error)))
            }
        default:
            return encode(response: .error(id: id, code: -32601, message: "Method not found"))
        }
    }

    private func encode(response: JSONRPCResponse) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(response.value), let output = String(data: data, encoding: .utf8) else {
            return "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}"
        }
        return output
    }

    private static func toolResult(_ result: AgentCommandResult) -> JSONValue {
        .object([
            "content": .array([.object(["type": .string("text"), "text": .string(result.summary)])]),
            "structuredContent": result.payload,
            "isError": .bool(result.isError),
        ])
    }

    private static func modernResult(_ result: JSONValue, cacheable: Bool = false) -> JSONValue {
        guard case .object(var object) = result else { return result }
        object["resultType"] = .string("complete")
        object["_meta"] = .object([
            "io.modelcontextprotocol/serverInfo": .object([
                "name": .string("fleet"),
                "version": .string("0.1.0"),
            ])
        ])
        if cacheable {
            object["ttlMs"] = .integer(60_000)
            object["cacheScope"] = .string("private")
        }
        return .object(object)
    }

    private static func parseToolCall(_ params: JSONValue?) throws -> AgentCommand {
        let params = try MCPArguments(params, context: "tools/call params")
        let name = try params.string("name")
        let arguments = try MCPArguments(params.optional("arguments") ?? .object([:]), context: "tool arguments")
        return try makeCommand(tool: name, arguments: arguments)
    }

    private static func makeCommand(tool name: String, arguments: MCPArguments) throws -> AgentCommand {
        switch name {
        case "list_devices", "list": return .list
        case "rename_device":
            return .rename(deviceID: try arguments.string("device_id"), name: try arguments.string("name"))
        case "reset_device_name": return .resetName(deviceID: try arguments.string("device_id"))
        case "acquire":
            return .acquire(
                target: try arguments.string("target"),
                owner: try arguments.string("owner"),
                ttlSeconds: try arguments.positiveNumber("ttl_seconds", default: 120)
            )
        case "heartbeat":
            return .heartbeat(
                sessionID: try arguments.uuid("session"),
                owner: try arguments.string("owner"),
                ttlSeconds: try arguments.positiveNumber("ttl_seconds", default: 120)
            )
        case "release":
            return .release(sessionID: try arguments.uuid("session"), owner: try arguments.string("owner"))
        case "job_status": return .jobStatus(jobID: try arguments.uuid("job_id"))
        case "wait_for_job":
            return .waitForJob(
                jobID: try arguments.uuid("job_id"),
                timeoutSeconds: min(try arguments.positiveNumber("timeout_seconds", default: 45), 600))
        case "setup_checklist": return .checklist(device: try arguments.string("device"))
        case "list_apps":
            return .apps(device: try arguments.string("device"), search: try arguments.optionalString("search"))
        case "list_actions": return .actions(device: try arguments.optionalString("device"))
        case "add_action":
            return .addAction(
                device: try arguments.string("device"), applicationID: try arguments.string("app_id"),
                name: try arguments.optionalString("name"))
        case "remove_action":
            return .removeAction(
                action: try arguments.string("action"), device: try arguments.optionalString("device"))
        case "run_action":
            return .runAction(
                action: try arguments.string("action"), device: try arguments.optionalString("device"),
                owner: try arguments.string("owner"), sessionID: try arguments.optionalUUID("session"))
        case "cancel_job", "cancel": return .cancel(jobID: try arguments.uuid("job_id"))
        default:
            return .action(try makeAction(tool: name, arguments: arguments))
        }
    }

    private static func makeAction(tool name: String, arguments: MCPArguments) throws -> AgentActionRequest {
        let action: AgentAction
        switch name {
        case "read_preferences": action = .readPreferences
        case "set_volume", "set_brightness":
            let percent = try arguments.number("percent")
            guard percent.isFinite, (0...100).contains(percent) else {
                throw MCPInputError("percent must be between 0 and 100")
            }
            action = name == "set_volume" ? .setVolume(percent: percent) : .setBrightness(percent: percent)
        case "adjust_volume", "adjust_brightness":
            guard let direction = DeviceLevelAdjustment(rawValue: try arguments.string("direction")) else {
                throw MCPInputError("direction must be increase or decrease")
            }
            action = name == "adjust_volume" ? .adjustVolume(direction) : .adjustBrightness(direction)
        case "set_appearance":
            guard let style = DeviceAppearance(rawValue: try arguments.string("style")) else {
                throw MCPInputError("style must be light or dark")
            }
            action = .setAppearance(style)
        case "adjust_text_size":
            guard let direction = TextSizeAdjustment(rawValue: try arguments.string("direction")) else {
                throw MCPInputError("direction must be smaller or larger")
            }
            action = .adjustTextSize(direction)
        case "set_text_scale":
            let scale = try arguments.number("scale")
            guard scale.isFinite, (0.5...2).contains(scale) else {
                throw MCPInputError("scale must be between 0.5 and 2.0")
            }
            action = .setTextScale(scale)
        case "set_android_night_mode":
            guard let mode = AndroidNightMode(rawValue: try arguments.string("mode")) else {
                throw MCPInputError("mode must be auto, no, yes, custom, custom_schedule, or custom_bedtime")
            }
            action = .setAndroidNightMode(mode)
        case "open_url":
            let rawURL = trimmedAgentURLInput(try arguments.string("url"))
            guard !rawURL.isEmpty else { throw MCPInputError("url must be a non-empty string") }
            action = .openURL(rawURL)
        case "install":
            action = .install(path: try arguments.string("path"), applicationID: try arguments.string("app_id"))
        case "launch": action = .launch(applicationID: try arguments.string("app_id"))
        case "inspect": action = .inspect
        case "screenshot": action = .screenshot(outputPath: try arguments.optionalString("output"))
        case "tap": action = .tap(x: try arguments.number("x"), y: try arguments.number("y"))
        case "type": action = .type(try arguments.string("text", allowEmpty: true))
        case "scroll":
            let rawDirection = try arguments.string("direction")
            guard let direction = ScrollDirection(rawValue: rawDirection) else {
                throw MCPInputError("direction must be up, down, left, or right")
            }
            action = .scroll(direction: direction, amount: try arguments.positiveNumber("amount", default: 0.5))
        case "lock": action = .lock
        case "unlock": action = .unlock
        case "restart": action = .restart
        case "shutdown": action = .shutdown
        default: throw MCPInputError("Unknown tool: \(name)")
        }
        let sessionID = try arguments.optionalUUID("session")
        let leaseSessionIDs = try arguments.leaseMap("leases")
        guard sessionID == nil || leaseSessionIDs.isEmpty else {
            throw MCPInputError("Use either session or leases, not both")
        }
        return AgentActionRequest(
            target: try arguments.string("target"),
            owner: try arguments.string("owner"),
            sessionID: sessionID,
            leaseSessionIDs: leaseSessionIDs,
            action: action
        )
    }
}

private struct JSONRPCRequest: Decodable {
    var jsonrpc: String?
    var method: String
    var params: JSONValue?

    var modernProtocolVersion: String? {
        params?.objectValue?["_meta"]?.objectValue?["io.modelcontextprotocol/protocolVersion"]?.stringValue
    }
}

private enum JSONRPCResponse {
    case success(id: JSONValue, result: JSONValue)
    case error(id: JSONValue, code: Int64, message: String)

    var value: JSONValue {
        switch self {
        case .success(let id, let result):
            return .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
        case .error(let id, let code, let message):
            return .object([
                "jsonrpc": .string("2.0"),
                "id": id,
                "error": .object(["code": .integer(code), "message": .string(message)]),
            ])
        }
    }
}

private struct MCPInputError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private struct MCPArguments {
    let values: [String: JSONValue]

    init(_ value: JSONValue?, context: String) throws {
        guard case .object(let values) = value else { throw MCPInputError("\(context) must be an object") }
        self.values = values
    }

    func optional(_ key: String) -> JSONValue? { values[key] }

    func string(_ key: String, allowEmpty: Bool = false) throws -> String {
        guard case .string(let value) = values[key], allowEmpty || !value.isEmpty else {
            throw MCPInputError("\(key) must be a \(allowEmpty ? "string" : "non-empty string")")
        }
        return value
    }

    func optionalString(_ key: String) throws -> String? {
        guard let rawValue = values[key] else { return nil }
        guard case .string(let value) = rawValue, !value.isEmpty else {
            throw MCPInputError("\(key) must be a non-empty string")
        }
        return value
    }

    func number(_ key: String) throws -> Double {
        guard let value = values[key]?.doubleValue, value.isFinite else {
            throw MCPInputError("\(key) must be a number")
        }
        return value
    }

    func positiveNumber(_ key: String, default defaultValue: Double) throws -> Double {
        guard values[key] != nil else { return defaultValue }
        let value = try number(key)
        guard value > 0 else { throw MCPInputError("\(key) must be greater than zero") }
        return value
    }

    func uuid(_ key: String) throws -> UUID {
        let rawValue = try string(key)
        guard let value = UUID(uuidString: rawValue) else { throw MCPInputError("\(key) must be a UUID") }
        return value
    }

    func optionalUUID(_ key: String) throws -> UUID? {
        guard values[key] != nil else { return nil }
        return try uuid(key)
    }

    func leaseMap(_ key: String) throws -> [String: UUID] {
        guard let rawValue = values[key] else { return [:] }
        guard case .object(let entries) = rawValue, !entries.isEmpty else {
            throw MCPInputError("\(key) must be a non-empty object mapping device IDs to session UUIDs")
        }
        var result: [String: UUID] = [:]
        for (deviceID, value) in entries {
            guard !deviceID.isEmpty, case .string(let rawSession) = value, let sessionID = UUID(uuidString: rawSession)
            else {
                throw MCPInputError("\(key) must map each non-empty device ID to a session UUID string")
            }
            result[deviceID] = sessionID
        }
        return result
    }
}

private struct MCPTool: Sendable {
    var name: String
    var description: String
    var properties: [String: JSONValue]
    var required: [String]

    var jsonValue: JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array(required.map(JSONValue.string)),
                "additionalProperties": .bool(false),
            ]),
        ])
    }
}

extension MCPServer {
    fileprivate static let tools: [MCPTool] = {
        let target = JSONValue.object([
            "type": .string("string"),
            "description": .string(
                "Short device name such as duo, stable device ID, or all-devices, all-phones, all-apple, or all-android"
            ),
        ])
        let owner = JSONValue.object([
            "type": .string("string"), "description": .string("Agent or user owning the lease"),
        ])
        let session = JSONValue.object([
            "type": .string("string"),
            "format": .string("uuid"),
            "description": .string("Lease session ID for a single-device target; mutually exclusive with leases"),
        ])
        let leases = JSONValue.object([
            "type": .string("object"),
            "description": .string("Complete device-ID to lease-session UUID map for a multi-device target"),
            "minProperties": .integer(1),
            "additionalProperties": .object(["type": .string("string"), "format": .string("uuid")]),
        ])
        let actionBase = ["target": target, "owner": owner, "session": session, "leases": leases]
        let actionRequired = ["target", "owner"]

        func action(
            _ name: String,
            _ description: String,
            properties: [String: JSONValue] = [:],
            required: [String] = []
        ) -> MCPTool {
            let automationActions: Set<String> = [
                "read_preferences", "set_appearance", "adjust_volume", "inspect", "tap", "type", "scroll", "lock",
                "unlock",
            ]
            let preparationNote =
                automationActions.contains(name)
                ? "; starts and health-checks UI automation first when required on a Connected target. The device may need manual passcode approval"
                : ""
            return MCPTool(
                name: name,
                description: description + preparationNote,
                properties: actionBase.merging(properties) { _, new in new },
                required: actionRequired + required
            )
        }

        let appID = JSONValue.object([
            "type": .string("string"), "description": .string("Bundle or package identifier"),
        ])
        let number = JSONValue.object(["type": .string("number")])
        let device = JSONValue.object([
            "type": .string("string"),
            "description": .string("Short name such as duo, when only one device matches, or a stable device ID"),
        ])
        let savedAction = JSONValue.object([
            "type": .string("string"), "description": .string("Saved action ID, or the name of the app it opens"),
        ])
        return [
            MCPTool(
                name: "list_devices",
                description:
                    "List every known device with its short name, readiness, battery level when known, and anything it is asking a person",
                properties: [:],
                required: []),
            MCPTool(
                name: "setup_checklist",
                description:
                    "Check what a device needs next, one step at a time. Opening apps, links and screenshots is reported separately from full control. Adds the device to Fleet once everything else is ready",
                properties: ["device": device], required: ["device"]),
            MCPTool(
                name: "list_apps",
                description: "List the apps that can be opened on a device, own builds first",
                properties: ["device": device, "search": .object(["type": .string("string")])], required: ["device"]),
            MCPTool(
                name: "list_actions", description: "List saved one-click actions, for one device or all of them",
                properties: ["device": device], required: []),
            MCPTool(
                name: "add_action", description: "Save a one-click action that opens an app on a device",
                properties: ["device": device, "app_id": appID, "name": .object(["type": .string("string")])],
                required: ["device", "app_id"]),
            MCPTool(
                name: "remove_action", description: "Remove a saved one-click action",
                properties: ["action": savedAction, "device": device], required: ["action"]),
            MCPTool(
                name: "run_action", description: "Run a saved one-click action. Returns a job",
                properties: ["action": savedAction, "device": device, "owner": owner, "session": session],
                required: ["action", "owner"]),
            MCPTool(
                name: "wait_for_job",
                description:
                    "Wait until a job finishes. Returns early if a device keeps asking a person for something, and says what. A timeout leaves the job running, so call it again",
                properties: [
                    "job_id": .object(["type": .string("string"), "format": .string("uuid")]),
                    "timeout_seconds": .object([
                        "type": .string("number"), "minimum": .integer(1), "maximum": .integer(600),
                        "default": .integer(45),
                    ]),
                ], required: ["job_id"]),
            MCPTool(
                name: "acquire",
                description: "Acquire an exclusive device lease",
                properties: actionBase.filter { $0.key != "session" && $0.key != "leases" }.merging([
                    "ttl_seconds": .object([
                        "type": .string("number"), "minimum": .integer(1), "default": .integer(120),
                    ])
                ]) { _, new in new },
                required: ["target", "owner"]
            ),
            MCPTool(
                name: "heartbeat",
                description: "Extend an active lease",
                properties: [
                    "session": session,
                    "owner": owner,
                    "ttl_seconds": .object([
                        "type": .string("number"), "minimum": .integer(1), "default": .integer(120),
                    ]),
                ],
                required: ["session", "owner"]
            ),
            MCPTool(
                name: "release",
                description: "Release an active lease",
                properties: ["session": session, "owner": owner],
                required: ["session", "owner"]
            ),
            MCPTool(
                name: "rename_device",
                description: "Set a local Fleet display name for one device without changing its system name",
                properties: [
                    "device_id": .object(["type": .string("string")]), "name": .object(["type": .string("string")]),
                ], required: ["device_id", "name"]),
            MCPTool(
                name: "reset_device_name",
                description: "Remove the local display name and restore the discovered device name",
                properties: ["device_id": .object(["type": .string("string")])], required: ["device_id"]),
            action(
                "set_volume", "Set Android media volume to a percentage of its actual OS range and verify readback",
                properties: [
                    "percent": .object(["type": .string("number"), "minimum": .integer(0), "maximum": .integer(100)])
                ],
                required: ["percent"]),
            action(
                "set_brightness",
                "Set supported Android manual brightness to 0–100 percent and verify readback; adaptive brightness and Apple devices are unsupported",
                properties: [
                    "percent": .object(["type": .string("number"), "minimum": .integer(0), "maximum": .integer(100)])
                ],
                required: ["percent"]),
            action(
                "adjust_volume",
                "Press volume up or down on supported devices; Apple requires automation and reports button dispatch, Android verifies media-volume readback",
                properties: [
                    "direction": .object([
                        "type": .string("string"), "enum": .array([.string("increase"), .string("decrease")]),
                    ])
                ], required: ["direction"]),
            action(
                "adjust_brightness",
                "Adjust supported Android manual brightness with readback; adaptive brightness and Apple devices are unsupported",
                properties: [
                    "direction": .object([
                        "type": .string("string"), "enum": .array([.string("increase"), .string("decrease")]),
                    ])
                ], required: ["direction"]),
            action("read_preferences", "Read actual per-device appearance and system text-size settings"),
            action(
                "set_appearance", "Set appearance and verify actual device readback",
                properties: [
                    "style": .object(["type": .string("string"), "enum": .array([.string("light"), .string("dark")])])
                ], required: ["style"]),
            action(
                "adjust_text_size",
                "Increase or decrease each Android device's system font scale by 0.1; physical Apple devices are unsupported",
                properties: [
                    "direction": .object([
                        "type": .string("string"), "enum": .array([.string("smaller"), .string("larger")]),
                    ])
                ], required: ["direction"]),
            action(
                "set_text_scale", "Set or restore an Android system font scale with readback",
                properties: [
                    "scale": .object(["type": .string("number"), "minimum": .number(0.5), "maximum": .number(2)])
                ], required: ["scale"]),
            action(
                "set_android_night_mode", "Restore Android appearance policy, including automatic or custom scheduling",
                properties: [
                    "mode": .object([
                        "type": .string("string"),
                        "enum": .array(AndroidNightMode.allCases.map { .string($0.rawValue) }),
                    ])
                ], required: ["mode"]),
            action(
                "open_url",
                "Open an HTTP(S) URL or web host on one device or a device group",
                properties: [
                    "url": .object([
                        "type": .string("string"),
                        "description": .string("HTTP(S) URL or web host; bare hosts default to HTTPS"),
                    ])
                ],
                required: ["url"]
            ),
            action(
                "install",
                "Install a signed Apple device app or Android APK",
                properties: ["path": .object(["type": .string("string")]), "app_id": appID],
                required: ["path", "app_id"]
            ),
            action("launch", "Launch an installed app", properties: ["app_id": appID], required: ["app_id"]),
            action("inspect", "Inspect the current accessibility UI hierarchy"),
            action(
                "screenshot",
                "Capture the current device screen",
                properties: ["output": .object(["type": .string("string")])]
            ),
            action("tap", "Tap screen coordinates", properties: ["x": number, "y": number], required: ["x", "y"]),
            action(
                "type",
                "Type text into the focused element",
                properties: ["text": .object(["type": .string("string")])],
                required: ["text"]
            ),
            action(
                "scroll",
                "Scroll the current screen. The direction is the way the finger moves, so up shows what is further down.",
                properties: [
                    "direction": .object([
                        "type": .string("string"),
                        "enum": .array(ScrollDirection.allCases.map { .string($0.rawValue) }),
                    ]),
                    "amount": .object([
                        "type": .string("number"), "exclusiveMinimum": .integer(0), "default": .number(0.5),
                    ]),
                ],
                required: ["direction"]
            ),
            action("lock", "Lock a device when its adapter supports it"),
            action("unlock", "Wake or unlock a device without bypassing a secure passcode"),
            action("restart", "Restart a device when its adapter supports it"),
            action("shutdown", "Shut down a device when its adapter supports it"),
            MCPTool(
                name: "job_status",
                description: "Read per-device progress and results for a job",
                properties: ["job_id": .object(["type": .string("string"), "format": .string("uuid")])],
                required: ["job_id"]
            ),
            MCPTool(
                name: "cancel_job",
                description: "Cancel pending work in a job while preserving completed results",
                properties: ["job_id": .object(["type": .string("string"), "format": .string("uuid")])],
                required: ["job_id"]
            ),
        ]
    }()
}
