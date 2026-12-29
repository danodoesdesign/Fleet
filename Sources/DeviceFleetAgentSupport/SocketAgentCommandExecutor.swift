import DeviceFleetCore
import Foundation

public struct SocketAgentCommandExecutor: AgentCommandExecuting {
    public let client: FleetSocketClient
    let pollInterval: Duration
    /// A prompt often clears by itself or gets answered quickly. Only one that
    /// stays this long ends a wait.
    let promptPatience: Duration

    public init(socketPath: String? = nil) {
        let path = socketPath.map { URL(fileURLWithPath: $0).standardizedFileURL } ?? FleetSocketPath.defaultURL()
        self.init(client: FleetSocketClient(path: path))
    }

    public init(
        client: FleetSocketClient, pollInterval: Duration = .milliseconds(500), promptPatience: Duration = .seconds(10)
    ) {
        self.client = client
        self.pollInterval = pollInterval
        self.promptPatience = promptPatience
    }

    public func execute(_ command: AgentCommand) async -> AgentCommandResult {
        do {
            if case let .acquire(target, owner, ttl) = command {
                return try await acquire(target: try await parseTarget(target), owner: owner, ttl: ttl)
            }
            if case .action(let action) = command {
                return try await execute(action)
            }
            if case let .waitForJob(jobID, timeout) = command {
                return try await waitForJob(jobID, timeout: .seconds(timeout))
            }
            let request = try await wireRequest(for: command)
            let result = responseResult(try await client.send(request))
            if case let .apps(_, search?) = command { return Self.filterApps(result, search: search) }
            return result
        } catch let error as AgentMappingError {
            return .failure(code: error.code, message: error.message)
        } catch let error as DeviceFleetError {
            return .failure(code: "invalid_request", message: error.localizedDescription)
        } catch {
            return .failure(
                code: "coordinator_unavailable",
                message:
                    "Could not reach Fleet at \(client.path.path): \(error.localizedDescription). Open the Fleet app and try again."
            )
        }
    }

    private func waitForJob(_ id: UUID, timeout: Duration) async throws -> AgentCommandResult {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var promptSince: ContinuousClock.Instant?
        while true {
            let response = try await client.send(.jobStatus(id))
            guard case let .job(job) = response else { return responseResult(response) }
            var result = responseResult(response)
            if job.isFinished {
                if job.results.contains(where: { $0.status != .succeeded }) || job.status != .completed {
                    result.isError = true
                    result.errorCode = "job_failed"
                }
                return result
            }
            if job.results.contains(where: { $0.waitingOn != nil }) {
                let since = promptSince ?? clock.now
                promptSince = since
                if clock.now - since >= promptPatience {
                    result.isError = true
                    result.errorCode = "waiting_on_device"
                    return result
                }
            } else {
                promptSince = nil
            }
            if clock.now >= deadline {
                result.isError = true
                result.errorCode = "still_running"
                result.summary += "\nStill going. It has not been cancelled; wait again to keep watching it."
                return result
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    private func knownDevices() async throws -> [FleetDevice] {
        switch try await client.send(.listDevices) {
        case .devices(let devices): return devices
        case .error(let error): throw AgentMappingError(code: error.code, message: error.message)
        default:
            throw AgentMappingError(
                code: "unexpected_response",
                message: "The coordinator returned an unexpected response while listing devices")
        }
    }

    /// Accepts a stable ID, or any name that only one device has.
    private func deviceID(_ value: String) async throws -> DeviceID {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isStableID(trimmed) { return DeviceID(rawValue: trimmed) }
        return try Self.resolve(trimmed, in: try await knownDevices())
    }

    private static func isStableID(_ value: String) -> Bool {
        value.hasPrefix("apple:") || value.hasPrefix("android:")
    }

    private static func resolve(_ value: String, in devices: [FleetDevice]) throws -> DeviceID {
        do {
            return try DeviceNameResolver.resolve(value, in: devices)
        } catch {
            throw AgentMappingError(code: "unknown_device", message: error.localizedDescription)
        }
    }

    /// Accepts an action's ID, or the name of the app it opens.
    private func action(_ value: String, device: String?) async throws -> DeviceAction {
        let deviceID: DeviceID? = if let device { try await self.deviceID(device) } else { nil }
        guard case let .actions(actions) = try await client.send(.listActions(deviceID: deviceID)) else {
            throw AgentMappingError(code: "unexpected_response", message: "Fleet didn’t return its saved actions")
        }
        let matches = actions.filter {
            $0.id.uuidString.caseInsensitiveCompare(value) == .orderedSame
                || $0.appName.caseInsensitiveCompare(value) == .orderedSame
                || $0.title.caseInsensitiveCompare(value) == .orderedSame
        }
        if matches.count == 1 { return matches[0] }
        throw AgentMappingError(
            code: matches.isEmpty ? "unknown_action" : "ambiguous_action",
            message: matches.isEmpty
                ? "No saved action is called “\(value)”"
                : "More than one device has “\(value)”. Name the device as well.")
    }

    private static func filterApps(_ result: AgentCommandResult, search: String) -> AgentCommandResult {
        guard case .array(let apps) = result.payload.objectValue?["apps"] else { return result }
        let matches = apps.filter { app in
            ["name", "identifier"].contains {
                app.objectValue?[$0]?.stringValue?.localizedStandardContains(search) == true
            }
        }
        let names = matches.compactMap { app -> String? in
            guard let name = app.objectValue?["name"]?.stringValue,
                let identifier = app.objectValue?["identifier"]?.stringValue
            else { return nil }
            return "\(name) (\(identifier))"
        }
        return AgentCommandResult(
            payload: .object(["apps": .array(matches)]),
            summary: (["\(matches.count) of \(apps.count) apps match “\(search)”"] + names).joined(separator: "\n"))
    }

    private func wireRequest(for command: AgentCommand) async throws -> FleetWireRequest {
        switch command {
        case .list: return .listDevices
        case let .rename(deviceID, name):
            return .updateAlias(deviceID: try await self.deviceID(deviceID), alias: name)
        case let .resetName(deviceID):
            return .resetAlias(deviceID: try await self.deviceID(deviceID))
        case .acquire: throw AgentMappingError(code: "internal_error", message: "Acquire must use the lease path")
        case .heartbeat(let sessionID, let owner, let ttl):
            return .heartbeat(sessionID: sessionID, owner: owner, ttl: ttl)
        case .release(let sessionID, let owner):
            return .release(sessionID: sessionID, owner: owner)
        case .jobStatus(let jobID): return .jobStatus(jobID)
        case .cancel(let jobID): return .cancelJob(jobID)
        case let .checklist(device): return .setupChecklist(deviceID: try await deviceID(device))
        case let .apps(device, _): return .installedApps(deviceID: try await deviceID(device), readingNames: true)
        case let .actions(device):
            let id: DeviceID? = if let device { try await deviceID(device) } else { nil }
            return .listActions(deviceID: id)
        case let .addAction(device, applicationID, name):
            let id = try await deviceID(device)
            if let name { return .addAction(deviceID: id, appIdentifier: applicationID, appName: name) }
            guard case let .apps(apps) = try await client.send(.installedApps(deviceID: id, readingNames: true)),
                let app = apps.first(where: { $0.identifier == applicationID })
            else {
                throw AgentMappingError(
                    code: "unknown_app",
                    message: "\(applicationID) isn’t in that device’s app list. Check the identifier, or give a name.")
            }
            return .addAction(deviceID: id, appIdentifier: applicationID, appName: app.name)
        case let .removeAction(value, device): return .removeAction(try await action(value, device: device).id)
        case let .runAction(value, device, owner, sessionID):
            let action = try await action(value, device: device)
            return .runAction(
                id: action.id, owner: owner,
                leases: sessionID.map { [LeaseReference(deviceID: action.deviceID, sessionID: $0)] } ?? [])
        case .waitForJob: throw AgentMappingError(code: "internal_error", message: "Waiting polls the job itself")
        case .action:
            throw AgentMappingError(code: "internal_error", message: "Actions must use the job submission path")
        }
    }

    private func execute(_ request: AgentActionRequest) async throws -> AgentCommandResult {
        let target = try await parseTarget(request.target)
        let prepared = try await targetAndLeaseReferences(for: request, target: target)
        let jobRequest = FleetJobRequest(
            target: prepared.target,
            command: try deviceCommand(request.action),
            owner: request.owner,
            leases: prepared.leases
        )
        return responseResult(try await client.send(.submitJob(jobRequest)))
    }

    private func targetAndLeaseReferences(
        for request: AgentActionRequest,
        target: FleetTarget
    ) async throws -> (target: FleetTarget, leases: [LeaseReference]) {
        guard request.sessionID == nil || request.leaseSessionIDs.isEmpty else {
            throw AgentMappingError(code: "ambiguous_lease_mapping", message: "Use either session or leases, not both")
        }
        if let sessionID = request.sessionID {
            guard case .devices(let ids) = target, ids.count == 1, let deviceID = ids.first else {
                throw AgentMappingError(
                    code: "session_target_mismatch",
                    message:
                        "A session can be used only with its single device ID. Use a complete lease map for multiple devices, or omit leases for one-shot jobs."
                )
            }
            return (target, [LeaseReference(deviceID: deviceID, sessionID: sessionID)])
        }
        guard !request.leaseSessionIDs.isEmpty else { return (target, []) }

        var normalized: [DeviceID: UUID] = [:]
        let needsNames = request.leaseSessionIDs.keys.contains { !Self.isStableID($0) && !$0.isEmpty }
        let devices = needsNames ? try await knownDevices() : []
        for (rawDeviceID, sessionID) in request.leaseSessionIDs {
            let name = rawDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                throw AgentMappingError(
                    code: "invalid_lease_mapping", message: "Lease maps cannot contain an empty device ID")
            }
            let deviceID = Self.isStableID(name) ? DeviceID(rawValue: name) : try Self.resolve(name, in: devices)
            guard normalized[deviceID] == nil else {
                throw AgentMappingError(
                    code: "duplicate_lease_mapping",
                    message: "Lease map contains more than one session for \(deviceID.rawValue)")
            }
            normalized[deviceID] = sessionID
        }

        let targetIDs = try await resolvedDeviceIDs(for: target)
        let targetSet = Set(targetIDs)
        let mappedSet = Set(normalized.keys)
        let missing = targetSet.subtracting(mappedSet).sorted()
        let outsideTarget = mappedSet.subtracting(targetSet).sorted()
        guard missing.isEmpty, outsideTarget.isEmpty else {
            let missingMessage = missing.isEmpty ? nil : "missing \(missing.map(\.rawValue).joined(separator: ", "))"
            let outsideMessage =
                outsideTarget.isEmpty
                ? nil : "outside target \(outsideTarget.map(\.rawValue).joined(separator: ", "))"
            let code: String
            if missing.isEmpty {
                code = "lease_mapping_outside_target"
            } else if outsideTarget.isEmpty {
                code = "missing_lease_mapping"
            } else {
                code = "lease_mapping_mismatch"
            }
            throw AgentMappingError(
                code: code,
                message:
                    "Lease map does not match the resolved target: \([missingMessage, outsideMessage].compactMap { $0 }.joined(separator: "; "))"
            )
        }
        let leases = targetIDs.compactMap { deviceID in
            normalized[deviceID].map { LeaseReference(deviceID: deviceID, sessionID: $0) }
        }
        return (.devices(targetIDs), leases)
    }

    private func acquire(target: FleetTarget, owner: String, ttl: Double) async throws -> AgentCommandResult {
        let deviceIDs = try await resolvedDeviceIDs(for: target)
        guard !deviceIDs.isEmpty else {
            return .failure(code: "no_target_devices", message: "No enrolled devices match that target")
        }

        var leases: [DeviceLease] = []
        var errors: [[String: JSONValue]] = []
        for deviceID in deviceIDs {
            let response: FleetWireResponse
            do {
                response = try await client.send(.acquire(deviceID: deviceID, owner: owner, ttl: ttl))
            } catch {
                errors.append([
                    "device_id": .string(deviceID.rawValue),
                    "code": .string("coordinator_unavailable"),
                    "message": .string(error.localizedDescription),
                ])
                continue
            }
            switch response {
            case .lease(let lease): leases.append(lease)
            case .error(let error):
                errors.append([
                    "device_id": .string(deviceID.rawValue),
                    "code": .string(error.code),
                    "message": .string(error.message),
                ])
            default:
                errors.append([
                    "device_id": .string(deviceID.rawValue),
                    "code": .string("unexpected_response"),
                    "message": .string("The coordinator returned an unexpected response"),
                ])
            }
        }

        let payload: JSONValue = .object([
            "leases": try JSONValue.encoded(leases),
            "errors": .array(errors.map(JSONValue.object)),
        ])
        let summary =
            errors.isEmpty
            ? "Reserved \(leases.count) device\(leases.count == 1 ? "" : "s")"
            : "Reserved \(leases.count) device\(leases.count == 1 ? "" : "s"); \(errors.count) could not be reserved. Successful reservations remain active until released or their TTL expires."
        return AgentCommandResult(
            payload: payload, summary: summary, isError: !errors.isEmpty,
            errorCode: errors.isEmpty ? nil : "partial_lease_conflict")
    }

    private func resolvedDeviceIDs(for target: FleetTarget) async throws -> [DeviceID] {
        switch target {
        case .devices(let ids):
            return ids
        case .group(let group):
            switch try await client.send(.listDevices) {
            case .devices(let devices):
                return devices.filter { device in
                    guard device.isEnrolled else { return false }
                    switch group {
                    case .allPhones: return device.formFactor == .phone
                    case .allAppleDevices: return device.platform == .apple
                    case .allAndroidDevices: return device.platform == .android
                    case .allDevices: return true
                    }
                }.map(\.id).sorted()
            case .error(let error):
                throw AgentMappingError(code: error.code, message: error.message)
            default:
                throw AgentMappingError(
                    code: "unexpected_response",
                    message: "The coordinator returned an unexpected response while resolving the target")
            }
        }
    }

    private func parseTarget(_ rawValue: String) async throws -> FleetTarget {
        switch rawValue.lowercased() {
        case "all", "all-devices": return .group(.allDevices)
        case "all-phones": return .group(.allPhones)
        case "all-apple": return .group(.allAppleDevices)
        case "all-android": return .group(.allAndroidDevices)
        default:
            let values = rawValue.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !values.isEmpty else {
                throw AgentMappingError(code: "invalid_target", message: "A device name, ID or group is required")
            }
            let devices = values.allSatisfy(Self.isStableID) ? [] : try await knownDevices()
            let ids = try values.map {
                Self.isStableID($0) ? DeviceID(rawValue: $0) : try Self.resolve($0, in: devices)
            }
            return .devices(Array(Set(ids)).sorted())
        }
    }

    private func deviceCommand(_ action: AgentAction) throws -> DeviceCommand {
        switch action {
        case .openURL(let value):
            return .openURL(value)
        case .install(let path, let applicationID):
            let expandedPath = NSString(string: path).expandingTildeInPath
            let platform: DevicePlatform
            switch URL(fileURLWithPath: expandedPath).pathExtension.lowercased() {
            case "app": platform = .apple
            case "apk": platform = .android
            default:
                throw AgentMappingError(
                    code: "invalid_artifact", message: "Install requires an Apple device .app or Android .apk artifact")
            }
            return .installApp(
                AppArtifact(platform: platform, path: expandedPath, applicationIdentifier: applicationID))
        case .launch(let applicationID): return .launchApp(applicationIdentifier: applicationID)
        case .inspect: return .inspectUI
        case .screenshot(let outputPath):
            let path =
                outputPath.map { value in
                    let expanded = NSString(string: value).expandingTildeInPath
                    return value.hasSuffix("/") && !expanded.hasSuffix("/") ? expanded + "/" : expanded
                }
                ?? FileManager.default.temporaryDirectory.appendingPathComponent(
                    "device-fleet-\(UUID().uuidString).png"
                ).path
            return .screenshot(destinationPath: path)
        case .tap(let x, let y): return .tap(ScreenPoint(x: x, y: y))
        case .type(let text): return .typeText(text)
        case .scroll(let direction, let amount):
            guard let coreDirection = DeviceFleetCore.ScrollDirection(rawValue: direction.rawValue) else {
                throw AgentMappingError(code: "invalid_direction", message: "Unknown scroll direction")
            }
            return .scroll(direction: coreDirection, distance: amount)
        case .lock: return .lock
        case .unlock: return .unlock
        case .restart: return .restart
        case .readPreferences: return .readPreferences
        case .setVolume(let percent): return .setVolume(percent: percent)
        case .setBrightness(let percent): return .setBrightness(percent: percent)
        case .adjustVolume(let direction): return .adjustVolume(direction)
        case .adjustBrightness(let direction): return .adjustBrightness(direction)
        case .setAppearance(let appearance): return .setAppearance(appearance)
        case .adjustTextSize(let direction): return .adjustTextSize(direction)
        case .setTextScale(let scale): return .setTextScale(scale)
        case .setAndroidNightMode(let mode): return .setAndroidNightMode(mode)
        case .shutdown: return .shutdown
        }
    }

    private func responseResult(_ response: FleetWireResponse) -> AgentCommandResult {
        do {
            switch response {
            case .devices(let devices):
                return AgentCommandResult(
                    payload: .object(["devices": try JSONValue.encoded(devices)]),
                    summary: deviceSummary(devices)
                )
            case .device(let device):
                return AgentCommandResult(
                    payload: .object(["device": try JSONValue.encoded(device)]), summary: "Updated \(device.name)")
            case .lease(let lease):
                return AgentCommandResult(
                    payload: .object(["lease": try JSONValue.encoded(lease)]),
                    summary: "Reserved \(lease.deviceID.rawValue) as \(lease.owner); session \(lease.id.uuidString)"
                )
            case .job(let job):
                let successes = job.results.filter { $0.status == .succeeded }.count
                let failures = job.results.filter { $0.status == .failed }.count
                let notes = job.results.compactMap { result -> String? in
                    if let prompt = result.waitingOn {
                        return "\(result.deviceID.rawValue) is waiting for someone: \(prompt.message)"
                    }
                    return result.status == .failed
                        ? result.errorMessage.map { "\(result.deviceID.rawValue): \($0)" } : nil
                }
                return AgentCommandResult(
                    payload: .object(["job": try JSONValue.encoded(job)]),
                    summary: ([
                        "Job \(job.id.uuidString): \(job.status.rawValue), \(successes) succeeded, \(failures) failed"
                    ]
                        + notes).joined(separator: "\n")
                )
            case .checklist(let checklist):
                let marks: [DeviceSetupChecklist.StepState: String] = [
                    .done: "done", .current: "NEXT", .later: "later",
                ]
                let steps = checklist.steps.map { step in
                    "[\(marks[step.state] ?? "")] \(step.title)" + (step.note.map { " — \($0)" } ?? "")
                }
                return AgentCommandResult(
                    payload: .object(["checklist": try JSONValue.encoded(checklist)]),
                    summary: ([checklist.title] + checklist.plainInstructions + steps
                        + [checklist.hint, checklist.issue?.detail.map { "The error was: \($0)" }].compactMap(\.self))
                        .joined(separator: "\n"))
            case .apps(let apps):
                return AgentCommandResult(
                    payload: .object(["apps": try JSONValue.encoded(apps)]),
                    summary: (["\(apps.count) app\(apps.count == 1 ? "" : "s")"]
                        + apps.map { "\($0.name) (\($0.identifier))\($0.isOwnBuild ? " — own build" : "")" })
                        .joined(separator: "\n"))
            case .actions(let actions):
                return AgentCommandResult(
                    payload: .object(["actions": try JSONValue.encoded(actions)]),
                    summary: actions.isEmpty
                        ? "No saved actions"
                        : actions.map { "\($0.title) — \($0.deviceID.rawValue) — \($0.id.uuidString)" }
                            .joined(separator: "\n"))
            case .action(let action):
                return AgentCommandResult(
                    payload: .object(["action": try JSONValue.encoded(action)]),
                    summary: "Saved “\(action.title)” as \(action.id.uuidString)")
            case .accepted:
                return AgentCommandResult(payload: .object(["accepted": .bool(true)]), summary: "Accepted")
            case .error(let error):
                return .failure(code: error.code, message: error.message)
            }
        } catch {
            return .failure(
                code: "encoding_error",
                message: "Could not encode the coordinator response: \(error.localizedDescription)")
        }
    }

    private func deviceSummary(_ devices: [FleetDevice]) -> String {
        guard !devices.isEmpty else { return "No devices are known. Open Fleet and refresh discovery." }
        let lines = devices.map { device in
            let connection = device.connections.map(\.rawValue).sorted().joined(separator: "+")
            let detail = device.statusDetail.map { " — \($0)" } ?? ""
            let battery = device.liveState?.batteryLevel.map { " — battery \($0)%" } ?? ""
            let prompt = device.liveState?.prompt.map { " — WAITING FOR SOMEONE: \($0.message)" } ?? ""
            return
                "\(device.readiness.rawValue.uppercased())  \(device.name) [\(DeviceNameResolver.shortName(for: device))] (\(device.id.rawValue)) — \(connection.isEmpty ? "offline" : connection) — \(device.shortStatus)\(battery)\(prompt)\(detail)"
        }
        return (["\(devices.count) device\(devices.count == 1 ? "" : "s")"] + lines).joined(separator: "\n")
    }
}

private extension FleetJob {
    var isFinished: Bool {
        switch status {
        case .completed, .failed, .cancelled: true
        case .queued, .running: false
        }
    }
}

private struct AgentMappingError: Error {
    var code: String
    var message: String
}
