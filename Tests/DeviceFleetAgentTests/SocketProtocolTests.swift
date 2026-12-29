import DeviceFleetAgentSupport
import DeviceFleetCore
import Foundation
import Testing

@Test func socketExecutorListsDevicesThroughCoreWireProtocol() async throws {
    let socketURL = shortSocketURL()
    let device = enrolledPhone(id: "apple:phone-1", platform: .apple, name: "iPhone 14 Pro")
    let recorder = WireRecorder { request in
        request == .listDevices
            ? .devices([device]) : .error(FleetWireError(code: "unexpected", message: "Unexpected request"))
    }
    let server = FleetSocketServer(path: socketURL)
    try server.start { request in await recorder.handle(request) }
    defer { server.stop() }

    let result = await SocketAgentCommandExecutor(socketPath: socketURL.path).execute(.list)

    #expect(!result.isError)
    guard case .array(let devices) = result.payload.objectValue?["devices"] else {
        Issue.record("Expected a devices array")
        return
    }
    #expect(devices.count == 1)
    #expect(result.summary.contains("iPhone 14 Pro"))
    #expect(await recorder.requests == [.listDevices])
}

@Test func cliAndMCPOpenURLUseCoordinatorCanonicalizationAndValidation() async throws {
    let valid = try await makeURLCoordinatorHarness()
    let executor = SocketAgentCommandExecutor(socketPath: valid.socketURL.path)

    let cliResult = await CLIApplication.run(
        arguments: [
            "--json", "open-url", "--target", valid.device.id.rawValue, "--owner", "codex", "--url",
            "  example.com/path  ",
        ],
        executor: executor
    )
    #expect(cliResult.exitCode == 0)
    let cliResponse = try decodedObject(cliResult.standardOutput)
    let cliJob = try decodedFleetJob(try #require(cliResponse["result"]?.objectValue?["job"]))
    #expect(cliJob.request.command == .openURL("https://example.com/path"))

    let mcp = MCPServer(executor: executor)
    let mcpResponse = try decodedObject(
        try #require(await mcp.process(line: mcpOpenURLLine(id: 30, url: " http://example.com:8080/a "))))
    let mcpJob = try decodedFleetJob(
        try #require(mcpResponse["result"]?.objectValue?["structuredContent"]?.objectValue?["job"]))
    #expect(mcpJob.request.command == .openURL("http://example.com:8080/a"))
    await stopURLCoordinatorHarness(valid)

    let invalid = try await makeURLCoordinatorHarness()
    let invalidExecutor = SocketAgentCommandExecutor(socketPath: invalid.socketURL.path)
    for input in ["https://", "mailto:person@example.com"] {
        let result = await CLIApplication.run(
            arguments: [
                "--json", "open-url", "--target", invalid.device.id.rawValue, "--owner", "codex", "--url", input,
            ],
            executor: invalidExecutor
        )
        #expect(result.exitCode == 1)
        let response = try decodedObject(result.standardOutput)
        #expect(
            response["result"]?.objectValue?["error"]?.objectValue?["code"]
                == .string("invalid_url"))
    }

    let invalidMCP = MCPServer(executor: invalidExecutor)
    for (id, input) in [(40, "https://"), (41, "myapp://open/example")] {
        let response = try decodedObject(
            try #require(await invalidMCP.process(line: mcpOpenURLLine(id: id, url: input))))
        let result = try #require(response["result"]?.objectValue)
        #expect(result["isError"] == .bool(true))
        #expect(
            result["structuredContent"]?.objectValue?["error"]?.objectValue?["code"]
                == .string("invalid_url"))
    }
    #expect(await invalid.adapter.commands.isEmpty)
    await stopURLCoordinatorHarness(invalid)
}

@Test func groupAcquireReportsEveryLeaseAndConflict() async throws {
    let socketURL = shortSocketURL()
    let apple = enrolledPhone(id: "apple:phone-1", platform: .apple, name: "iPhone")
    let android = enrolledPhone(id: "android:phone-2", platform: .android, name: "Pixel")
    let acquiredAt = Date(timeIntervalSince1970: 1_700_000_000)
    let recorder = WireRecorder { request in
        switch request {
        case .listDevices: return .devices([apple, android])
        case .acquire(let deviceID, let owner, let ttl) where deviceID == apple.id:
            return .lease(
                DeviceLease(
                    id: UUID(uuidString: "00000000-0000-4000-8000-000000000002")!,
                    deviceID: deviceID,
                    owner: owner,
                    acquiredAt: acquiredAt,
                    expiresAt: acquiredAt.addingTimeInterval(ttl)
                )
            )
        case .acquire(let deviceID, _, _) where deviceID == android.id:
            return .error(FleetWireError(code: "leaseConflict", message: "Pixel is reserved by another-agent"))
        default: return .error(FleetWireError(code: "unexpected", message: "Unexpected request"))
        }
    }
    let server = FleetSocketServer(path: socketURL)
    try server.start { request in await recorder.handle(request) }
    defer { server.stop() }

    let result = await SocketAgentCommandExecutor(socketPath: socketURL.path).execute(
        .acquire(target: "all-phones", owner: "codex", ttlSeconds: 45)
    )

    #expect(result.isError)
    #expect(result.errorCode == "partial_lease_conflict")
    guard case .array(let leases) = result.payload.objectValue?["leases"],
        case .array(let errors) = result.payload.objectValue?["errors"]
    else {
        Issue.record("Expected lease and error arrays")
        return
    }
    #expect(leases.count == 1)
    #expect(errors.count == 1)
    #expect(await recorder.requests.count == 3)
}

@Test func sessionCannotBeMisappliedToAGroupJob() async {
    let result = await SocketAgentCommandExecutor(socketPath: "/tmp/unused-device-fleet.sock").execute(
        .action(
            AgentActionRequest(
                target: "all-devices",
                owner: "codex",
                sessionID: UUID(),
                action: .openURL("https://example.com")
            )
        )
    )

    #expect(result.isError)
    #expect(result.errorCode == "session_target_mismatch")
}

@Test func groupActionReusesEveryMappedLease() async throws {
    let socketURL = shortSocketURL()
    let apple = enrolledPhone(id: "apple:phone-1", platform: .apple, name: "iPhone")
    let android = enrolledPhone(id: "android:phone-2", platform: .android, name: "Pixel")
    let appleSession = UUID()
    let androidSession = UUID()
    let recorder = WireRecorder { request in
        switch request {
        case .listDevices:
            return .devices([apple, android])
        case .submitJob(let jobRequest):
            return .job(FleetJob(request: jobRequest, results: []))
        default:
            return .error(FleetWireError(code: "unexpected", message: "Unexpected request"))
        }
    }
    let server = FleetSocketServer(path: socketURL)
    try server.start { request in await recorder.handle(request) }
    defer { server.stop() }

    let result = await SocketAgentCommandExecutor(socketPath: socketURL.path).execute(
        .action(
            AgentActionRequest(
                target: "all-phones",
                owner: "codex",
                leaseSessionIDs: [apple.id.rawValue: appleSession, android.id.rawValue: androidSession],
                action: .inspect
            )
        )
    )

    #expect(!result.isError)
    let requests = await recorder.requests
    #expect(requests.count == 2)
    guard case .submitJob(let jobRequest) = requests.last else {
        Issue.record("Expected a submitted job")
        return
    }
    #expect(jobRequest.target == .devices([apple.id, android.id].sorted()))
    let sessionsByDevice = Dictionary(uniqueKeysWithValues: jobRequest.leases.map { ($0.deviceID, $0.sessionID) })
    #expect(sessionsByDevice == [apple.id: appleSession, android.id: androidSession])
}

@Test func groupActionRejectsMissingLeaseMappingBeforeSubmission() async throws {
    let socketURL = shortSocketURL()
    let apple = enrolledPhone(id: "apple:phone-1", platform: .apple, name: "iPhone")
    let android = enrolledPhone(id: "android:phone-2", platform: .android, name: "Pixel")
    let recorder = WireRecorder { request in
        request == .listDevices
            ? .devices([apple, android]) : .error(FleetWireError(code: "unexpected", message: "Unexpected request"))
    }
    let server = FleetSocketServer(path: socketURL)
    try server.start { request in await recorder.handle(request) }
    defer { server.stop() }

    let result = await SocketAgentCommandExecutor(socketPath: socketURL.path).execute(
        .action(
            AgentActionRequest(
                target: "all-phones",
                owner: "codex",
                leaseSessionIDs: [apple.id.rawValue: UUID()],
                action: .inspect
            )
        )
    )

    #expect(result.errorCode == "missing_lease_mapping")
    #expect(result.summary.contains(android.id.rawValue))
    #expect(await recorder.requests == [.listDevices])
}

@Test func explicitActionRejectsLeaseOutsideTarget() async {
    let result = await SocketAgentCommandExecutor(socketPath: "/tmp/unused-device-fleet.sock").execute(
        .action(
            AgentActionRequest(
                target: "apple:phone-1",
                owner: "codex",
                leaseSessionIDs: ["apple:phone-1": UUID(), "android:phone-2": UUID()],
                action: .inspect
            )
        )
    )

    #expect(result.errorCode == "lease_mapping_outside_target")
    #expect(result.summary.contains("android:phone-2"))
}

private actor WireRecorder {
    private(set) var requests: [FleetWireRequest] = []
    let response: @Sendable (FleetWireRequest) -> FleetWireResponse

    init(response: @escaping @Sendable (FleetWireRequest) -> FleetWireResponse) {
        self.response = response
    }

    func handle(_ request: FleetWireRequest) -> FleetWireResponse {
        requests.append(request)
        return response(request)
    }
}

private func shortSocketURL() -> URL {
    URL(fileURLWithPath: "/tmp/df-\(UUID().uuidString.prefix(12)).sock")
}

private func enrolledPhone(id: String, platform: DevicePlatform, name: String) -> FleetDevice {
    FleetDevice(
        id: DeviceID(rawValue: id),
        nativeIdentifier: id,
        name: name,
        model: name,
        platform: platform,
        formFactor: .phone,
        connections: [.wifi],
        readiness: .ready,
        capabilities: FleetDevice.baselineCapabilities(for: platform),
        lastSeen: Date(timeIntervalSince1970: 1_700_000_000),
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: true,
        isEnrolled: true
    )
}

private struct URLCoordinatorHarness {
    let root: URL
    let socketURL: URL
    let device: FleetDevice
    let adapter: URLAdapterRecorder
    let coordinator: DeviceFleetCoordinator
    let server: FleetSocketServer
}

private func makeURLCoordinatorHarness() async throws -> URLCoordinatorHarness {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let socketURL = root.appendingPathComponent("fleet.sock")
    let device = enrolledPhone(id: "apple:url-phone", platform: .apple, name: "URL phone")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.update(device)
    let adapter = URLAdapterRecorder()
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: URLFixtureDiscovery(),
        adapters: [URLFixtureAdapter(recorder: adapter)]
    )
    let server = FleetSocketServer(path: socketURL)
    try server.start { request in await coordinator.handle(request) }
    return URLCoordinatorHarness(
        root: root,
        socketURL: socketURL,
        device: device,
        adapter: adapter,
        coordinator: coordinator,
        server: server
    )
}

private func stopURLCoordinatorHarness(_ harness: URLCoordinatorHarness) async {
    await harness.coordinator.shutdown()
    harness.server.stop()
    try? FileManager.default.removeItem(at: harness.root)
}

private struct URLFixtureDiscovery: DeviceDiscovering {
    func discover() async throws -> [FleetDevice] { [] }
}

private actor URLAdapterRecorder {
    private(set) var commands: [DeviceCommand] = []

    func record(_ command: DeviceCommand) {
        commands.append(command)
    }
}

private struct URLFixtureAdapter: DeviceAdapting {
    let platform = DevicePlatform.apple
    let recorder: URLAdapterRecorder

    func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        await recorder.record(command)
        return DeviceCommandOutput(message: "Opened URL")
    }
}

private func mcpOpenURLLine(id: Int, url: String) -> String {
    #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"open_url","arguments":{"target":"apple:url-phone","owner":"codex","url":"\#(url)"}}}"#
}

private func decodedObject(_ line: String) throws -> [String: JSONValue] {
    let data = try #require(line.data(using: .utf8))
    let value = try JSONDecoder().decode(JSONValue.self, from: data)
    return try #require(value.objectValue)
}

private func decodedFleetJob(_ value: JSONValue) throws -> FleetJob {
    let data = try JSONEncoder().encode(value)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(FleetJob.self, from: data)
}

@Test func deviceControlsAndAliasesMapThroughTheCoordinatorWire() async throws {
    let socketURL = shortSocketURL()
    let recorder = WireRecorder { request in
        if case .submitJob(let job) = request { return .job(FleetJob(request: job, results: [])) }
        return .accepted
    }
    let server = FleetSocketServer(path: socketURL)
    try server.start { request in await recorder.handle(request) }
    defer { server.stop() }
    let executor = SocketAgentCommandExecutor(socketPath: socketURL.path)
    for action: AgentAction in [
        .adjustVolume(.increase), .adjustBrightness(.decrease), .setVolume(percent: 37.5), .setBrightness(percent: 100),
    ] {
        let response = await executor.execute(
            .action(AgentActionRequest(target: "android:one", owner: "tester", action: action)))
        #expect(!response.isError)
    }
    _ = await executor.execute(.rename(deviceID: "android:one", name: "Spare"))
    _ = await executor.execute(.resetName(deviceID: "android:one"))
    let requests = await recorder.requests
    guard requests.count == 6 else { Issue.record("Every requested action must reach its own wire request"); return }
    guard case .submitJob(let volume) = requests[0], case .submitJob(let brightness) = requests[1] else {
        Issue.record("Controls must use scheduled jobs"); return
    }
    #expect(volume.command == .adjustVolume(.increase))
    #expect(brightness.command == .adjustBrightness(.decrease))
    #expect(volume.owner == "tester")
    guard case .submitJob(let setVolume) = requests[2], case .submitJob(let setBrightness) = requests[3] else {
        Issue.record("Absolute controls must use scheduled jobs"); return
    }
    #expect(setVolume.command == .setVolume(percent: 37.5))
    #expect(setBrightness.command == .setBrightness(percent: 100))
    #expect(requests[4] == .updateAlias(deviceID: DeviceID(rawValue: "android:one"), alias: "Spare"))
    #expect(requests[5] == .resetAlias(deviceID: DeviceID(rawValue: "android:one")))
}

@Test(arguments: ["/tmp/fleet-captures/", "~/Desktop/Fleet/", "/tmp/fleet-custom.png"])
func screenshotAgentMappingPreservesDirectoryIntent(path: String) async throws {
    let socketURL = shortSocketURL()
    let recorder = WireRecorder { request in
        if case .submitJob(let job) = request { return .job(FleetJob(request: job, results: [])) }
        return .accepted
    }
    let server = FleetSocketServer(path: socketURL)
    try server.start { request in await recorder.handle(request) }
    defer { server.stop() }
    let result = await SocketAgentCommandExecutor(socketPath: socketURL.path).execute(
        .action(AgentActionRequest(target: "android:one", owner: "tester", action: .screenshot(outputPath: path)))
    )
    #expect(!result.isError)
    let requests = await recorder.requests
    guard case .submitJob(let job) = requests.last, case .screenshot(let destination) = job.command else {
        Issue.record("Expected screenshot job"); return
    }
    let expanded = NSString(string: path).expandingTildeInPath
    #expect(destination.hasSuffix("/") == path.hasSuffix("/"))
    #expect(
        URL(fileURLWithPath: destination).standardizedFileURL.path
            == URL(fileURLWithPath: expanded).standardizedFileURL.path)
}

// MARK: Short names, waiting, and saved actions

private func startedServer(
    _ handler: @escaping @Sendable (FleetWireRequest) async -> FleetWireResponse
) throws -> (FleetSocketServer, SocketAgentCommandExecutor) {
    let url = shortSocketURL()
    let server = FleetSocketServer(path: url)
    try server.start(handler: handler)
    return (
        server,
        SocketAgentCommandExecutor(
            client: FleetSocketClient(path: url), pollInterval: .milliseconds(5), promptPatience: .milliseconds(20))
    )
}

private func runningJob(id: UUID, status: FleetJobStatus, waitingOn: DevicePrompt? = nil) -> FleetJob {
    var job = FleetJob(
        id: id,
        request: FleetJobRequest(
            target: .devices([DeviceID(rawValue: "android:1")]), command: .openURL("https://example.com"), owner: "t"),
        status: status,
        results: [
            DeviceOperationResult(
                deviceID: DeviceID(rawValue: "android:1"), status: status == .completed ? .succeeded : .running)
        ], createdAt: Date())
    job.results[0].waitingOn = waitingOn
    return job
}

@Test func shortNamesReachTheRightDeviceAndUnclearOnesAreRefused() async throws {
    let duo = enrolledPhone(id: "apple:duo", platform: .apple, name: "demoduo")
    let pixel = enrolledPhone(id: "android:3a", platform: .android, name: "Google Pixel 3a")
    let other = enrolledPhone(id: "android:5", platform: .android, name: "Google Pixel 5")
    let recorder = WireRecorder { request in
        if case .listDevices = request { return .devices([duo, pixel, other]) }
        return .accepted
    }
    let (server, executor) = try startedServer { await recorder.handle($0) }
    defer { server.stop() }

    _ = await executor.execute(.checklist(device: "duo"))
    #expect(await recorder.requests.last == .setupChecklist(deviceID: duo.id))
    _ = await executor.execute(
        .action(AgentActionRequest(target: "duo, pixel-3a", owner: "t", action: .openURL("https://example.com"))))
    guard case let .submitJob(job) = await recorder.requests.last else { Issue.record("No job"); return }
    #expect(job.target == .devices([pixel.id, duo.id].sorted()))

    let unclear = await executor.execute(.checklist(device: "pixel"))
    #expect(unclear.isError)
    #expect(unclear.errorCode == "unknown_device")
    #expect(unclear.summary.contains("google-pixel-3a") && unclear.summary.contains("google-pixel-5"))
}

private actor LockableProbe: DeviceStateProbing {
    private var isLocked = true
    func unlock() { isLocked = false }
    func probe(_ device: FleetDevice) async -> DeviceLiveState? { DeviceLiveState(isHere: true, isLocked: isLocked) }
}

@Test(arguments: ["MCP", "CLI"])
func checkingSetupAddsTheDeviceOnceItsOwnStepsAreDone(client: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var phone = enrolledPhone(id: "apple:new-phone", platform: .apple, name: "New phone")
    phone.isEnrolled = false
    phone.isAutomationReady = false
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.update(phone)
    let probe = LockableProbe()
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory, discovery: URLFixtureDiscovery(), adapters: [],
        services: DeviceFleetServices(stateProbe: probe))
    let (server, executor) = try startedServer { await coordinator.handle($0) }

    func checklist() async throws -> [String: JSONValue] {
        let result: JSONValue?
        if client == "MCP" {
            let line =
                #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"setup_checklist","arguments":{"device":"new-phone"}}}"#
            let response = try decodedObject(try #require(await MCPServer(executor: executor).process(line: line)))
            result = response["result"]?.objectValue?["structuredContent"]
        } else {
            let output = await CLIApplication.run(
                arguments: ["--json", "checklist", "--device", "new-phone"], executor: executor)
            result = try decodedObject(output.standardOutput)["result"]
        }
        return try #require(result?.objectValue?["checklist"]?.objectValue)
    }

    let locked = try await checklist()
    #expect(locked["title"] == .string("Unlock New phone"))
    #expect(try await coordinator.snapshotDevices().first?.isEnrolled == false)

    await probe.unlock()
    let unlocked = try await checklist()
    #expect(unlocked["title"] == .string("New phone is ready to open things"))
    #expect(unlocked["canOpenAndCapture"] == .bool(true))
    #expect(try await coordinator.snapshotDevices().first?.isEnrolled == true)

    await coordinator.shutdown()
    server.stop()
    try? FileManager.default.removeItem(at: root)
}

@Test func waitingReturnsWhenTheJobEndsOrThePhoneKeepsAsking() async throws {
    let id = UUID()
    let polls = WireRecorder { _ in .job(runningJob(id: id, status: .running)) }
    let (server, executor) = try startedServer { request in
        _ = await polls.handle(request)
        return .job(runningJob(id: id, status: await polls.requests.count < 4 ? .running : .completed))
    }
    let done = await executor.execute(.waitForJob(jobID: id, timeoutSeconds: 5))
    server.stop()
    #expect(!done.isError)
    #expect(await polls.requests.count == 4)

    let (asking, askingExecutor) = try startedServer { _ in
        .job(
            runningJob(
                id: id, status: .running,
                waitingOn: DevicePrompt(message: "Play Protect is asking about an app", isConfirmed: true)))
    }
    let prompt = await askingExecutor.execute(.waitForJob(jobID: id, timeoutSeconds: 5))
    asking.stop()
    #expect(prompt.errorCode == "waiting_on_device")
    #expect(prompt.summary.contains("Play Protect is asking"))

    let (slow, slowExecutor) = try startedServer { _ in .job(runningJob(id: id, status: .running)) }
    let timedOut = await slowExecutor.execute(.waitForJob(jobID: id, timeoutSeconds: 0.05))
    slow.stop()
    #expect(timedOut.errorCode == "still_running")
}

@Test func savedActionsRunByNameAndSayWhichDeviceWhenTwoHaveThem() async throws {
    let first = DeviceAction(
        deviceID: DeviceID(rawValue: "android:3a"), appIdentifier: "a.b", appName: "Storage battery")
    let second = DeviceAction(
        deviceID: DeviceID(rawValue: "android:5"), appIdentifier: "a.b", appName: "Storage battery")
    let recorder = WireRecorder { request in
        if case let .listActions(deviceID) = request {
            return .actions([first, second].filter { deviceID == nil || $0.deviceID == deviceID })
        }
        return .accepted
    }
    let (server, executor) = try startedServer { await recorder.handle($0) }
    defer { server.stop() }

    let unclear = await executor.execute(
        .runAction(action: "storage battery", device: nil, owner: "t", sessionID: nil))
    #expect(unclear.errorCode == "ambiguous_action")
    _ = await executor.execute(
        .runAction(action: "storage battery", device: "android:5", owner: "t", sessionID: nil))
    #expect(await recorder.requests.last == .runAction(id: second.id, owner: "t", leases: []))
}
