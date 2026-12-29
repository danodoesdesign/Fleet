import DeviceFleetCore
import Foundation

public struct CLIInvocation: Sendable, Equatable {
    public var command: AgentCommand
    public var jsonOutput: Bool
    public var socketPath: String?

    public init(command: AgentCommand, jsonOutput: Bool, socketPath: String?) {
        self.command = command
        self.jsonOutput = jsonOutput
        self.socketPath = socketPath
    }
}

public enum CLIParseError: Error, Sendable, Equatable, CustomStringConvertible {
    case helpRequested
    case message(String)

    public var description: String {
        switch self {
        case .helpRequested: return CLIParser.help
        case .message(let message): return message
        }
    }
}

public enum CLIParser {
    public static let help = """
        Usage: DeviceFleetCLI [--json] [--socket PATH] <command> [options]

        Commands:
          list
          checklist    --device DEVICE                       What the device needs next. Adds it once it's ready
          apps         --device DEVICE [--search TEXT]       Apps that can be opened on it
          actions      [--device DEVICE]                     Saved one-click actions
          add-action   --device DEVICE --app-id ID [--name NAME]
          remove-action --action NAME|UUID [--device DEVICE]
          run-action   --action NAME|UUID [--device DEVICE] --owner OWNER [--session UUID]
          wait         --job ID [--timeout SECONDS]          Until the job ends or a device asks for something
          rename       --device ID --name NAME
          reset-name   --device ID
          set-volume   --target ID|GROUP --owner OWNER --percent NUMBER
          set-brightness --target ID|GROUP --owner OWNER --percent NUMBER
          adjust-volume --target ID|GROUP --owner OWNER --direction increase|decrease
          adjust-brightness --target ID|GROUP --owner OWNER --direction increase|decrease
          acquire      --target ID|GROUP --owner OWNER [--ttl SECONDS]
          heartbeat    --session SESSION --owner OWNER [--ttl SECONDS]
          release      --session SESSION --owner OWNER
          read-preferences --target ID|GROUP --owner OWNER
          set-appearance --target ID|GROUP --owner OWNER --style light|dark
          adjust-text-size --target ID|GROUP --owner OWNER --direction smaller|larger
          set-text-scale --target ID|GROUP --owner OWNER --scale NUMBER
          set-android-night-mode --target ID|GROUP --owner OWNER --mode auto|no|yes|custom|custom_schedule|custom_bedtime
          open-url     --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...] --url URL
          install      --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...] --path PATH --app-id ID
          launch       --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...] --app-id ID
          inspect      --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...]
          screenshot   --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...] [--output PATH]
          tap          --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...] --x NUMBER --y NUMBER
          type         --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...] --text TEXT
          scroll       --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...] --direction DIRECTION [--amount NUMBER]
          lock         --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...]
          unlock       --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...]
          restart      --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...]
          shutdown     --target ID|GROUP --owner OWNER [--session UUID | --leases ID=UUID,...]
          job-status   --job ID
          cancel       --job ID

        DEVICE and ID accept a short name such as "duo" when only one device matches, or a stable ID.
        Groups: all-devices, all-phones, all-apple, all-android
        Directions: up, down, left, right (the way the finger moves, so up shows what is further down)
        """

    public static func parse(arguments originalArguments: [String]) throws -> CLIInvocation {
        var arguments = originalArguments
        if arguments.isEmpty || arguments.contains("--help") || arguments.contains("-h") {
            throw CLIParseError.helpRequested
        }

        var jsonOutput = false
        var socketPath: String?
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--json":
                jsonOutput = true
                arguments.remove(at: index)
            case "--socket":
                guard index + 1 < arguments.count else { throw CLIParseError.message("--socket requires a path") }
                socketPath = arguments[index + 1]
                arguments.removeSubrange(index...(index + 1))
            default:
                index += 1
            }
        }

        guard let commandName = arguments.first else { throw CLIParseError.message("A command is required") }
        let options = try parseOptions(Array(arguments.dropFirst()))
        let command = try makeCommand(named: commandName, options: options)
        return CLIInvocation(command: command, jsonOutput: jsonOutput, socketPath: socketPath)
    }

    private static func parseOptions(_ arguments: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let name = arguments[index]
            guard name.hasPrefix("--") else { throw CLIParseError.message("Unexpected argument: \(name)") }
            guard index + 1 < arguments.count else { throw CLIParseError.message("\(name) requires a value") }
            guard result[name] == nil else { throw CLIParseError.message("\(name) was provided more than once") }
            result[name] = arguments[index + 1]
            index += 2
        }
        return result
    }

    private static func makeCommand(named name: String, options: [String: String]) throws -> AgentCommand {
        switch name {
        case "list":
            try rejectUnknown(options, allowed: [])
            return .list
        case "rename":
            try rejectUnknown(options, allowed: ["--device", "--name"])
            return .rename(deviceID: try required("--device", in: options), name: try required("--name", in: options))
        case "reset-name":
            try rejectUnknown(options, allowed: ["--device"])
            return .resetName(deviceID: try required("--device", in: options))
        case "acquire":
            try rejectUnknown(options, allowed: ["--target", "--owner", "--ttl"])
            return .acquire(
                target: try required("--target", in: options),
                owner: try required("--owner", in: options),
                ttlSeconds: try positiveNumber("--ttl", in: options, default: 120)
            )
        case "heartbeat":
            try rejectUnknown(options, allowed: ["--session", "--owner", "--ttl"])
            return .heartbeat(
                sessionID: try uuid("--session", in: options),
                owner: try required("--owner", in: options),
                ttlSeconds: try positiveNumber("--ttl", in: options, default: 120)
            )
        case "release":
            try rejectUnknown(options, allowed: ["--session", "--owner"])
            return .release(
                sessionID: try uuid("--session", in: options),
                owner: try required("--owner", in: options)
            )
        case "job-status":
            try rejectUnknown(options, allowed: ["--job"])
            return .jobStatus(jobID: try uuid("--job", in: options))
        case "wait":
            try rejectUnknown(options, allowed: ["--job", "--timeout"])
            return .waitForJob(
                jobID: try uuid("--job", in: options),
                timeoutSeconds: try positiveNumber("--timeout", in: options, default: 600))
        case "checklist":
            try rejectUnknown(options, allowed: ["--device"])
            return .checklist(device: try required("--device", in: options))
        case "apps":
            try rejectUnknown(options, allowed: ["--device", "--search"])
            return .apps(device: try required("--device", in: options), search: options["--search"])
        case "actions":
            try rejectUnknown(options, allowed: ["--device"])
            return .actions(device: options["--device"])
        case "add-action":
            try rejectUnknown(options, allowed: ["--device", "--app-id", "--name"])
            return .addAction(
                device: try required("--device", in: options), applicationID: try required("--app-id", in: options),
                name: options["--name"])
        case "remove-action":
            try rejectUnknown(options, allowed: ["--action", "--device"])
            return .removeAction(action: try required("--action", in: options), device: options["--device"])
        case "run-action":
            try rejectUnknown(options, allowed: ["--action", "--device", "--owner", "--session"])
            return .runAction(
                action: try required("--action", in: options), device: options["--device"],
                owner: try required("--owner", in: options), sessionID: try optionalUUID("--session", in: options))
        case "cancel":
            try rejectUnknown(options, allowed: ["--job"])
            return .cancel(jobID: try uuid("--job", in: options))
        default:
            return .action(try makeAction(named: name, options: options))
        }
    }

    private static func makeAction(named name: String, options: [String: String]) throws -> AgentActionRequest {
        var allowed = Set(["--target", "--owner", "--session", "--leases"])
        let action: AgentAction
        switch name {
        case "read-preferences": action = .readPreferences
        case "set-volume", "set-brightness":
            allowed.insert("--percent")
            let percent = try number("--percent", in: options)
            guard percent.isFinite, (0...100).contains(percent) else {
                throw CLIParseError.message("--percent must be between 0 and 100")
            }
            action = name == "set-volume" ? .setVolume(percent: percent) : .setBrightness(percent: percent)
        case "adjust-volume", "adjust-brightness":
            allowed.insert("--direction")
            guard let direction = DeviceLevelAdjustment(rawValue: try required("--direction", in: options)) else {
                throw CLIParseError.message("--direction must be increase or decrease")
            }
            action = name == "adjust-volume" ? .adjustVolume(direction) : .adjustBrightness(direction)
        case "set-appearance":
            allowed.insert("--style")
            guard let style = DeviceAppearance(rawValue: try required("--style", in: options)) else {
                throw CLIParseError.message("--style must be light or dark")
            }
            action = .setAppearance(style)
        case "adjust-text-size":
            allowed.insert("--direction")
            guard let direction = TextSizeAdjustment(rawValue: try required("--direction", in: options)) else {
                throw CLIParseError.message("--direction must be smaller or larger")
            }
            action = .adjustTextSize(direction)
        case "set-text-scale":
            allowed.insert("--scale")
            let scale = try number("--scale", in: options)
            guard (0.5...2).contains(scale) else { throw CLIParseError.message("--scale must be between 0.5 and 2.0") }
            action = .setTextScale(scale)
        case "set-android-night-mode":
            allowed.insert("--mode")
            guard let mode = AndroidNightMode(rawValue: try required("--mode", in: options)) else {
                throw CLIParseError.message("--mode must be auto, no, yes, custom, custom_schedule, or custom_bedtime")
            }
            action = .setAndroidNightMode(mode)
        case "open-url":
            allowed.insert("--url")
            let rawURL = trimmedAgentURLInput(try required("--url", in: options))
            guard !rawURL.isEmpty else { throw CLIParseError.message("--url is required") }
            action = .openURL(rawURL)
        case "install":
            allowed.formUnion(["--path", "--app-id"])
            action = .install(
                path: try required("--path", in: options), applicationID: try required("--app-id", in: options))
        case "launch":
            allowed.insert("--app-id")
            action = .launch(applicationID: try required("--app-id", in: options))
        case "inspect":
            action = .inspect
        case "screenshot":
            allowed.insert("--output")
            action = .screenshot(outputPath: options["--output"])
        case "tap":
            allowed.formUnion(["--x", "--y"])
            action = .tap(x: try number("--x", in: options), y: try number("--y", in: options))
        case "type":
            allowed.insert("--text")
            action = .type(try required("--text", in: options, allowEmpty: true))
        case "scroll":
            allowed.formUnion(["--direction", "--amount"])
            let rawDirection = try required("--direction", in: options)
            guard let direction = ScrollDirection(rawValue: rawDirection) else {
                throw CLIParseError.message("--direction must be up, down, left, or right")
            }
            action = .scroll(direction: direction, amount: try positiveNumber("--amount", in: options, default: 0.5))
        case "lock": action = .lock
        case "unlock": action = .unlock
        case "restart": action = .restart
        case "shutdown": action = .shutdown
        default: throw CLIParseError.message("Unknown command: \(name)")
        }

        try rejectUnknown(options, allowed: allowed)
        let sessionID = try optionalUUID("--session", in: options)
        let leaseSessionIDs = try leaseMap(options["--leases"])
        guard sessionID == nil || leaseSessionIDs.isEmpty else {
            throw CLIParseError.message("Use either --session or --leases, not both")
        }
        return AgentActionRequest(
            target: try required("--target", in: options),
            owner: try required("--owner", in: options),
            sessionID: sessionID,
            leaseSessionIDs: leaseSessionIDs,
            action: action
        )
    }

    private static func required(_ key: String, in options: [String: String], allowEmpty: Bool = false) throws -> String
    {
        guard let value = options[key], allowEmpty || !value.isEmpty else {
            throw CLIParseError.message("\(key) is required")
        }
        return value
    }

    private static func number(_ key: String, in options: [String: String]) throws -> Double {
        let rawValue = try required(key, in: options)
        guard let value = Double(rawValue), value.isFinite else {
            throw CLIParseError.message("\(key) must be a number")
        }
        return value
    }

    private static func positiveNumber(
        _ key: String, in options: [String: String], default defaultValue: Double
    ) throws -> Double {
        guard options[key] != nil else { return defaultValue }
        let value = try number(key, in: options)
        guard value > 0 else { throw CLIParseError.message("\(key) must be greater than zero") }
        return value
    }

    private static func uuid(_ key: String, in options: [String: String]) throws -> UUID {
        let rawValue = try required(key, in: options)
        guard let value = UUID(uuidString: rawValue) else { throw CLIParseError.message("\(key) must be a UUID") }
        return value
    }

    private static func optionalUUID(_ key: String, in options: [String: String]) throws -> UUID? {
        guard options[key] != nil else { return nil }
        return try uuid(key, in: options)
    }

    private static func leaseMap(_ rawValue: String?) throws -> [String: UUID] {
        guard let rawValue else { return [:] }
        guard !rawValue.isEmpty else {
            throw CLIParseError.message("--leases requires at least one DEVICE_ID=UUID mapping")
        }
        var result: [String: UUID] = [:]
        for rawEntry in rawValue.split(separator: ",", omittingEmptySubsequences: false) {
            let parts = rawEntry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                throw CLIParseError.message("Each --leases entry must use DEVICE_ID=UUID")
            }
            let deviceID = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let rawSession = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !deviceID.isEmpty, let sessionID = UUID(uuidString: rawSession) else {
                throw CLIParseError.message("Each --leases entry must contain a device ID and valid UUID")
            }
            guard result[deviceID] == nil else {
                throw CLIParseError.message("--leases maps \(deviceID) more than once")
            }
            result[deviceID] = sessionID
        }
        return result
    }

    private static func rejectUnknown(_ options: [String: String], allowed: Set<String>) throws {
        if let unknown = options.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw CLIParseError.message("Unknown option: \(unknown)")
        }
    }
}

public struct CLIRunResult: Sendable, Equatable {
    public var exitCode: Int32
    public var standardOutput: String
    public var standardError: String
}

public enum CLIApplication {
    public static func run(arguments: [String], executor: any AgentCommandExecuting) async -> CLIRunResult {
        do {
            let invocation = try CLIParser.parse(arguments: arguments)
            let result = await executor.execute(invocation.command)
            if invocation.jsonOutput {
                return CLIRunResult(
                    exitCode: result.isError ? 1 : 0,
                    standardOutput: jsonOutput(for: result),
                    standardError: ""
                )
            }
            return CLIRunResult(
                exitCode: result.isError ? 1 : 0,
                standardOutput: result.isError ? "" : result.summary + "\n",
                standardError: result.isError ? result.summary + "\n" : ""
            )
        } catch CLIParseError.helpRequested {
            return CLIRunResult(exitCode: 0, standardOutput: CLIParser.help + "\n", standardError: "")
        } catch {
            return CLIRunResult(
                exitCode: 2, standardOutput: "", standardError: "Error: \(error)\n\n\(CLIParser.help)\n")
        }
    }

    private static func jsonOutput(for result: AgentCommandResult) -> String {
        let value: JSONValue = .object([
            "ok": .bool(!result.isError),
            "summary": .string(result.summary),
            "result": result.payload,
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let output = String(data: data, encoding: .utf8) else {
            return
                "{\"ok\":false,\"result\":{\"error\":{\"code\":\"encoding_error\",\"message\":\"Could not encode result\"}}}\n"
        }
        return output + "\n"
    }
}
