import DeviceFleetAgentSupport
import Foundation
import Testing

@Test func cliParsesEveryCommandSurface() throws {
    let job = UUID()
    let session = UUID()
    let common = ["--target", "all-phones", "--owner", "codex", "--session", session.uuidString]
    let cases: [([String], AgentCommand)] = [
        (["list"], .list),
        (
            ["acquire", "--target", "apple:123", "--owner", "codex"],
            .acquire(target: "apple:123", owner: "codex", ttlSeconds: 120)
        ),
        (
            ["heartbeat", "--session", session.uuidString, "--owner", "codex", "--ttl", "30"],
            .heartbeat(sessionID: session, owner: "codex", ttlSeconds: 30)
        ),
        (
            ["release", "--session", session.uuidString, "--owner", "codex"],
            .release(sessionID: session, owner: "codex")
        ),
        (
            ["open-url"] + common + ["--url", "  example.com/path  "],
            action(.openURL("example.com/path"), session: session)
        ),
        (
            ["install"] + common + ["--path", "/tmp/Test.apk", "--app-id", "org.example.review.test"],
            action(.install(path: "/tmp/Test.apk", applicationID: "org.example.review.test"), session: session)
        ),
        (
            ["launch"] + common + ["--app-id", "org.example.review.test"],
            action(.launch(applicationID: "org.example.review.test"), session: session)
        ),
        (["inspect"] + common, action(.inspect, session: session)),
        (
            ["screenshot"] + common + ["--output", "/tmp/device.png"],
            action(.screenshot(outputPath: "/tmp/device.png"), session: session)
        ),
        (["tap"] + common + ["--x", "42.5", "--y", "98"], action(.tap(x: 42.5, y: 98), session: session)),
        (["type"] + common + ["--text", "Hello phone"], action(.type("Hello phone"), session: session)),
        (
            ["scroll"] + common + ["--direction", "down"],
            action(.scroll(direction: .down, amount: 0.5), session: session)
        ),
        (["lock"] + common, action(.lock, session: session)),
        (["unlock"] + common, action(.unlock, session: session)),
        (["restart"] + common, action(.restart, session: session)),
        (["shutdown"] + common, action(.shutdown, session: session)),
        (["job-status", "--job", job.uuidString], .jobStatus(jobID: job)),
        (["cancel", "--job", job.uuidString], .cancel(jobID: job)),
    ]

    for (arguments, expected) in cases {
        #expect(try CLIParser.parse(arguments: arguments).command == expected)
    }
}

@Test func cliAcceptsGlobalOptionsAfterCommand() throws {
    let invocation = try CLIParser.parse(arguments: ["list", "--json", "--socket", "/tmp/fleet.sock"])
    #expect(invocation == CLIInvocation(command: .list, jsonOutput: true, socketPath: "/tmp/fleet.sock"))
}

@Test func cliParsesMultiDeviceLeaseMap() throws {
    let appleSession = UUID()
    let androidSession = UUID()
    let invocation = try CLIParser.parse(arguments: [
        "open-url", "--target", "apple:phone-1,android:phone-2", "--owner", "codex",
        "--leases", "apple:phone-1=\(appleSession.uuidString),android:phone-2=\(androidSession.uuidString)",
        "--url", " http://example.com:8080/a ",
    ])

    #expect(
        invocation.command
            == .action(
                AgentActionRequest(
                    target: "apple:phone-1,android:phone-2",
                    owner: "codex",
                    leaseSessionIDs: ["apple:phone-1": appleSession, "android:phone-2": androidSession],
                    action: .openURL("http://example.com:8080/a")
                )
            )
    )
}

@Test func cliRejectsAmbiguousAndDuplicateLeaseMaps() {
    let session = UUID().uuidString
    #expect(throws: CLIParseError.self) {
        try CLIParser.parse(arguments: [
            "inspect", "--target", "apple:phone-1", "--owner", "codex", "--session", session,
            "--leases", "apple:phone-1=\(session)",
        ])
    }
    #expect(throws: CLIParseError.self) {
        try CLIParser.parse(arguments: [
            "inspect", "--target", "apple:phone-1", "--owner", "codex",
            "--leases", "apple:phone-1=\(session),apple:phone-1=\(UUID().uuidString)",
        ])
    }
}

@Test func cliRejectsIncompleteLeaseAndWhitespaceOnlyURL() {
    #expect(throws: CLIParseError.self) {
        try CLIParser.parse(arguments: ["acquire", "--target", "all-devices"])
    }
    #expect(throws: CLIParseError.self) {
        try CLIParser.parse(arguments: [
            "open-url", "--target", "all-devices", "--owner", "codex", "--url", "   ",
        ])
    }
}

@Test func cliJSONModeKeepsStructuredErrorsOnStandardOutput() async throws {
    let executor = RecordingExecutor(result: .failure(code: "lease_conflict", message: "Device is reserved"))
    let result = await CLIApplication.run(arguments: ["--json", "list"], executor: executor)
    let json = try #require(result.standardOutput.data(using: .utf8))
    let value = try JSONDecoder().decode(JSONValue.self, from: json)

    #expect(result.exitCode == 1)
    #expect(result.standardError.isEmpty)
    #expect(value.objectValue?["ok"] == .bool(false))
}

private func action(_ value: AgentAction, session: UUID? = nil) -> AgentCommand {
    .action(AgentActionRequest(target: "all-phones", owner: "codex", sessionID: session, action: value))
}

actor RecordingExecutor: AgentCommandExecuting {
    private(set) var commands: [AgentCommand] = []
    let result: AgentCommandResult

    init(result: AgentCommandResult) {
        self.result = result
    }

    func execute(_ command: AgentCommand) async -> AgentCommandResult {
        commands.append(command)
        return result
    }
}

@Test func cliParsesSetupAppsActionsAndWaiting() throws {
    let job = UUID()
    let cases: [([String], AgentCommand)] = [
        (["checklist", "--device", "duo"], .checklist(device: "duo")),
        (["apps", "--device", "duo", "--search", "bat"], .apps(device: "duo", search: "bat")),
        (["actions"], .actions(device: nil)),
        (
            ["add-action", "--device", "duo", "--app-id", "a.b"],
            .addAction(device: "duo", applicationID: "a.b", name: nil)
        ),
        (
            ["run-action", "--action", "Maps", "--device", "duo", "--owner", "me"],
            .runAction(action: "Maps", device: "duo", owner: "me", sessionID: nil)
        ),
        (["remove-action", "--action", "Maps"], .removeAction(action: "Maps", device: nil)),
        (["wait", "--job", job.uuidString], .waitForJob(jobID: job, timeoutSeconds: 600)),
    ]
    for (arguments, expected) in cases {
        #expect(try CLIParser.parse(arguments: arguments).command == expected)
    }
}
