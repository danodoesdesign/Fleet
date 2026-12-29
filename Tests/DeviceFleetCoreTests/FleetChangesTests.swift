import Foundation
import Testing
import os

@testable import DeviceFleetCore

private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("fleet-tests-\(UUID().uuidString)", isDirectory: true)
}

private func device(
    _ name: String = "demophone", platform: DevicePlatform = .apple, here: Bool = true
) -> FleetDevice {
    var device = FleetDevice(
        id: DeviceID(platform: platform, nativeIdentifier: name), nativeIdentifier: name, name: name, model: "Model",
        platform: platform, formFactor: .phone, connections: here ? [.wifi] : [],
        capabilities: FleetDevice.baselineCapabilities(for: platform), isPaired: true, isDeveloperModeEnabled: true,
        isEnrolled: true)
    device.recomputeReadiness()
    return device
}

/// Answers by what the arguments contain, and writes devicectl's JSON file when asked to.
private actor ScriptedRunner: CommandRunning {
    private let answer: @Sendable (CommandInvocation) -> (Int32, String)
    private(set) var calls: [CommandInvocation] = []
    init(_ answer: @escaping @Sendable (CommandInvocation) -> (Int32, String)) { self.answer = answer }
    func run(_ command: CommandInvocation) async throws -> CommandResult {
        calls.append(command)
        let (code, text) = answer(command)
        if let index = command.arguments.firstIndex(of: "--json-output") {
            try Data(text.utf8).write(to: URL(fileURLWithPath: command.arguments[index + 1]))
        }
        return CommandResult(exitCode: code, standardOutput: Data(text.utf8))
    }
}

private struct FixedProbe: DeviceStateProbing {
    let answer: @Sendable () -> DeviceLiveState?
    func probe(_ device: FleetDevice) async -> DeviceLiveState? { answer() }
}

private actor ChangingSource: DeviceDiscovering {
    nonisolated let platform: DevicePlatform
    var devices: [FleetDevice]
    init(_ platform: DevicePlatform, _ devices: [FleetDevice]) { self.platform = platform; self.devices = devices }
    func set(_ devices: [FleetDevice]) { self.devices = devices }
    func discover() async throws -> [FleetDevice] { devices }
    func discover(only platform: DevicePlatform) async throws -> [FleetDevice]? {
        platform == self.platform ? devices : []
    }
}

private struct SlowAdapter: DeviceAdapting {
    let platform = DevicePlatform.android
    func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        try await Task.sleep(for: .seconds(20))
        return DeviceCommandOutput(message: "done")
    }
}

// MARK: Finding Node and naming faults

@Test func nodeSearchSkipsOldOnesAndUsesTheFirstThatAppiumAccepts() async throws {
    let old = URL(fileURLWithPath: "/a/bin/node"), good = URL(fileURLWithPath: "/b/bin/node")
    let runner = ScriptedRunner { $0.executableURL == old ? (0, "v18.20.0\n") : (0, "v22.23.1\n") }
    #expect(try await NodeRuntimeLocator(runner: runner, candidates: [old, good]).nodeDirectory().path == "/b/bin")
    await #expect {
        try await NodeRuntimeLocator(runner: runner, candidates: [old]).nodeDirectory()
    } throws: { AutomationIssue($0).macFault == .nodeTooOld && $0.localizedDescription.contains("v18.20.0") }
    await #expect {
        try await NodeRuntimeLocator(runner: runner, candidates: []).nodeDirectory()
    } throws: { AutomationIssue($0).macFault == .nodeMissing }
}

@Test(arguments: [
    ("v20.18.9", false), ("v20.19.0", true), ("v21.9.0", false), ("v22.11.0", false), ("v22.12.0", true),
    ("v23.5.0", false), ("v24.0.0", true), ("nonsense", false),
])
func nodeVersionsFollowAppiumsRule(version: String, supported: Bool) {
    #expect(NodeRuntimeLocator.isSupported(version) == supported)
}

@Test func nodeIsFoundInAHomeFolderWithTheBarePathAnAppGets() throws {
    let home = scratch()
    defer { try? FileManager.default.removeItem(at: home) }
    let bin = home.appendingPathComponent(".nvm/versions/node/v24.1.0/bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let node = bin.appendingPathComponent("node")
    try Data().write(to: node)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: node.path)
    let found = NodeRuntimeLocator.installedCandidates(environment: ["PATH": "/usr/bin:/bin"], homeDirectory: home)
    #expect(found.contains { $0.path == node.path })
}

@Test func faultsAreBlamedOnTheSideTheyCameFrom() {
    let start = AutomationFailureClassifier.serverStartFailure(output: "env: node: No such file or directory\n")
    #expect(AutomationIssue(start).cause == .mac)
    #expect(AutomationIssue(start).macFault == .nodeMissing)
    #expect(AutomationIssue(start).detail == "env: node: No such file or directory")

    let locked = AutomationFailureClassifier.sessionFailure("Unlock demoduo to Continue", deviceName: "demoduo")
    #expect(AutomationIssue(locked).deviceNeed == .unlock)
    let build = AutomationFailureClassifier.sessionFailure("xcodebuild failed with code 65", deviceName: "x")
    #expect(AutomationIssue(build).cause == .mac)

    let strange = AutomationFailureClassifier.sessionFailure("Something nobody has seen", deviceName: "x")
    #expect(AutomationIssue(strange).cause == .unknown)
    #expect(AutomationIssue(strange).detail?.contains("Something nobody has seen") == true)
}

@Test func aMacFaultLeavesTheDeviceUsable() {
    var phone = device()
    phone.automationIssue = AutomationIssue(DeviceFleetError.macFault(.nodeMissing, detail: nil))
    phone.recomputeReadiness()
    #expect(phone.readiness == .online)
    let checklist = DeviceSetupChecklist(device: phone)
    #expect(checklist.canOpenAndCapture)
    #expect(!checklist.hasFullControl)
    #expect(checklist.title == "This one is your Mac, not the phone")
    #expect(checklist.action == .fixMac)
}

// MARK: Locked and quiet devices

private let lockedRecord = """
    {"result":{"devices":[{"identifier":"X","hardwareProperties":{"deviceType":"iPhone","udid":"U-14","platform":"iOS"},
    "deviceProperties":{"name":"demophone 14pro"},
    "connectionProperties":{"pairingState":"paired","transportType":"localNetwork","tunnelState":"disconnected"}},
    {"identifier":"S","hardwareProperties":{"deviceType":"iPhone","udid":"U-S","reality":"simulated"},
    "deviceProperties":{"name":"Simulator"},"connectionProperties":{}}]}}
    """

@Test func aLockedPhoneThatLeavesOutDetailsStaysInTheList() throws {
    let found = try AppleDeviceDiscovery.parse(Data(lockedRecord.utf8))
    #expect(found.map(\.name) == ["demophone 14pro"])
    #expect(found.first?.isPaired == true)
}

@Test func aPhoneOutOfReachKeepsItsLastDateAndAUsefulName() throws {
    let json = """
        {"result":{"devices":[{"hardwareProperties":{"deviceType":"iPhone","udid":"U-15","reality":"physical",
        "marketingName":"iPhone 15 Pro"},"deviceProperties":{"name":"iPhone","developerModeStatus":"disabled"},
        "connectionProperties":{"pairingState":"paired","tunnelState":"unavailable",
        "lastConnectionDate":"2026-10-19T03:29:00.000Z"}}]}}
        """
    let phone = try #require(try AppleDeviceDiscovery.parse(Data(json.utf8)).first)
    #expect(phone.name == "iPhone 15 Pro")
    #expect(phone.lastConnection == Date(timeIntervalSince1970: 1_792_380_540))
    #expect(phone.shortStatus.hasPrefix("Last here "))
}

@Test func aPhoneThatStopsAnsweringIsNotCalledReady() {
    var phone = device()
    phone.apply(DeviceLiveState(isHere: false))
    #expect(phone.isAway)
    #expect(phone.setupStage == .away)
}

@Test func lockStateAnswersAreReadCorrectly() {
    let locked = #"{"result":null,"error":{"code":10003,"userInfo":{"NSUnderlyingError":{"error":{"code":1016}}}}}"#
    let state = AppleDeviceStateProbe.parse(Data(locked.utf8))
    #expect(state?.isHere == true && state?.isLocked == true && state?.hidesDetailsUntilUnlocked == true)
    #expect(AppleDeviceStateProbe.parse(Data(#"{"result":null,"error":{"code":4016}}"#.utf8))?.isHere == false)
    #expect(AppleDeviceStateProbe.parse(Data(#"{"result":{"passcodeRequired":false}}"#.utf8))?.isLocked == false)
    #expect(AppleDeviceStateProbe.parse(Data("rubbish".utf8)) == nil)
}

@Test func androidAnswersGiveBatteryLockAndPrompts() {
    let state = AndroidDeviceStateProbe.parse(
        """
          level: 83
         User "Owner" (id=0, flags=0x4c13) (current): trusted=0, deviceLocked=1
          mCurrentFocus=Window{1 u0 com.google.android.packageinstaller/com.android.packageinstaller.InstallActivity}
        """)
    #expect(state.batteryLevel == 83)
    #expect(state.isLocked == true)
    #expect(state.prompt?.message == "It’s asking whether to install an app")
}

@Test func devicesMissingFromAWorkingListNeedPairingAndAnEmptyListProvesNothing() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await store.reconcile(discovered: [device("known"), device("mini")])
    _ = try await store.reconcile(discovered: [])
    #expect(try await store.device(id: device("mini").id)?.setupStage == .away)
    _ = try await store.reconcile(discovered: [device("known")])
    let mini = try #require(try await store.device(id: device("mini").id))
    #expect(mini.setupStage == .unpaired)
    #expect(mini.isEnrolled)
    #expect(mini.shortStatus == "Pair it with a cable")
}

@Test func listingOnePlatformLeavesTheOtherAlone() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let phone = device(), pixel = device("pixel", platform: .android)
    let store = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await store.reconcile(discovered: [phone, pixel])
    _ = try await store.reconcile(discovered: [phone], only: .apple)
    #expect(try await store.device(id: pixel.id)?.isReachable == true)

    let runner = ScriptedRunner { _ in (0, "List of devices attached\n") }
    let android = AndroidDeviceDiscovery(runner: runner, adbURL: URL(fileURLWithPath: "/adb"))
    let both = CompositeDeviceDiscovery(sources: [ChangingSource(.apple, [phone]), android])
    #expect(try await both.discover(only: .apple)?.map(\.id) == [phone.id])
    #expect(await runner.calls.isEmpty)
}

@Test func anInventoryFromTheInstalledVersionStillLoads() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("inventory.json")
    let old = """
        {"schemaVersion":1,"devices":[{"id":"apple:D","nativeIdentifier":"D","name":"demoduo","model":"iPhone Duo",
        "platform":"apple","formFactor":"phone","architectures":["arm64e"],"connections":["wifi"],"readiness":"needsAttention",
        "statusDetail":"Automation failed: Appium exited before becoming ready","capabilities":["openURL"],
        "isPaired":true,"isDeveloperModeEnabled":true,"isAutomationReady":false,"isEnrolled":true}]}
        """
    try Data(old.utf8).write(to: file)
    let duo = try #require(try await DeviceInventoryStore(fileURL: file).devices().first)
    #expect(duo.isEnrolled)
    #expect(duo.name == "demoduo")
}

// MARK: Checklist

@Test func checklistShowsOnlyTheNextStep() {
    var phone = device()
    phone.isEnrolled = false
    func current() -> [DeviceSetupChecklist.StepID] {
        DeviceSetupChecklist(device: phone).steps.filter { $0.state == .current }.map(\.id)
    }
    phone.isPaired = false
    phone.connections = []
    #expect(current() == [.paired])
    phone.isPaired = true
    #expect(current() == [.reachable])
    phone.connections = [.wifi]
    phone.isDeveloperModeEnabled = false
    phone.liveState = DeviceLiveState(isHere: true, isLocked: true, hidesDetailsUntilUnlocked: true)
    #expect(current() == [.unlocked])
    phone.liveState = DeviceLiveState(isHere: true, isLocked: false, isDeveloperModeOn: false)
    #expect(current() == [.developerMode])
    phone.isDeveloperModeEnabled = true
    phone.liveState = DeviceLiveState(isHere: true, isLocked: false, isDeveloperModeOn: true)
    #expect(current() == [.basics])
    phone.isEnrolled = true
    #expect(current() == [.fullControl])
}

@Test func developerModeIsNeverBlamedWhileThePhoneIsLocked() {
    var phone = device()
    phone.isDeveloperModeEnabled = false
    phone.liveState = DeviceLiveState(isHere: true, isLocked: true, isDeveloperModeOn: nil)
    #expect(phone.setupStage == .locked)
}

@Test func continuingSetupAddsTheDeviceOnceEverythingElseIsDone() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    var phone = device()
    phone.isEnrolled = false
    let source = ChangingSource(.apple, [phone])
    let coordinator = DeviceFleetCoordinator(
        inventory: DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json")),
        discovery: source, adapters: [],
        services: DeviceFleetServices(stateProbe: FixedProbe { DeviceLiveState(isHere: true, isLocked: false) }))
    _ = try await coordinator.discover()
    let looked = try await coordinator.setupChecklist(deviceID: phone.id)
    #expect(looked.steps.first { $0.state == .current }?.id == .basics)
    #expect(try await coordinator.snapshotDevices().first?.isEnrolled == false)
    #expect(try await coordinator.continueSetup(deviceID: phone.id).canOpenAndCapture)
    #expect(try await coordinator.snapshotDevices().first?.isEnrolled == true)
}

/// What adb says about one plugged-in phone, using the real discovery and state check.
private enum FakeADB {
    case pluggedIn
    case unplugged
    case broken

    func answer(_ command: CommandInvocation) -> (Int32, String) {
        let arguments = command.arguments.joined(separator: " ")
        if self == .broken { return (1, "") }
        if arguments == "devices -l" {
            let line = "SAMPLE0001 device usb:1-2 product:redfin model:Pixel_5 device:redfin transport_id:5\n"
            return (0, "List of devices attached\n" + (self == .pluggedIn ? line : ""))
        }
        guard self == .pluggedIn else { return (1, "") }
        if arguments.hasSuffix("getprop") {
            return (0, "[ro.serialno]: [SAMPLE0001]\n[ro.product.model]: [Pixel 5]\n")
        }
        return (0, "  level: 80\n")
    }
}

private struct ChecklistChange {
    let before: DeviceSetupChecklist
    let after: DeviceSetupChecklist
    let pixel: FleetDevice
}

/// The checklist before and after adb's answer changes from "plugged in".
private func checklistChange(whenADBBecomes later: FakeADB) async throws -> ChecklistChange {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let adb = OSAllocatedUnfairLock(initialState: FakeADB.pluggedIn)
    let runner = ScriptedRunner { command in
        let state = adb.withLock { $0 }
        return state.answer(command)
    }
    let adbURL = URL(fileURLWithPath: "/adb")
    let coordinator = DeviceFleetCoordinator(
        inventory: DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json")),
        discovery: CompositeDeviceDiscovery(sources: [
            ChangingSource(.apple, [device()]), AndroidDeviceDiscovery(runner: runner, adbURL: adbURL),
        ]), adapters: [],
        services: DeviceFleetServices(stateProbe: AndroidDeviceStateProbe(runner: runner, adbURL: adbURL)))
    let pixel = try #require(try await coordinator.discover().first { $0.platform == .android })
    _ = try await coordinator.enroll(deviceID: pixel.id)
    let before = try await coordinator.setupChecklist(deviceID: pixel.id)
    adb.withLock { $0 = later }
    let after = try await coordinator.setupChecklist(deviceID: pixel.id)
    let devices = try await coordinator.snapshotDevices()
    #expect(devices.first { $0.platform == .apple }?.isReachable == true)
    return ChecklistChange(
        before: before, after: after, pixel: try #require(devices.first { $0.id == pixel.id }))
}

@Test func unpluggingTheOnlyAndroidPhoneTakesItAwayInTheChecklist() async throws {
    let change = try await checklistChange(whenADBBecomes: .unplugged)
    #expect(change.before.canOpenAndCapture)
    #expect(!change.after.canOpenAndCapture)
    #expect(change.after.steps.first { $0.state == .current }?.id == .reachable)
    #expect(!change.pixel.isReachable)
    #expect(change.pixel.setupStage == .away)
    #expect(change.pixel.isEnrolled)
}

@Test func aSearchThatFailsDoesNotTakeThePhoneAway() async throws {
    let change = try await checklistChange(whenADBBecomes: .broken)
    #expect(change.before.canOpenAndCapture)
    #expect(change.after.canOpenAndCapture)
    #expect(change.pixel.isReachable)
}

// MARK: Apps and actions

@Test func appleAppsPutOwnBuildsFirstAndLeaveOutMachinery() throws {
    let json = """
        {"result":{"apps":[
        {"bundleIdentifier":"com.example.maps","name":"Maps","removable":true,"builtByDeveloper":false},
        {"bundleIdentifier":"org.example.review.zed","name":"Zed","removable":true,"builtByDeveloper":true},
        {"bundleIdentifier":"org.example.review.DeviceFleet.WebDriverAgentRunner.xctrunner","name":"WDA","removable":true},
        {"bundleIdentifier":"com.apple.Preferences","name":"Settings","removable":false},
        {"bundleIdentifier":"com.apple.machinery","name":"Machinery","removable":false}]}}
        """
    #expect(try AppleInstalledAppLister.parse(Data(json.utf8)).map(\.name) == ["Zed", "Maps", "Settings"])
}

@Test func androidAppNamesAreReadOncePerVersionThenRemembered() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let list = """
        2 activities found:
        org.example.review.storage_battery/.MainActivity
        com.android.chrome/com.google.android.apps.chrome.Main
        package:org.example.review.storage_battery versionCode:7  installer=null
        package:com.android.chrome versionCode:9  installer=com.android.vending
        ---
        package:org.example.review.storage_battery
        """
    let runner = ScriptedRunner { call in
        let text = call.arguments.joined(separator: " ")
        if text.contains("query-activities") { return (0, list) }
        if text.contains("pm path") { return (0, "package:/data/app/x/base.apk\n") }
        if text.contains("unzip") { return (0, "bytes") }
        if text.contains("badging") { return (1, "application-label:'Storage battery'\n") }
        return (0, "")
    }
    let cache = root.appendingPathComponent("names.json")
    func lister() -> AndroidInstalledAppLister {
        AndroidInstalledAppLister(
            runner: runner, adbURL: URL(fileURLWithPath: "/adb"), aapt2URL: URL(fileURLWithPath: "/aapt2"),
            cacheURL: cache)
    }
    let pixel = device("pixel", platform: .android)
    let quick = try await lister().apps(on: pixel, readingNames: false)
    #expect(quick.first?.identifier == "org.example.review.storage_battery")
    #expect(quick.first?.isOwnBuild == true)
    #expect(quick.allSatisfy { !$0.hasProperName })
    let named = try await lister().apps(on: pixel, readingNames: true)
    #expect(named.allSatisfy { $0.hasProperName })
    let before = await runner.calls.count
    let again = try await lister().apps(on: pixel, readingNames: true)
    #expect(again == named)
    #expect(await runner.calls.count == before + 1)
}

@Test func actionsSurviveARestartAndDoNotDouble() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("actions.json")
    let store = DeviceActionStore(fileURL: file)
    let phone = device().id
    let first = try await store.add(DeviceAction(deviceID: phone, appIdentifier: "a.b", appName: "One"))
    let again = try await store.add(DeviceAction(deviceID: phone, appIdentifier: "a.b", appName: "Renamed"))
    #expect(again.id == first.id)
    let reopened = DeviceActionStore(fileURL: file)
    #expect(try await reopened.actions().map(\.appName) == ["Renamed"])
    try await reopened.remove(id: first.id)
    #expect(try await DeviceActionStore(fileURL: file).actions().isEmpty)
}

@Test func shortNamesNeedToBeClear() throws {
    let devices = [device("demoduo"), device("demophone 14pro"), device("demophone XS")]
    #expect(try DeviceNameResolver.resolve("duo", in: devices) == devices[0].id)
    #expect(try DeviceNameResolver.resolve("Demophone-14Pro", in: devices) == devices[1].id)
    #expect(throws: DeviceFleetError.self) { try DeviceNameResolver.resolve("demophone", in: devices) }
    #expect(throws: DeviceFleetError.self) { try DeviceNameResolver.resolve("nothing", in: devices) }
}

@Test func aQuestionOnThePhoneShowsOnTheJobWaitingBehindIt() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let pixel = device("pixel", platform: .android)
    let prompt = DevicePrompt(message: "Play Protect is asking about an app", isConfirmed: true)
    let coordinator = DeviceFleetCoordinator(
        inventory: DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json")),
        discovery: ChangingSource(.android, [pixel]), adapters: [SlowAdapter()],
        services: DeviceFleetServices(
            stateProbe: FixedProbe { DeviceLiveState(isHere: true, prompt: prompt) },
            promptCheckInterval: .milliseconds(10)))
    _ = try await coordinator.discover()
    let job = try await coordinator.submit(
        FleetJobRequest(target: .devices([pixel.id]), command: .openURL("https://example.com"), owner: "t"))
    var seen: DevicePrompt?
    for _ in 0..<200 where seen == nil {
        try await Task.sleep(for: .milliseconds(10))
        seen = try await coordinator.job(id: job.id).results.first?.waitingOn
    }
    #expect(seen == prompt)
    try await coordinator.cancelJob(id: job.id)
}

@Test func listingDevicesForAnAgentReadsTheirCurrentState() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    var phone = device("phone")
    phone.isEnrolled = true
    let store = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await store.reconcile(discovered: [phone])
    _ = try await store.update(phone)
    let coordinator = DeviceFleetCoordinator(
        inventory: store, discovery: ChangingSource(.apple, [phone]), adapters: [],
        services: DeviceFleetServices(
            stateProbe: FixedProbe { DeviceLiveState(isHere: true, isLocked: false, batteryLevel: 24) }))
    // No menu open, so nothing has asked the phone yet.
    #expect(try await coordinator.snapshotDevices().first?.liveState?.batteryLevel == nil)
    await coordinator.refreshStates()
    #expect(try await coordinator.snapshotDevices().first?.liveState?.batteryLevel == 24)
}

@Test func anIPhoneOnAutomaticCanStillBeSwitched() {
    let automatic = AppiumClient.applePreferences(style: "automatic")
    #expect(automatic.isAppearanceAutomatic == true)
    #expect(automatic.appearance == nil)
    #expect(automatic.canSetAppearance)
    #expect(automatic.appearanceAvailability == .available)
    #expect(AppiumClient.applePreferences(style: "dark").isAppearanceAutomatic == nil)
    #expect(AppiumClient.applePreferences(style: "unknown").appearanceAvailability == .unknown)
}
