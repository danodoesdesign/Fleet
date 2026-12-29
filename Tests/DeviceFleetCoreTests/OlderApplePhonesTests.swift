import Foundation
import Testing

@testable import DeviceFleetCore

private let udid = "0123456789abcdef0123456789abcdef01234567"

private func plistText(_ value: Any) throws -> String {
    String(
        decoding: try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0), as: UTF8.self)
}

/// Answers by tool name and arguments, the way the real tools did on an iPhone 5c.
private actor ToolRunner: CommandRunning {
    typealias Answer = @Sendable (String, [String]) throws -> CommandResult
    private(set) var calls: [String] = []
    private let answer: Answer

    init(_ answer: @escaping Answer) { self.answer = answer }

    func run(_ command: CommandInvocation) async throws -> CommandResult {
        let tool = command.executableURL.lastPathComponent
        calls.append(([tool] + command.arguments).joined(separator: " "))
        return try answer(tool, command.arguments)
    }
}

private struct FixedList: UsbmuxDeviceListing {
    var list: [UsbmuxDevice]
    var trusted = true
    func devices() async -> [UsbmuxDevice]? { list }
    func hasTrustRecord(for udid: String) async -> Bool? { trusted }
}

private func result(_ text: String, code: Int32 = 0) -> CommandResult {
    CommandResult(exitCode: code, standardOutput: Data(text.utf8))
}

private let details: [String: String] = [
    "ProductVersion": "10.3.3", "ProductType": "iPhone5,4", "CPUArchitecture": "armv7s", "DeviceName": "Old phone",
]

private func phones(
    _ runner: ToolRunner, routes: [DeviceConnection] = [.usb, .wifi], trusted: Bool = true, files: [URL] = [],
    tools: URL? = URL(fileURLWithPath: "/tools"), limit: Duration = .seconds(5)
) -> OlderApplePhones {
    OlderApplePhones(
        runner: runner,
        usbmux: FixedList(list: routes.map { UsbmuxDevice(udid: udid, connection: $0) }, trusted: trusted),
        toolsDirectory: tools, developerFiles: AppleDeveloperFiles(directories: files), answerLimit: limit)
}

private func old(_ connections: Set<DeviceConnection> = [.wifi], files: Bool = false) throws -> FleetDevice {
    var device = try #require(
        OlderApplePhones.device(
            udid: udid, details: Data(try plistText(details).utf8), connections: connections, isTrusted: true,
            at: Date()))
    if files { device.capabilities.formUnion([.launchApp, .screenshot]) }
    device.isEnrolled = true
    device.recomputeReadiness()
    return device
}

@Test func anOldPhoneIsFoundOverWiFiWithoutDeveloperMode() async throws {
    let text = try plistText(details)
    let runner = ToolRunner { _, _ in result(text) }
    let found = await phones(runner).discover(leavingOut: [])
    let phone = try #require(found.first)
    #expect(phone.id.rawValue == "apple:\(udid)")
    #expect(phone.model == "iPhone 5c")
    #expect(phone.connections == [.usb, .wifi])
    #expect(phone.setupStage == .notAdded)
    #expect(phone.capabilities == [.installApp])
    #expect(!DeviceSetupChecklist(device: phone).steps.contains { $0.id == .developerMode })
    #expect(await runner.calls == ["ideviceinfo -u \(udid) -n -x"])
    #expect(await phones(runner).discover(leavingOut: [udid]).isEmpty)
}

@Test func anUntrustedPhoneIsOnlyAskedWhatsPublic() async throws {
    let text = try plistText(details)
    let runner = ToolRunner { _, _ in result(text) }
    let found = await phones(runner, trusted: false).discover(leavingOut: [])
    #expect(found.first?.setupStage == .unpaired)
    #expect(await runner.calls == ["ideviceinfo -u \(udid) -s -x"])
}

@Test func aNewerPhoneOnTheOldListIsLeftAlone() async throws {
    var newer = details
    newer["ProductVersion"] = "17.0"
    let text = try plistText(newer)
    #expect(await phones(ToolRunner { _, _ in result(text) }).discover(leavingOut: []).isEmpty)
}

@Test func theCableTakesOverOnlyWhenWiFiCantReachIt() async throws {
    let text = try plistText([Any]())
    let runner = ToolRunner { _, arguments in
        arguments.contains("-n") ? result("ERROR: Device \(udid) not found!", code: 255) : result(text)
    }
    #expect(try await phones(runner).apps(on: old([.wifi, .usb]), readingNames: true).isEmpty)
    #expect(await runner.calls.count == 2)

    let refusing = ToolRunner { _, _ in result("Error: DeviceLocked") }
    await #expect(throws: DeviceFleetError.self) {
        _ = try await phones(refusing).apps(on: old([.wifi, .usb]), readingNames: true)
    }
    #expect(await refusing.calls.count == 1)
}

@Test func batteryAndLockAreReadWhileItsLocked() async throws {
    let battery = try plistText(["BatteryCurrentCapacity": 83])
    let runner = ToolRunner { tool, _ in tool == "ideviceinfo" ? result(battery) : result("Error: DeviceLocked") }
    let state = try #require(try await phones(runner).probe(old()))
    #expect(state.batteryLevel == 83)
    #expect(state.isLocked == true)
    #expect(state.isHere)
    #expect(try await phones(runner, routes: []).probe(old())?.isHere == false)
}

/// Each tool words this differently, and some of them still report success.
@Test(arguments: [
    "ERROR: Could not connect to lockdownd: Mux error (-8)", "ERROR: Could not connect to lockdown, error code -8.",
    "Could not connect to lockdownd. Exiting.", "ERROR: Device 1 not found!",
])
func anUnreachableRouteFallsBackToTheCable(words: String) async throws {
    let battery = try plistText(["BatteryCurrentCapacity": 83])
    let runner = ToolRunner { tool, arguments in
        if arguments.contains("-n") { return result(words) }
        return tool == "ideviceinfo" ? result(battery) : result("Error: DeviceLocked")
    }
    let state = try #require(try await phones(runner).probe(old([.usb, .wifi])))
    #expect(state.batteryLevel == 83)
    #expect(state.isLocked == true)
}

@Test func appsBuiltForDevelopmentComeFirst() throws {
    let list: [[String: Any]] = [
        ["CFBundleIdentifier": "com.store.app", "CFBundleDisplayName": "A store app"],
        [
            "CFBundleIdentifier": "org.example.review.own", "CFBundleDisplayName": "Mine",
            "Entitlements": ["get-task-allow": true],
        ],
    ]
    let apps = try OlderApplePhones.apps(in: Data(try plistText(list).utf8))
    #expect(apps.map(\.name) == ["Mine", "A store app"])
    #expect(apps.map(\.isOwnBuild) == [true, false])
}

@Test func whatCantWorkIsSaidPlainlyAndNeverBlamedOnThePhone() throws {
    let phone = try old()
    for command in [DeviceCommand.openURL("https://example.com"), .setAppearance(.dark), .inspectUI, .restart] {
        let error = #expect(throws: DeviceFleetError.self) { try FleetValidation.validate(command, for: phone) }
        #expect(error?.code == "too_old")
        #expect(error?.localizedDescription.contains("Nothing is wrong with the phone") == true)
    }
    let missing = #expect(throws: DeviceFleetError.self) {
        try FleetValidation.validate(.launchApp(applicationIdentifier: "a.b"), for: phone)
    }
    #expect(missing?.code == MacFault.developerFilesMissing.rawValue)

    let checklist = DeviceSetupChecklist(device: phone)
    #expect(checklist.isSetUp)
    #expect(!checklist.canOpenAndCapture)
    #expect(checklist.action == nil)
    #expect(checklist.instructions.first?.contains("iOS 10.3") == true)
    #expect(DeviceSetupChecklist(device: try old(files: true)).canOpenAndCapture)
}

@Test func developerFilesAreUsedForOpeningAndScreenshots() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("10.3 (14E269)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for name in ["DeveloperDiskImage.dmg", "DeveloperDiskImage.dmg.signature"] {
        try Data().write(to: folder.appendingPathComponent(name))
    }
    let text = try plistText(details)
    let runner = ToolRunner { tool, arguments in
        tool == "ideviceinfo" ? result(text) : result(arguments.contains("list") ? "" : "Done.")
    }
    let route = phones(runner, files: [root])
    #expect(await route.discover(leavingOut: []).first?.capabilities.contains(.launchApp) == true)
    _ = try await route.execute(.launchApp(applicationIdentifier: "org.example.review.own"), on: old(files: true))
    let calls = await runner.calls.suffix(3)
    #expect(calls.first?.hasSuffix("-n list") == true)
    #expect(calls.dropFirst().first?.contains("-n mount \(folder.path)/DeveloperDiskImage.dmg") == true)
    #expect(calls.last == "idevicedebug -u \(udid) -n --detach run org.example.review.own")
}

@Test func theWrongKindOfAppIsRefusedBeforeItsCopied() async throws {
    let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).app")
    defer { try? FileManager.default.removeItem(at: app) }
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    try (["CFBundleExecutable": "Demo"] as NSDictionary).write(to: app.appendingPathComponent("Info.plist"))
    let install = DeviceCommand.installApp(
        AppArtifact(platform: .apple, path: app.path, applicationIdentifier: "org.example.review.demo"))

    let newer = ToolRunner { _, _ in result("arm64\n") }
    let error = await #expect(throws: DeviceFleetError.self) { try await phones(newer).execute(install, on: old()) }
    #expect(error?.code == "invalid_artifact")
    #expect(await newer.calls.count == 1)

    let right = ToolRunner { tool, _ in result(tool == "lipo" ? "armv7 arm64\n" : "Install: Complete") }
    _ = try await phones(right).execute(install, on: old())
    #expect(await right.calls.last == "ideviceinstaller -u \(udid) -n install \(app.path)")
}

@Test func anOldPhoneThatLeavesIsAwayAndStillPaired() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let store = DeviceInventoryStore(fileURL: file)
    let modern = FleetDevice(
        id: DeviceID(rawValue: "apple:modern"), nativeIdentifier: "modern", name: "Modern", model: "iPhone",
        platform: .apple, formFactor: .phone, osVersion: "26.4", connections: [.wifi], isPaired: true)
    var gone = modern
    gone.connections = []
    _ = try await store.reconcile(discovered: [modern, old(files: true)])
    // Only the old phone is listed: that says nothing about the modern one's pairing.
    var devices = try await store.reconcile(discovered: [old()])
    #expect(devices.first { $0.name == "Modern" }?.isPaired == true)
    #expect(devices.first { $0.name == "Old phone" }?.lacksDeveloperFiles == true)
    devices = try await store.reconcile(discovered: [gone])
    #expect(devices.first { $0.name == "Old phone" }?.setupStage == .away)
}

@Test func missingToolsAreTheMacsFault() async throws {
    let error = await #expect(throws: DeviceFleetError.self) {
        try await phones(ToolRunner { _, _ in result("") }, tools: nil).apps(on: old(), readingNames: true)
    }
    #expect(error?.code == MacFault.olderPhoneToolsMissing.rawValue)
}
