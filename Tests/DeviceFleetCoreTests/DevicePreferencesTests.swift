import Foundation
import Testing

@testable import DeviceFleetCore

@Test func appearanceReadsEffectiveAndroidConfigurationInsteadOfAutomaticPolicy() {
    #expect(AndroidDeviceAdapter.parseCurrentAppearance("mNightMode=0 mCurUiMode=0x21") == .dark)
    #expect(AndroidDeviceAdapter.parseCurrentAppearance("mNightMode=2 mCurUiMode=0x11") == .light)
    #expect(AndroidDeviceAdapter.parseCurrentAppearance("mNightMode=2") == nil)
    #expect(AndroidDeviceAdapter.parseCurrentAppearance("mCurUiMode=0x01") == nil)
    #expect(AndroidDeviceAdapter.parseCurrentAppearance("mCurUiMode=0x21 mSetUiMode=0x11") == .light)
}

@Test func androidReadsActualPreferencesAndKeepsUnknownValuesUnknown() async throws {
    let runner = PreferencesRunner(responses: ["mCurUiMode=0x21", "null"])
    let output = try await preferencesAdapter(runner).execute(.readPreferences, on: preferencesDevice(.android))
    #expect(output.preferences?.appearance == .dark)
    #expect(output.preferences?.canSetAppearance == true)
    #expect(output.preferences?.textScale == nil)
    #expect(output.preferences?.canSetTextSize == false)
    #expect(output.preferences?.appearanceAvailability == .available)
    #expect(output.preferences?.textSizeAvailability == .unknown)
    #expect(
        await runner.calls.contains { $0.suffix(5) == ["--user", "current", "get", "system", "font_scale"].suffix(5) })
}

@Test func androidPreferenceReadFailureDoesNotInventState() async throws {
    let runner = PreferencesRunner(responses: [])
    let output = try await preferencesAdapter(runner).execute(.readPreferences, on: preferencesDevice(.android))
    #expect(output.preferences?.appearance == nil)
    #expect(output.preferences?.textScale == nil)
    #expect(output.preferences?.canSetAppearance == false)
    #expect(output.preferences?.canSetTextSize == false)
    #expect(output.preferences?.appearanceAvailability == .unknown)
    #expect(output.preferences?.textSizeAvailability == .unknown)
}

@Test func androidAppearanceRequiresReadbackEvenWhenShellWriteSucceeds() async throws {
    let runner = PreferencesRunner(responses: ["", "mCurUiMode=0x11", "1.0"])
    await #expect(throws: DeviceFleetError.self) {
        try await preferencesAdapter(runner).execute(.setAppearance(.dark), on: preferencesDevice(.android))
    }
}

@Test func androidAppearanceReturnsObservedSettings() async throws {
    let runner = PreferencesRunner(responses: ["", "mCurUiMode=0x21", "1.15"])
    let output = try await preferencesAdapter(runner).execute(.setAppearance(.dark), on: preferencesDevice(.android))
    #expect(output.preferences?.appearance == .dark)
    #expect(output.preferences?.textScale == 1.15)
    #expect(await runner.calls.first == ["-s", "test-endpoint", "shell", "cmd", "uimode", "night", "yes"])
}

@Test func androidTextSizeAdjustmentUsesEachDevicesOwnScaleAndCurrentUser() async throws {
    let runner = PreferencesRunner(responses: ["mCurUiMode=0x11", "1.15", "", "mCurUiMode=0x11", "1.25"])
    let output = try await preferencesAdapter(runner).execute(.adjustTextSize(.larger), on: preferencesDevice(.android))
    #expect(output.preferences?.textScale == 1.25)
    #expect(
        await runner.calls[2] == [
            "-s", "test-endpoint", "shell", "settings", "--user", "current", "put", "system", "font_scale", "1.25",
        ])
}

@Test func androidTextSizeRejectsUnconfirmedAndInvalidWrites() async throws {
    let runner = PreferencesRunner(responses: ["", "mCurUiMode=0x11", "1.0"])
    await #expect(throws: DeviceFleetError.self) {
        try await preferencesAdapter(runner).execute(.setTextScale(1.2), on: preferencesDevice(.android))
    }
    let untouched = PreferencesRunner(responses: [])
    for invalid in [Double.nan, Double.infinity, 0.1, 3.0] {
        await #expect(throws: DeviceFleetError.self) {
            try await preferencesAdapter(untouched).execute(.setTextScale(invalid), on: preferencesDevice(.android))
        }
    }
    #expect(await untouched.calls.isEmpty)
}

@Test func appleAppearanceUsesRealDeviceMobileCommandsAndReadback() async throws {
    let http = PreferencesHTTP(values: [#"{"style":"light"}"#, "null", #"{"style":"dark"}"#])
    let client = await preferencesAppium(http)
    let output = try await client.execute(.setAppearance(.dark), on: preferencesDevice(.apple))
    #expect(output.preferences?.appearance == .dark)
    #expect(output.preferences?.canSetTextSize == false)
    let scripts = await http.scripts
    #expect(scripts == ["mobile: getAppearance", "mobile: setAppearance", "mobile: getAppearance"])
}

@Test func appleUnsupportedAppearanceStaysUnknownAndDoesNotWrite() async throws {
    let http = PreferencesHTTP(values: [#"{"style":"unsupported"}"#, #"{"style":"unsupported"}"#])
    let client = await preferencesAppium(http)
    let output = try await client.execute(.readPreferences, on: preferencesDevice(.apple))
    #expect(output.preferences?.appearance == nil)
    #expect(output.preferences?.canSetAppearance == false)
    #expect(output.preferences?.appearanceAvailability == .unsupported)
    #expect(output.preferences?.textSizeAvailability == .unsupported)
    await #expect(throws: DeviceFleetError.self) {
        try await client.execute(.setAppearance(.dark), on: preferencesDevice(.apple))
    }
    #expect(await http.scripts == ["mobile: getAppearance", "mobile: getAppearance"])
}

@Test func physicalAppleTextSizeIsUnsupportedWithoutSendingSimulatorCommands() async throws {
    let http = PreferencesHTTP(values: [])
    let client = await preferencesAppium(http)
    await #expect(throws: DeviceFleetError.self) {
        try await client.execute(.adjustTextSize(.larger), on: preferencesDevice(.apple))
    }
    #expect(await http.scripts.isEmpty)
    #expect(!FleetDevice.baselineCapabilities(for: .apple).contains(.setTextSize))
    #expect(FleetDevice.baselineCapabilities(for: .android).contains(.setTextSize))
    #expect(DeviceCommand.readPreferences.requiresAutomation(on: .apple))
    #expect(!DeviceCommand.readPreferences.requiresAutomation(on: .android))
}

@Test func preferenceOutputRetainsBackwardCompatibleDecoding() throws {
    let legacy = try JSONDecoder().decode(DeviceCommandOutput.self, from: Data(#"{"message":"Done"}"#.utf8))
    #expect(legacy.preferences == nil)
    let current = DeviceCommandOutput(
        message: "Read", preferences: DevicePreferences(appearance: .dark, textScale: 1.2))
    #expect(try JSONDecoder().decode(DeviceCommandOutput.self, from: JSONEncoder().encode(current)) == current)
}

private func preferencesDevice(_ platform: DevicePlatform) -> FleetDevice {
    FleetDevice(
        id: DeviceID(platform: platform, nativeIdentifier: "test"), nativeIdentifier: "test-endpoint", name: "Test",
        model: "Test", platform: platform, formFactor: .phone, connections: [.wifi],
        capabilities: FleetDevice.baselineCapabilities(for: platform), isPaired: true, isDeveloperModeEnabled: true,
        isAutomationReady: true, isEnrolled: true)
}

private func preferencesAdapter(_ runner: PreferencesRunner) -> AndroidDeviceAdapter {
    AndroidDeviceAdapter(
        runner: runner, appium: AppiumClient(sessions: AppiumSessionStore()), adbURL: URL(fileURLWithPath: "/test/adb"))
}

private func preferencesAppium(_ http: PreferencesHTTP) async -> AppiumClient {
    let sessions = AppiumSessionStore()
    await sessions.register(
        AppiumSession(id: "test", serverURL: URL(string: "http://127.0.0.1:1234")!), for: preferencesDevice(.apple).id)
    return AppiumClient(http: http, sessions: sessions)
}

private actor PreferencesRunner: CommandRunning {
    var responses: [String]
    var calls: [[String]] = []
    init(responses: [String]) { self.responses = responses }
    func run(_ command: CommandInvocation) async throws -> CommandResult {
        calls.append(command.arguments)
        guard !responses.isEmpty else { throw DeviceFleetError.transport("Fixture unavailable") }
        return CommandResult(exitCode: 0, standardOutput: Data(responses.removeFirst().utf8))
    }
}

private actor PreferencesHTTP: HTTPRequestSending {
    var values: [String]
    var scripts: [String] = []
    init(values: [String]) { self.values = values }
    func send(method: String, url: URL, body: Data?) async throws -> HTTPResponse {
        let object = try JSONSerialization.jsonObject(with: body ?? Data()) as? [String: Any]
        scripts.append(object?["script"] as? String ?? "missing")
        guard !values.isEmpty else { throw DeviceFleetError.transport("Fixture unavailable") }
        return HTTPResponse(statusCode: 200, data: Data("{\"value\":\(values.removeFirst())}".utf8))
    }
}

@Test func androidRestoresAutomaticPolicyWithoutAssumingEffectiveLightMode() async throws {
    #expect(AndroidDeviceAdapter.parseNightMode("mNightMode=0 mCurUiMode=0x21") == .automatic)
    #expect(AndroidDeviceAdapter.parseNightMode("mNightMode=3 (custom) mCurUiMode=0x11") == .custom)
    #expect(AndroidDeviceAdapter.parseNightMode("mNightMode=3 (custom_bedtime)") == .customBedtime)
    #expect(AndroidDeviceAdapter.parseNightMode("mNightMode=3 (custom_schedule)") == .customSchedule)
    #expect(AndroidDeviceAdapter.parseNightMode("mNightMode=3") == nil)
    let runner = PreferencesRunner(responses: ["", "mNightMode=0 mCurUiMode=0x21", "1.0"])
    let output = try await preferencesAdapter(runner).execute(
        .setAndroidNightMode(.automatic), on: preferencesDevice(.android))
    #expect(output.preferences?.androidNightMode == .automatic)
    #expect(output.preferences?.appearance == .dark)
    #expect(await runner.calls.first == ["-s", "test-endpoint", "shell", "cmd", "uimode", "night", "auto"])
}

@Test func androidTextSizeAdjustmentClampsAndDoesNotJumpFromUnsupportedScales() async throws {
    let runner = PreferencesRunner(responses: ["mCurUiMode=0x11", "1.95", "", "mCurUiMode=0x11", "2.0"])
    let output = try await preferencesAdapter(runner).execute(.adjustTextSize(.larger), on: preferencesDevice(.android))
    #expect(output.preferences?.textScale == 2)
    let unsupported = PreferencesRunner(responses: ["mCurUiMode=0x11", "3.0"])
    await #expect(throws: DeviceFleetError.self) {
        try await preferencesAdapter(unsupported).execute(.adjustTextSize(.smaller), on: preferencesDevice(.android))
    }
    #expect(await unsupported.calls.count == 2)
}

@Test func androidNightPolicyRejectsAppleBeforeDispatch() {
    #expect(throws: DeviceFleetError.invalidDevice("Android night-mode policy applies only to Android devices")) {
        try FleetValidation.validate(.setAndroidNightMode(.automatic), for: preferencesDevice(.apple))
    }
}

@Test func androidPartialPreferenceReadFailurePreservesTheOtherMetric() async throws {
    let runner = PartialPreferencesRunner()
    let adapter = AndroidDeviceAdapter(
        runner: runner, appium: AppiumClient(sessions: AppiumSessionStore()), adbURL: URL(fileURLWithPath: "/test/adb"))
    let output = try await adapter.execute(.readPreferences, on: preferencesDevice(.android))
    #expect(output.preferences?.appearance == nil)
    #expect(output.preferences?.appearanceAvailability == .unknown)
    #expect(output.preferences?.canSetAppearance == false)
    #expect(output.preferences?.textScale == 1.15)
    #expect(output.preferences?.textSizeAvailability == .available)
    #expect(output.preferences?.canSetTextSize == true)
    let textFailure = PreferencesRunner(responses: ["mCurUiMode=0x21"])
    let partial = try await preferencesAdapter(textFailure).execute(.readPreferences, on: preferencesDevice(.android))
    #expect(partial.preferences?.appearance == .dark)
    #expect(partial.preferences?.appearanceAvailability == .available)
    #expect(partial.preferences?.canSetAppearance == true)
    #expect(partial.preferences?.textSizeAvailability == .unknown)
    #expect(partial.preferences?.canSetTextSize == false)
}

@Test func preferenceAvailabilityDecodesOlderPayloadsWithoutClaimingUnsupported() throws {
    let decoder = JSONDecoder()
    let unknown = try decoder.decode(
        DevicePreferences.self, from: Data(#"{"canSetAppearance":false,"canSetTextSize":false}"#.utf8))
    #expect(unknown.appearanceAvailability == .unknown)
    #expect(unknown.textSizeAvailability == .unknown)
    let known = try decoder.decode(
        DevicePreferences.self,
        from: Data(#"{"appearance":"dark","textScale":1.2,"canSetAppearance":true,"canSetTextSize":true}"#.utf8))
    #expect(known.appearanceAvailability == .available)
    #expect(known.textSizeAvailability == .available)
    #expect(try decoder.decode(DevicePreferences.self, from: JSONEncoder().encode(known)) == known)
}

private actor PartialPreferencesRunner: CommandRunning {
    func run(_ command: CommandInvocation) async throws -> CommandResult {
        if command.arguments.contains("dumpsys") { throw DeviceFleetError.transport("Temporarily unavailable") }
        return CommandResult(exitCode: 0, standardOutput: Data("1.15".utf8))
    }
}

@Test func volumeParsesOnlyValidObservedRange() {
    let parsed = AndroidDeviceAdapter.parseMediaVolume("[V] volume is 5 in range [0..15]")
    #expect(parsed?.current == 5)
    #expect(parsed?.maximum == 15)
    for invalid in ["volume is 99 in range [0..15]", "volume is 5 in range [7..2]", "volume is 2", "Permission denied"]
    {
        #expect(AndroidDeviceAdapter.parseMediaVolume(invalid) == nil)
    }
}

@Test func androidVolumeVerifiesMediaStreamChangeAndDoesNotClaimBlockedSuccess() async throws {
    let runner = PreferencesRunner(responses: ["volume is 5 in range [0..15]", "", "volume is 6 in range [0..15]"])
    let output = try await preferencesAdapter(runner).execute(.adjustVolume(.increase), on: preferencesDevice(.android))
    #expect(output.message == "Media volume: 6 of 15")
    #expect(await runner.calls[1].suffix(7) == ["cmd", "media_session", "volume", "--stream", "3", "--adj", "raise"])
    let blocked = PreferencesRunner(responses: ["volume is 5 in range [0..15]", "", "volume is 5 in range [0..15]"])
    await #expect(throws: DeviceFleetError.self) {
        try await preferencesAdapter(blocked).execute(.adjustVolume(.increase), on: preferencesDevice(.android))
    }
}

@Test func androidVolumeBoundaryAndUnsupportedReadDoNotWrite() async throws {
    let boundary = PreferencesRunner(responses: ["volume is 0 in range [0..15]"])
    _ = try await preferencesAdapter(boundary).execute(.adjustVolume(.decrease), on: preferencesDevice(.android))
    #expect(await boundary.calls.count == 1)
    let unreadable = PreferencesRunner(responses: ["Permission denied"])
    await #expect(throws: DeviceFleetError.self) {
        try await preferencesAdapter(unreadable).execute(.adjustVolume(.increase), on: preferencesDevice(.android))
    }
    #expect(await unreadable.calls.count == 1)
}

@Test func appleVolumeUsesRealDeviceButtonAndReportsOnlyAcknowledgement() async throws {
    let http = PreferencesHTTP(values: ["null"])
    let output = try await preferencesAppium(http).execute(.adjustVolume(.decrease), on: preferencesDevice(.apple))
    #expect(await http.scripts == ["mobile: pressButton"])
    #expect(output.message.contains("does not report its volume"))
    #expect(DeviceCommand.adjustVolume(.increase).requiresAutomation(on: .apple))
    #expect(!DeviceCommand.adjustVolume(.increase).requiresAutomation(on: .android))
    #expect(!FleetDevice.baselineCapabilities(for: .apple).contains(.adjustBrightness))
}

@Test func androidBrightnessRequiresManualModeAndSupportedReadback() async throws {
    let manual = PreferencesRunner(responses: ["0", "245", "", "255", "0"])
    let output = try await preferencesAdapter(manual).execute(
        .adjustBrightness(.increase), on: preferencesDevice(.android))
    #expect(output.message == "Manual brightness setting: 100%")
    #expect(await manual.calls[2].suffix(4) == ["put", "system", "screen_brightness", "255"])
    let adaptive = PreferencesRunner(responses: ["1"])
    await #expect(throws: DeviceFleetError.self) {
        try await preferencesAdapter(adaptive).execute(.adjustBrightness(.decrease), on: preferencesDevice(.android))
    }
    #expect(await adaptive.calls.count == 1)
    let unusual = PreferencesRunner(responses: ["0", "1023"])
    await #expect(throws: DeviceFleetError.self) {
        try await preferencesAdapter(unusual).execute(.adjustBrightness(.decrease), on: preferencesDevice(.android))
    }
    #expect(await unusual.calls.count == 2)
    let rejected = PreferencesRunner(responses: ["0", "100", "", "100", "0"])
    await #expect(throws: DeviceFleetError.self) {
        try await preferencesAdapter(rejected).execute(.adjustBrightness(.increase), on: preferencesDevice(.android))
    }
}

@Test func explicitAndroidPreferenceReadReportsAbsoluteLevelsAndAdaptiveLimitation() async throws {
    let runner = AbsoluteLevelRunner()
    let adapter = absoluteLevelAdapter(runner)
    let preferences = try #require(
        try await adapter.execute(.readPreferences, on: preferencesDevice(.android)).preferences)
    #expect(preferences.volumePercent == 50)
    #expect(preferences.brightnessPercent == 50)
    #expect(preferences.canSetVolume && preferences.canSetBrightness)
    await runner.setAdaptiveMode()
    let adaptive = try #require(
        try await adapter.execute(.readPreferences, on: preferencesDevice(.android)).preferences)
    #expect(adaptive.brightnessPercent == nil)
    #expect(!adaptive.canSetBrightness)
    #expect(adaptive.brightnessDetail?.contains("adaptive") == true)
}

@Test func absoluteMediaVolumeUsesActualRangeAndReturnsQuantizedReadback() async throws {
    let runner = AbsoluteLevelRunner()
    let result = try await absoluteLevelAdapter(runner).execute(
        .setVolume(percent: 25), on: preferencesDevice(.android))
    // Native range 2...12 has ten intervals; requested25% rounds to native5 (30%).
    #expect(await runner.volume == 5)
    #expect(result.preferences?.volumePercent == 30)
    #expect(result.preferences?.canSetVolume == true)
    #expect(await runner.writes == ["volume=5"])
    #expect(!DeviceCommand.setVolume(percent: 25).requiresAutomation(on: .android))
}

@Test func absoluteManualBrightnessMapsEndpointsWithoutChangingAdaptiveMode() async throws {
    let runner = AbsoluteLevelRunner()
    let adapter = absoluteLevelAdapter(runner)
    let minimum = try await adapter.execute(.setBrightness(percent: 0), on: preferencesDevice(.android))
    #expect(await runner.brightness == 1)
    #expect(minimum.preferences?.brightnessPercent == 0)
    let maximum = try await adapter.execute(.setBrightness(percent: 100), on: preferencesDevice(.android))
    #expect(await runner.brightness == 255)
    #expect(maximum.preferences?.brightnessPercent == 100)
    await runner.setAdaptiveMode()
    await #expect(throws: DeviceFleetError.self) {
        try await adapter.execute(.setBrightness(percent: 50), on: preferencesDevice(.android))
    }
    #expect(await runner.brightness == 255)
    #expect(await runner.writes == ["brightness=1", "brightness=255"])
}

@Test func absoluteLevelsRejectInvalidInputsAndUnsupportedAppleBeforeDispatch() async throws {
    let runner = AbsoluteLevelRunner()
    for value in [Double.nan, .infinity, -1, 101] {
        for command in [DeviceCommand.setVolume(percent: value), .setBrightness(percent: value)] {
            await #expect(throws: DeviceFleetError.self) {
                try await absoluteLevelAdapter(runner).execute(command, on: preferencesDevice(.android))
            }
        }
    }
    #expect(await runner.callCount == 0)
    for command in [DeviceCommand.setVolume(percent: 50), .setBrightness(percent: 50)] {
        #expect(throws: DeviceFleetError.self) { try FleetValidation.validate(command, for: preferencesDevice(.apple)) }
    }
    #expect(!FleetDevice.baselineCapabilities(for: .apple).contains(.setVolume))
    #expect(!FleetDevice.baselineCapabilities(for: .apple).contains(.setBrightness))
}

@Test func absoluteLevelWritesRequireNativeReadback() async throws {
    let runner = AbsoluteLevelRunner(rejectWrites: true)
    let adapter = absoluteLevelAdapter(runner)
    await #expect(throws: DeviceFleetError.self) {
        try await adapter.execute(.setVolume(percent: 100), on: preferencesDevice(.android))
    }
    await #expect(throws: DeviceFleetError.self) {
        try await adapter.execute(.setBrightness(percent: 0), on: preferencesDevice(.android))
    }
    #expect(await runner.volume == 7)
    #expect(await runner.brightness == 128)
}

@Test func absoluteLevelReadbacksDecodeOlderPayloadWithoutInventingValues() throws {
    let old = try JSONDecoder().decode(DevicePreferences.self, from: Data("{}".utf8))
    #expect(old.volumePercent == nil && old.brightnessPercent == nil)
    #expect(!old.canSetVolume && !old.canSetBrightness)
    let current = DevicePreferences(
        volumePercent: 30, brightnessPercent: 50, canSetVolume: true, canSetBrightness: true)
    #expect(try JSONDecoder().decode(DevicePreferences.self, from: JSONEncoder().encode(current)) == current)
}

private func absoluteLevelAdapter(_ runner: AbsoluteLevelRunner) -> AndroidDeviceAdapter {
    AndroidDeviceAdapter(
        runner: runner, appium: AppiumClient(sessions: AppiumSessionStore()), adbURL: URL(fileURLWithPath: "/test/adb"))
}

private actor AbsoluteLevelRunner: CommandRunning {
    private(set) var volume = 7
    private(set) var brightness = 128
    private var adaptive = false
    private let rejectWrites: Bool
    private(set) var writes: [String] = []
    private(set) var callCount = 0
    init(rejectWrites: Bool = false) { self.rejectWrites = rejectWrites }
    func setAdaptiveMode() { adaptive = true }
    func run(_ command: CommandInvocation) async throws -> CommandResult {
        callCount += 1
        let arguments = command.arguments
        let output: String
        if arguments.contains("media_session") {
            if let index = arguments.firstIndex(of: "--set"), let requested = Int(arguments[index + 1]) {
                writes.append("volume=\(requested)")
                if !rejectWrites { volume = requested }
            }
            output = "volume is \(volume) in range [2..12]"
        } else if arguments.contains("screen_brightness_mode") {
            output = adaptive ? "1" : "0"
        } else if arguments.contains("screen_brightness") {
            if arguments.contains("put"), let raw = arguments.last, let requested = Int(raw) {
                writes.append("brightness=\(requested)")
                if !rejectWrites { brightness = requested }
            }
            output = String(brightness)
        } else if arguments.contains("font_scale") {
            output = "1.0"
        } else if arguments.contains("uimode") {
            output = "mCurUiMode=0x11"
        } else {
            throw DeviceFleetError.transport("Unexpected fixture command")
        }
        return CommandResult(exitCode: 0, standardOutput: Data(output.utf8))
    }
}
