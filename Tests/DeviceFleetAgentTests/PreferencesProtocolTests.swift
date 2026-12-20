import DeviceFleetAgentSupport
import Foundation
import Testing

@Test func preferencesCLIMapsActionsAndPreservesMultiDeviceLeases() throws {
    let session = UUID()
    let shared = ["--target", "android:a,apple:b", "--owner", "tester", "--leases", "android:a=\(session.uuidString)"]
    let actions: [([String], AgentAction)] = [
        (["read-preferences"], .readPreferences),
        (["set-volume", "--percent", "0"], .setVolume(percent: 0)),
        (["set-volume", "--percent", "65.5"], .setVolume(percent: 65.5)),
        (["set-brightness", "--percent", "100"], .setBrightness(percent: 100)),
        (["adjust-volume", "--direction", "increase"], .adjustVolume(.increase)),
        (["adjust-brightness", "--direction", "decrease"], .adjustBrightness(.decrease)),
        (["set-appearance", "--style", "dark"], .setAppearance(.dark)),
        (["adjust-text-size", "--direction", "larger"], .adjustTextSize(.larger)),
        (["set-text-scale", "--scale", "1.15"], .setTextScale(1.15)),
        (["set-android-night-mode", "--mode", "auto"], .setAndroidNightMode(.automatic)),
    ]
    for (arguments, expected) in actions {
        let invocation = try CLIParser.parse(arguments: arguments + shared)
        #expect(
            invocation.command
                == .action(
                    AgentActionRequest(
                        target: "android:a,apple:b", owner: "tester", leaseSessionIDs: ["android:a": session],
                        action: expected)))
    }
    for arguments in [
        ["set-volume", "--percent", "nan"], ["set-volume", "--percent", "-1"],
        ["set-brightness", "--percent", "101"], ["set-brightness", "--percent", "inf"],
        ["adjust-volume", "--direction", "loud"], ["adjust-brightness", "--direction", "up"],
        ["set-appearance", "--style", "unknown"], ["adjust-text-size", "--direction", "huge"],
        ["set-text-scale", "--scale", "nan"], ["set-text-scale", "--scale", "4"],
        ["set-android-night-mode", "--mode", "maybe"],
    ] {
        #expect(throws: CLIParseError.self) { try CLIParser.parse(arguments: arguments + shared) }
    }
}

@Test func preferencesMCPValidatesAndMapsAllSettingsActions() async throws {
    let executor = PreferencesRecordingExecutor()
    let server = MCPServer(executor: executor)
    let cases: [(String, [String: String], AgentAction)] = [
        ("read_preferences", [:], .readPreferences),
        ("adjust_volume", ["direction": "decrease"], .adjustVolume(.decrease)),
        ("adjust_brightness", ["direction": "increase"], .adjustBrightness(.increase)),
        ("set_appearance", ["style": "light"], .setAppearance(.light)),
        ("adjust_text_size", ["direction": "smaller"], .adjustTextSize(.smaller)),
        ("set_android_night_mode", ["mode": "custom"], .setAndroidNightMode(.custom)),
    ]
    for (name, properties, expected) in cases {
        let arguments = properties.merging(["target": "android:a", "owner": "tester"]) { _, value in value }
        let object: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments],
        ]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        _ = await server.process(line: line)
        #expect(
            await executor.commands.last
                == .action(AgentActionRequest(target: "android:a", owner: "tester", action: expected)))
    }
    _ = await server.process(
        line:
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"set_text_scale","arguments":{"target":"android:a","owner":"tester","scale":1.2}}}"#
    )
    #expect(
        await executor.commands.last
            == .action(AgentActionRequest(target: "android:a", owner: "tester", action: .setTextScale(1.2))))
    let count = await executor.commands.count
    _ = await server.process(
        line:
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"set_text_scale","arguments":{"target":"android:a","owner":"tester","scale":5}}}"#
    )
    #expect(await executor.commands.count == count)
}

private actor PreferencesRecordingExecutor: AgentCommandExecuting {
    var commands: [AgentCommand] = []
    func execute(_ command: AgentCommand) async -> AgentCommandResult {
        commands.append(command)
        return AgentCommandResult(payload: .object([:]), summary: "Done")
    }
}

@Test func renameAndResetCLIAndMCPPreserveTheExactDeviceIdentity() async throws {
    #expect(
        try CLIParser.parse(arguments: ["rename", "--device", "android:one", "--name", "Spare phone"]).command
            == .rename(deviceID: "android:one", name: "Spare phone"))
    #expect(
        try CLIParser.parse(arguments: ["reset-name", "--device", "apple:two"]).command
            == .resetName(deviceID: "apple:two"))
    let executor = PreferencesRecordingExecutor()
    let server = MCPServer(executor: executor)
    _ = await server.process(
        line:
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"rename_device","arguments":{"device_id":"android:one","name":"Spare phone"}}}"#
    )
    _ = await server.process(
        line:
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"reset_device_name","arguments":{"device_id":"apple:two"}}}"#
    )
    #expect(
        await executor.commands == [
            .rename(deviceID: "android:one", name: "Spare phone"), .resetName(deviceID: "apple:two"),
        ])
}

@Test func absoluteLevelMCPBoundsAndLeaseMapping() async throws {
    let executor = PreferencesRecordingExecutor()
    let server = MCPServer(executor: executor)
    let session = UUID()
    for (name, action) in [
        ("set_volume", AgentAction.setVolume(percent: 37.5)), ("set_brightness", .setBrightness(percent: 37.5)),
    ] {
        let args: [String: Any] = [
            "target": "android:a,android:b", "owner": "tester", "percent": 37.5,
            "leases": ["android:a": session.uuidString],
        ]
        let request: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": args],
        ]
        _ = await server.process(
            line: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self))
        #expect(
            await executor.commands.last
                == .action(
                    AgentActionRequest(
                        target: "android:a,android:b", owner: "tester", leaseSessionIDs: ["android:a": session],
                        action: action)))
        let count = await executor.commands.count
        for invalid in [-1.0, 100.1] {
            var bad = args; bad["percent"] = invalid
            let request: [String: Any] = [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": name, "arguments": bad],
            ]
            _ = await server.process(
                line: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self))
            #expect(await executor.commands.count == count)
        }
    }
}
