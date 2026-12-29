import Foundation
import Testing

@testable import DeviceFleetCore

private func phone(version: String? = "18.7.7") -> FleetDevice {
    FleetDevice(
        id: DeviceID(platform: .apple, nativeIdentifier: "U-XS"), nativeIdentifier: "U-XS", name: "demophone XS",
        model: "iPhone XS", platform: .apple, formFactor: .phone, osVersion: version, connections: [.wifi],
        capabilities: FleetDevice.baselineCapabilities(for: .apple), isPaired: true, isDeveloperModeEnabled: true,
        isEnrolled: true)
}

private let signing = AppleAutomationSigningConfiguration(
    teamIdentifier: "TEAM", updatedWDABundleIdentifier: "design.example.Helper",
    allowProvisioningDeviceRegistration: false)

@Test func theOlderDeviceListSeparatesCableAndWiFi() throws {
    let reply: [String: Any] = [
        "DeviceList": [
            ["Properties": ["SerialNumber": "A", "ConnectionType": "USB"]],
            ["Properties": ["SerialNumber": "A", "ConnectionType": "Network"]],
            ["Properties": ["ConnectionType": "USB"]],
        ]
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: reply, format: .xml, options: 0)
    #expect(
        SystemUsbmuxDeviceList.parse(data) == [
            UsbmuxDevice(udid: "A", connection: .usb), UsbmuxDevice(udid: "A", connection: .wifi),
        ])
    #expect(SystemUsbmuxDeviceList.parse(Data("no".utf8)) == nil)
    let request = try SystemUsbmuxDeviceList.request()
    #expect(Array(request.prefix(4)) == withUnsafeBytes(of: UInt32(request.count).littleEndian) { Array($0) })
}

@Test func aMissingDeviceListSaysNothingAboutAnyDevice() async {
    #expect(await SystemUsbmuxDeviceList(socketPath: "/nonexistent/usbmuxd").devices() == nil)
}

@Test func aHelperStartedByXcodeIsHandedToAppiumByAddress() throws {
    let url = try #require(AppleTunnel.helperURL(address: "2001:db8::1", port: 4_800))
    #expect(url.absoluteString == "http://[2001:db8::1]:4800")
    let capabilities = AppiumSessionManager.capabilities(
        for: phone(), automationIdentifier: "U-XS", automationPort: 4_800, secondaryPort: 4_801,
        appleSigning: signing, applePlatformVersion: nil, helperURL: url)
    #expect(capabilities["appium:webDriverAgentUrl"] as? String == "http://[2001:db8::1]:4800")
    // Appium can't ask a device it can't see for its version.
    #expect(capabilities["appium:platformVersion"] as? String == "18.7")
    #expect(capabilities["appium:wdaLocalPort"] == nil)
    #expect(capabilities["appium:mjpegServerPort"] == nil)
    #expect(capabilities["appium:xcodeOrgId"] == nil)
}

@Test func theTunnelAddressIsUsedOnlyWhileItIsOpen() {
    func answer(_ state: String) -> Data {
        Data(
            #"{"result":{"connectionProperties":{"tunnelState":"\#(state)","tunnelIPAddress":"2001:db8::1"}}}"#.utf8)
    }
    #expect(AppleTunnel.address(in: answer("connected")) == "2001:db8::1")
    #expect(AppleTunnel.address(in: answer("disconnected")) == nil)
}

@Test func anUnregisteredPhoneIsNeverAddedToTheAccountUnlessThatIsAllowed() {
    func arguments(_ allowed: Bool) -> [String] {
        var signing = signing
        signing.allowProvisioningDeviceRegistration = allowed
        return AppleHelperPlan(
            device: phone(), projectURL: URL(fileURLWithPath: "/p"), buildDirectory: URL(fileURLWithPath: "/b"),
            signing: signing, minimumVersion: "18.7", port: 4_800
        ).arguments
    }
    #expect(!arguments(false).contains { $0.hasPrefix("-allowProvisioning") })
    #expect(arguments(true).contains("-allowProvisioningDeviceRegistration"))
    #expect(arguments(false).contains("id=U-XS"))
    #expect(AppiumSessionManager.majorAndMinor(of: "18.7.7") == "18.7")
    #expect(AppiumSessionManager.majorAndMinor(of: "26") == "26.0")
}

@Test func xcodesOutputSaysWhoIsHoldingThingsUp() {
    let built = "** TEST BUILD SUCCEEDED **\n"
    let opened = built + "WebDriverAgentRunner-Runner[1216:74127] [Default] Running tests...\n"
    #expect(AppleHelperOutput.stage(of: built) == .building)
    #expect(AppleHelperOutput.stage(of: opened) == .waitingForDevice)
    #expect(AppleHelperOutput.stage(of: opened + "ServerURLHere->http://1.2.3.4:1<-ServerURLHere") == .ready)

    // As the tool prints it.
    let refused =
        opened
        + "WebDriverAgentRunner-Runner (1216) encountered an error (The test runner failed to initialize for UI "
        + "testing. (Underlying Error: Timed out while enabling automation mode.))\n** TEST EXECUTE FAILED **"
    let issue = AutomationIssue(AppleHelperOutput.failure(refused, deviceName: "demophone XS"))
    #expect(issue.deviceNeed == .enableUIAutomation)
    #expect(issue.detail?.contains("TEST BUILD SUCCEEDED") == false)

    let unsigned = "error: No profiles for 'x' were found\n** TEST BUILD FAILED **"
    #expect(AutomationIssue(AppleHelperOutput.failure(unsigned, deviceName: "x")).macFault == .buildFailed)
}

private actor WaitingManager: AutomationSessionManaging {
    var isWaiting = true
    func prepare(device: FleetDevice) async throws -> AppiumSession {
        while isWaiting { try await Task.sleep(for: .milliseconds(5)) }
        return AppiumSession(id: "s", serverURL: URL(string: "http://127.0.0.1:1")!)
    }
    func waitingOn(deviceID: DeviceID) -> DevicePrompt? { isWaiting ? .passcodeForFullControl : nil }
    func finish() { isWaiting = false }
    func probe(deviceID: DeviceID) -> Bool { true }
    func stop(deviceID: DeviceID) {}
    func stopAll() {}
}

@Test func theListAsksForThePasscodeWhileFullControlWaitsForIt() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("fleet-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let inventory = DeviceInventoryStore(fileURL: file)
    _ = try await inventory.update(phone())
    let manager = WaitingManager()
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory, discovery: CompositeDeviceDiscovery(sources: []), adapters: [],
        automationManager: manager)
    let start = Task { try await coordinator.prepareAutomation(deviceID: phone().id) }
    var status: String?
    for _ in 0..<300 {
        status = try await inventory.device(id: phone().id)?.shortStatus
        if status == DevicePrompt.passcodeForFullControl.message { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(status == "Enter its passcode to allow full control")
    await manager.finish()
    #expect(try await start.value.isAutomationReady)
    #expect(try await inventory.device(id: phone().id)?.liveState?.prompt == nil)
}
