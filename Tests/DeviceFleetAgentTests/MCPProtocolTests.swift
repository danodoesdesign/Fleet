import DeviceFleetAgentSupport
import Foundation
import Testing

@Test func mcpInitializesAndListsEveryTool() async throws {
    let executor = RecordingExecutor(result: AgentCommandResult(payload: .object([:]), summary: "ok"))
    let server = MCPServer(executor: executor)

    let initialize = try await decoded(
        server.process(line: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#))
    #expect(initialize["result"]?.objectValue?["protocolVersion"] == .string(MCPServer.legacyProtocolVersion))

    let response = try await decoded(server.process(line: #"{"jsonrpc":"2.0","id":"tools","method":"tools/list"}"#))
    let tools = try #require(response["result"]?.objectValue?["tools"])
    guard case .array(let definitions) = tools else {
        Issue.record("tools must be an array")
        return
    }
    let names = Set(definitions.compactMap { $0.objectValue?["name"]?.stringValue })
    #expect(
        names
            == Set([
                "read_preferences", "set_appearance", "adjust_text_size", "set_text_scale", "set_android_night_mode",
                "list_devices", "acquire", "heartbeat", "release", "open_url", "install", "launch", "inspect",
                "screenshot", "set_volume", "set_brightness", "adjust_volume", "adjust_brightness", "rename_device",
                "reset_device_name",
                "tap", "type", "scroll", "lock", "unlock", "restart", "shutdown", "job_status", "cancel_job",
                "setup_checklist", "list_apps", "list_actions", "add_action", "remove_action", "run_action",
                "wait_for_job",
            ])
    )
    let openURL = try #require(definitions.first { $0.objectValue?["name"] == .string("open_url") })
    let urlSchema = try #require(
        openURL.objectValue?["inputSchema"]?.objectValue?["properties"]?.objectValue?["url"]?.objectValue)
    #expect(urlSchema["format"] == nil)
}

@Test func mcpModernDiscoveryAdvertisesStatelessProtocol() async throws {
    let executor = RecordingExecutor(result: AgentCommandResult(payload: .object([:]), summary: "ok"))
    let server = MCPServer(executor: executor)
    let line =
        #"{"jsonrpc":"2.0","id":"discover","method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"test","version":"1"},"io.modelcontextprotocol/clientCapabilities":{}}}}"#

    let response = try await decoded(server.process(line: line))
    let result = try #require(response["result"]?.objectValue)
    #expect(result["resultType"] == .string("complete"))
    #expect(result["supportedVersions"] == .array([.string(MCPServer.modernProtocolVersion)]))
    #expect(result["capabilities"]?.objectValue?["tools"] == .object([:]))
    #expect(
        result["_meta"]?.objectValue?["io.modelcontextprotocol/serverInfo"]?.objectValue?["name"]
            == .string("fleet"))
}

@Test func mcpModernToolCallsAreSelfDescribingAndComplete() async throws {
    let executor = RecordingExecutor(
        result: AgentCommandResult(payload: .object(["devices": .array([])]), summary: "No devices"))
    let server = MCPServer(executor: executor)
    let line =
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_devices","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"test","version":"1"},"io.modelcontextprotocol/clientCapabilities":{}}}}"#

    let response = try await decoded(server.process(line: line))
    let result = try #require(response["result"]?.objectValue)
    #expect(result["resultType"] == .string("complete"))
    #expect(result["isError"] == .bool(false))
    #expect(await executor.commands == [.list])
}

@Test func mcpToolCallMapsArgumentsAndReturnsStructuredResult() async throws {
    let executor = RecordingExecutor(
        result: AgentCommandResult(
            payload: .object(["job_id": .string("job-123"), "device_results": .array([])]),
            summary: "Queued URL on 2 devices"
        )
    )
    let server = MCPServer(executor: executor)
    let session = UUID()
    let line =
        #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"open_url","arguments":{"target":"all-phones","owner":"codex","session":"\#(session.uuidString)","url":"  example.com/path  "}}}"#

    let response = try await decoded(server.process(line: line))
    let result = try #require(response["result"]?.objectValue)
    #expect(result["isError"] == .bool(false))
    #expect(result["structuredContent"]?.objectValue?["job_id"] == .string("job-123"))
    _ = try await decoded(
        server.process(
            line:
                #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"open_url","arguments":{"target":"all-phones","owner":"codex","session":"\#(session.uuidString)","url":" http://example.com:8080/a "}}}"#
        ))
    #expect(
        await executor.commands == [
            .action(
                AgentActionRequest(
                    target: "all-phones",
                    owner: "codex",
                    sessionID: session,
                    action: .openURL("example.com/path")
                )
            ),
            .action(
                AgentActionRequest(
                    target: "all-phones",
                    owner: "codex",
                    sessionID: session,
                    action: .openURL("http://example.com:8080/a")
                )
            ),
        ]
    )
}

@Test func mcpToolCallMapsMultiDeviceLeases() async throws {
    let executor = RecordingExecutor(result: AgentCommandResult(payload: .object([:]), summary: "Queued"))
    let server = MCPServer(executor: executor)
    let appleSession = UUID()
    let androidSession = UUID()
    let line =
        #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"inspect","arguments":{"target":"all-phones","owner":"codex","leases":{"apple:phone-1":"\#(appleSession.uuidString)","android:phone-2":"\#(androidSession.uuidString)"}}}}"#

    _ = try await decoded(server.process(line: line))

    #expect(
        await executor.commands == [
            .action(
                AgentActionRequest(
                    target: "all-phones",
                    owner: "codex",
                    leaseSessionIDs: ["apple:phone-1": appleSession, "android:phone-2": androidSession],
                    action: .inspect
                )
            )
        ]
    )
}

@Test func mcpRejectsSessionTogetherWithLeaseMap() async throws {
    let executor = RecordingExecutor(result: AgentCommandResult(payload: .object([:]), summary: "Queued"))
    let server = MCPServer(executor: executor)
    let session = UUID()
    let line =
        #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"inspect","arguments":{"target":"apple:phone-1","owner":"codex","session":"\#(session.uuidString)","leases":{"apple:phone-1":"\#(session.uuidString)"}}}}"#

    let response = try await decoded(server.process(line: line))

    #expect(response["error"]?.objectValue?["code"] == .integer(-32602))
    #expect(await executor.commands.isEmpty)
}

@Test func mcpReportsToolFailuresWithoutBreakingJSONRPC() async throws {
    let executor = RecordingExecutor(result: .failure(code: "busy", message: "One device is already reserved"))
    let server = MCPServer(executor: executor)
    let line = #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"list_devices","arguments":{}}}"#

    let response = try await decoded(server.process(line: line))
    #expect(response["error"] == nil)
    #expect(response["result"]?.objectValue?["isError"] == .bool(true))
    #expect(response["result"]?.objectValue?["structuredContent"]?.objectValue?["error"] != nil)
}

@Test func mcpUsesJSONRPCErrorsForFramingAndInvalidArguments() async throws {
    let executor = RecordingExecutor(result: AgentCommandResult(payload: .object([:]), summary: "ok"))
    let server = MCPServer(executor: executor)

    let parseError = try await decoded(server.process(line: "not json"))
    #expect(parseError["error"]?.objectValue?["code"] == .integer(-32700))

    let invalidRequest = try await decoded(server.process(line: "[]"))
    #expect(invalidRequest["error"]?.objectValue?["code"] == .integer(-32600))

    let invalidArguments = try await decoded(
        server.process(
            line:
                #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"tap","arguments":{"target":"all-phones"}}}"#
        )
    )
    #expect(invalidArguments["error"]?.objectValue?["code"] == .integer(-32602))
}

@Test func mcpDoesNotRespondToNotifications() async {
    let executor = RecordingExecutor(result: AgentCommandResult(payload: .object([:]), summary: "ok"))
    let server = MCPServer(executor: executor)
    let response = await server.process(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
    #expect(response == nil)
}

private func decoded(_ line: String?) async throws -> [String: JSONValue] {
    let line = try #require(line)
    let data = try #require(line.data(using: .utf8))
    let value = try JSONDecoder().decode(JSONValue.self, from: data)
    return try #require(value.objectValue)
}
