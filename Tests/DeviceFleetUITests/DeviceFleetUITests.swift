import BarKit
import BarKitTestSupport
import DeviceFleetCore
import Foundation
import Testing

@testable import DeviceFleetUI

@MainActor
@Test func startDiscoversWithoutHardwareOrStartingIPC() async {
    let fake = FakeFleetCoordinator(devices: [fixtureDevice(name: "iPhone 14")])
    let model = testModel(coordinator: fake, initialDevices: [], initiallyLoading: true)

    await model.start()

    #expect(model.devices.map(\.name) == ["iPhone 14"])
    #expect(model.focusedDevice?.name == "iPhone 14")
    #expect(model.targetDevices.isEmpty)
    #expect(model.isLoading == false)
    #expect(model.presence.isConnected)
    #expect(await fake.discoveryCount == 1)
    model.stop()
}

@MainActor
@Test func initialDiscoveryFocusesAReachableDeviceBeforeRememberedOfflineDevices() async {
    let offline = fixtureDevice(name: "Remembered iPad", connections: [], readiness: .offline)
    let reachable = fixtureDevice(
        name: "Pixel",
        platform: .android,
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    let fake = FakeFleetCoordinator(devices: [offline, reachable])
    let model = testModel(coordinator: fake, initialDevices: [], initiallyLoading: true)

    await model.start()

    #expect(model.focusedDevice?.id == reachable.id)
    model.stop()
}

@MainActor
@Test func laterDiscoveryKeepsTheCurrentDeviceUntilTheUserChoosesAgain() async {
    let offline = fixtureDevice(name: "Spare iPhone", connections: [], readiness: .offline)
    let reachable = fixtureDevice(
        name: "Google Pixel 5",
        platform: .android,
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    let fake = FakeFleetCoordinator(devices: [offline])
    let model = testModel(coordinator: fake, initialDevices: [], initiallyLoading: true)

    await model.start()
    #expect(model.focusedDevice?.id == offline.id)

    await fake.replaceDevices([offline, reachable])
    await model.refreshNow()

    #expect(model.focusedDevice?.id == offline.id)
    model.stop()
}

@MainActor
@Test func laterDiscoveryPreservesAnExplicitOfflineFocus() async {
    let offline = fixtureDevice(name: "Spare iPhone", connections: [], readiness: .offline)
    let reachable = fixtureDevice(name: "Google Pixel 5", platform: .android)
    let fake = FakeFleetCoordinator(devices: [offline])
    let model = testModel(coordinator: fake, initialDevices: [], initiallyLoading: true)

    await model.start()
    model.chooseDevice(offline.id)
    await fake.replaceDevices([offline, reachable])
    await model.refreshNow()

    #expect(model.focusedDevice?.id == offline.id)
    model.stop()
}

@MainActor
@Test func savedOfflineDeviceFallsBackToAReachableEnrolledDeviceOnRelaunch() async {
    let defaults = UserDefaults.isolated()
    let ready = fixtureDevice(name: "Ready Pixel", platform: .android)
    let offline = fixtureDevice(name: "Offline iPhone", connections: [], readiness: .offline)
    let fixtures = [ready, offline]
    let firstCoordinator = FakeFleetCoordinator(devices: fixtures)
    let firstModel = testModel(coordinator: firstCoordinator, defaults: defaults, initialDevices: fixtures)

    firstModel.chooseDevice(offline.id)

    #expect(defaults.string(forKey: DeviceFleetKey.currentDeviceID.rawValue) == offline.id.rawValue)

    let restoredCoordinator = FakeFleetCoordinator(devices: fixtures)
    let restoredModel = testModel(
        coordinator: restoredCoordinator,
        defaults: defaults,
        initialDevices: [],
        initiallyLoading: true
    )
    await restoredModel.start()

    #expect(restoredModel.focusedDeviceID == ready.id)
    #expect(restoredModel.currentTargetDeviceID == ready.id)
    #expect(restoredModel.targetDevices.isEmpty)
    #expect(defaults.string(forKey: DeviceFleetKey.currentDeviceID.rawValue) == offline.id.rawValue)
    restoredModel.stop()
}

@MainActor
@Test func savedReachableEnrolledDeviceRestoresOnRelaunch() async {
    let defaults = UserDefaults.isolated()
    let first = fixtureDevice(name: "Alpha iPhone")
    let chosen = fixtureDevice(name: "Pixel", platform: .android)
    let fixtures = [first, chosen]
    let fake = FakeFleetCoordinator(devices: fixtures)
    let initial = testModel(coordinator: fake, defaults: defaults, initialDevices: fixtures)
    initial.chooseDevice(chosen.id)

    let restored = testModel(
        coordinator: fake,
        defaults: defaults,
        initialDevices: [],
        initiallyLoading: true
    )
    await restored.start()

    #expect(restored.focusedDeviceID == chosen.id)
    restored.stop()
}

@MainActor
@Test func invalidSavedCurrentDeviceIsPrunedBeforeFallbackSelection() async {
    let defaults = UserDefaults.isolated()
    let missingID = DeviceID(platform: .apple, nativeIdentifier: "missing")
    defaults.set(missingID.rawValue, forKey: DeviceFleetKey.currentDeviceID.rawValue)
    let ready = fixtureDevice(name: "Ready Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [ready])
    let model = testModel(
        coordinator: fake,
        defaults: defaults,
        initialDevices: [],
        initiallyLoading: true
    )

    await model.start()

    #expect(model.focusedDeviceID == ready.id)
    #expect(model.currentTargetDeviceID == ready.id)
    #expect(defaults.object(forKey: DeviceFleetKey.currentDeviceID.rawValue) == nil)
    model.stop()
}

@MainActor
@Test func choosingADeviceMakesItTheOnlyMenuActionTarget() async {
    let applePhone = fixtureDevice(name: "iPhone", platform: .apple, formFactor: .phone)
    let androidPhone = fixtureDevice(name: "Pixel", platform: .android, formFactor: .phone)
    let unenrolledTablet = fixtureDevice(
        name: "New iPad",
        platform: .apple,
        formFactor: .tablet,
        enrolled: false,
        automationReady: false
    )
    let fake = FakeFleetCoordinator(devices: [applePhone, androidPhone, unenrolledTablet])
    let model = testModel(coordinator: fake, initialDevices: [applePhone, androidPhone, unenrolledTablet])

    model.chooseDevice(unenrolledTablet.id)
    #expect(model.focusedDeviceID == unenrolledTablet.id)
    #expect(model.targetDevices.map(\.id) == [unenrolledTablet.id])
    #expect(model.actionableTargetCount == 0)

    model.chooseDevice(androidPhone.id)
    #expect(model.focusedDeviceID == androidPhone.id)
    #expect(model.targetDevices.map(\.id) == [androidPhone.id])
    #expect(model.currentTargetDeviceID == androidPhone.id)
}

@MainActor
@Test func commandAndShiftSelectionUseTheRenderedOrderAndKeepFocusSeparate() {
    let alpha = fixtureDevice(name: "Alpha")
    let bravo = fixtureDevice(name: "Bravo")
    let charlie = fixtureDevice(name: "Charlie")
    let delta = fixtureDevice(name: "Delta")
    let devices = [delta, charlie, bravo, alpha]
    let fake = FakeFleetCoordinator(devices: devices)
    let model = testModel(coordinator: fake, initialDevices: devices)

    model.chooseDevice(bravo.id)
    #expect(model.selectedDeviceIDs == [bravo.id])
    #expect(model.selectionAnchorDeviceID == bravo.id)

    model.chooseDevice(delta.id, mode: .toggle)
    #expect(model.selectedDeviceIDs == [bravo.id, delta.id])
    #expect(model.selectionAnchorDeviceID == bravo.id)
    #expect(model.focusedDeviceID == delta.id)

    model.chooseDevice(charlie.id, mode: .range)
    #expect(model.selectedDeviceIDs == [bravo.id, charlie.id])
    #expect(model.targetDevices.map(\.id) == [bravo.id, charlie.id])
    #expect(model.focusedDeviceID == charlie.id)

    model.chooseDevice(charlie.id, mode: .toggle)
    model.chooseDevice(bravo.id, mode: .toggle)
    #expect(model.selectedDeviceIDs.isEmpty)
    #expect(model.targetDevices.isEmpty)
    #expect(model.focusedDeviceID == bravo.id)
}

@MainActor
@Test func clickingAPickedDeviceKeepsItPickedAndCommandClickLetsGo() async {
    let phone = fixtureDevice(name: "Phone")
    let fake = FakeFleetCoordinator(devices: [phone])
    let model = testModel(coordinator: fake, initialDevices: [phone])
    model.chooseDevice(phone.id)

    model.chooseDevice(phone.id, mode: .click)
    #expect(model.selectedDeviceIDs == [phone.id])
    model.chooseDevice(phone.id, mode: .toggle)
    await model.refreshNow()
    model.urlText = "example.com"
    await model.performURLAction()

    #expect(model.selectedDeviceIDs.isEmpty)
    #expect(model.targetDevices.isEmpty)
    #expect(model.actionableTargetCount == 0)
    #expect(await fake.submittedRequests.isEmpty)

    model.chooseDevice(phone.id, mode: .click)
    #expect(model.selectedDeviceIDs == [phone.id])
}

@MainActor
@Test func plainClickPicksOnlyThatDeviceAndPreservesModifierSelection() {
    let alpha = fixtureDevice(name: "Alpha")
    let bravo = fixtureDevice(name: "Bravo")
    let charlie = fixtureDevice(name: "Charlie")
    let devices = [alpha, bravo, charlie]
    let model = testModel(coordinator: FakeFleetCoordinator(devices: devices), initialDevices: devices)
    model.chooseDevice(alpha.id)
    model.chooseDevice(bravo.id, mode: .toggle)

    model.chooseDevice(alpha.id, mode: .click)
    #expect(model.selectedDeviceIDs == [alpha.id])
    model.chooseDevice(charlie.id, mode: .click)
    #expect(model.selectedDeviceIDs == [charlie.id])
    model.chooseDevice(alpha.id, mode: .range)
    #expect(model.selectedDeviceIDs == [alpha.id, bravo.id, charlie.id])
    model.chooseDevice(bravo.id, mode: .toggle)
    #expect(model.selectedDeviceIDs == [alpha.id, charlie.id])
}

@MainActor
@Test func refreshKeepsMultiSelectionAndDoesNotRefillAnExplicitEmptySelection() async {
    let first = fixtureDevice(name: "First")
    let second = fixtureDevice(name: "Second")
    let third = fixtureDevice(name: "Third")
    let fake = FakeFleetCoordinator(devices: [first, second])
    let model = testModel(coordinator: fake, initialDevices: [first, second])

    model.chooseDevice(first.id)
    model.chooseDevice(second.id, mode: .toggle)
    await fake.replaceDevices([third, second, first])
    await model.refreshNow()

    #expect(model.selectedDeviceIDs == [first.id, second.id])
    #expect(model.targetDevices.map(\.id) == [first.id, second.id])

    model.chooseDevice(second.id, mode: .toggle)
    model.chooseDevice(first.id, mode: .toggle)
    await model.refreshNow()

    #expect(model.selectedDeviceIDs.isEmpty)
    #expect(model.targetDevices.isEmpty)
    #expect(model.focusedDeviceID == first.id)
}

@MainActor
@Test func urlTargetsEveryEligibleSelectedDeviceAndKeepsSkippedReasonsVisible() async {
    let first = fixtureDevice(name: "First")
    let second = fixtureDevice(name: "Second", platform: .android)
    let offline = fixtureDevice(name: "Offline", connections: [], readiness: .offline)
    let setup = fixtureDevice(
        name: "Setup",
        platform: .android,
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    let devices = [first, second, offline, setup]
    let fake = FakeFleetCoordinator(devices: devices)
    let model = testModel(coordinator: fake, initialDevices: devices)
    model.chooseDevice(first.id)
    for device in [second, offline, setup] {
        model.chooseDevice(device.id, mode: .toggle)
    }
    model.urlText = "example.com"

    await model.performURLAction()

    #expect(await fake.submittedRequests.first?.target == .devices([first.id, second.id]))
    #expect(model.urlSelectionNote?.contains("Runs on 2 of 4 selected devices") == true)
    #expect(model.urlSelectionNote?.contains("1 offline") == true)
    #expect(model.urlSelectionNote?.contains("1 needing setup") == true)
}

@MainActor
@Test func urlCapturesSelectedTargetsBeforeTheAsyncSubmissionSettles() async {
    let first = fixtureDevice(name: "First")
    let second = fixtureDevice(name: "Second", platform: .android)
    let fake = FakeFleetCoordinator(devices: [first, second], blocksSubmission: true)
    let model = testModel(coordinator: fake, initialDevices: [first, second])
    model.chooseDevice(first.id)
    model.urlText = "example.com"

    let action = Task { await model.performURLAction() }
    while await fake.submittedRequests.isEmpty {
        await Task.yield()
    }
    model.chooseDevice(second.id)
    await fake.resumeSubmission()
    await action.value

    #expect(await fake.submittedRequests.first?.target == .devices([first.id]))
    #expect(model.selectedDeviceIDs == [second.id])
}

@MainActor
@Test func installAndLaunchFilterMixedSelectionByArtifactPlatform() async {
    let apple = fixtureDevice(name: "iPhone")
    let android = fixtureDevice(name: "Pixel", platform: .android)
    let offlineAndroid = fixtureDevice(
        name: "Offline Android",
        platform: .android,
        connections: [],
        readiness: .offline
    )
    let devices = [apple, android, offlineAndroid]
    let fake = FakeFleetCoordinator(devices: devices)
    let model = testModel(coordinator: fake, initialDevices: devices)
    model.chooseDevice(apple.id)
    model.chooseDevice(android.id, mode: .toggle)
    model.chooseDevice(offlineAndroid.id, mode: .toggle)
    model.artifactPath = "/tmp/Fleet.apk"
    model.applicationIdentifier = "org.example.review.fixture"

    await model.performInstallAction()
    await model.performLaunchAction()

    let requests = await fake.submittedRequests
    #expect(requests.count == 2)
    #expect(requests[0].target == .devices([android.id]))
    #expect(requests[1].target == .devices([android.id]))
    #expect(model.installTargetSummary.contains("Runs on 1 of 3 selected devices"))
    #expect(model.installTargetSummary.contains("1 offline"))
    #expect(model.installTargetSummary.contains("1 on the other platform"))
    #expect(model.launchTargetSummary.contains("Runs on 1 of 3 selected devices"))
    #expect(model.launchTargetSummary.contains("1 offline"))
    #expect(model.launchTargetSummary.contains("1 on the other platform"))
}

@MainActor
@Test func artifactSelectionRejectsUnknownFilesAndAcceptsOnlyAppOrAPK() {
    let device = fixtureDevice(name: "Pixel", platform: .android)
    let model = testModel(
        coordinator: FakeFleetCoordinator(devices: [device]),
        initialDevices: [device]
    )

    #expect(!model.acceptArtifactSelection(URL(fileURLWithPath: "/tmp/Fleet.zip")))
    #expect(model.artifactPath.isEmpty)
    #expect(model.errorMessage == "Choose a physical-device .app bundle or a single APK")

    #expect(model.acceptArtifactSelection(URL(fileURLWithPath: "/tmp/Fleet.APK")))
    #expect(model.artifactPath == "/tmp/Fleet.APK")
    #expect(model.errorMessage == nil)

    #expect(model.acceptArtifactSelection(URL(fileURLWithPath: "/tmp/Fleet.app")))
    #expect(model.artifactPath == "/tmp/Fleet.app")
}

@MainActor
@Test func installAndLaunchSummariesUseTheirOwnCapabilities() {
    let both = fixtureDevice(
        name: "Both",
        platform: .android,
        capabilities: [.installApp, .launchApp]
    )
    let launchOnly = fixtureDevice(
        name: "Launch only",
        platform: .android,
        capabilities: [.launchApp]
    )
    let neither = fixtureDevice(
        name: "Neither",
        platform: .android,
        capabilities: [.openURL]
    )
    let devices = [both, launchOnly, neither]
    let model = testModel(
        coordinator: FakeFleetCoordinator(devices: devices),
        initialDevices: devices
    )
    model.chooseDevice(both.id)
    model.chooseDevice(launchOnly.id, mode: .toggle)
    model.chooseDevice(neither.id, mode: .toggle)
    model.artifactPath = "/tmp/Fleet.apk"
    model.applicationIdentifier = "org.example.review.fixture"

    #expect(model.installTargetSummary.contains("Runs on 1 of 3 selected devices"))
    #expect(model.installTargetSummary.contains("2 unsupported"))
    #expect(model.launchTargetSummary.contains("Runs on 2 of 3 selected devices"))
    #expect(model.launchTargetSummary.contains("1 unsupported"))
}

@MainActor
@Test func selectedDevicePreferencesReportMixedAndApplyDarkToSupportedDevices() async {
    let apple = fixtureDevice(
        name: "iPhone",
        capabilities: FleetDevice.baselineCapabilities(for: .apple)
    )
    let android = fixtureDevice(
        name: "Pixel",
        platform: .android,
        capabilities: FleetDevice.baselineCapabilities(for: .android)
    )
    let fake = FakeFleetCoordinator(
        devices: [apple, android],
        preferenceResults: [
            apple.id: DevicePreferences(
                appearance: .light,
                textSizeDetail: "Change text size manually on this iPhone.",
                canSetAppearance: true,
                textSizeAvailability: .unsupported
            ),
            android.id: DevicePreferences(
                appearance: .dark,
                textScale: 1,
                canSetAppearance: true,
                canSetTextSize: true
            ),
        ]
    )
    let model = testModel(coordinator: fake, initialDevices: [apple, android])
    model.chooseDevice(apple.id)
    model.chooseDevice(android.id, mode: .toggle)

    await model.refreshSelectedDevicePreferences()

    #expect(model.selectedAppearanceState == .mixed)
    #expect(model.selectedTextSizeSummary == "100%")
    #expect(model.canChangeSelectedAppearance)
    #expect(model.canAdjustSelectedTextSize)
    #expect(model.textSizeSelectionNote?.contains("On iPhone and iPad") == true)

    await model.toggleSelectedAppearance()
    await model.adjustSelectedTextSize(.larger)

    let requests = await fake.submittedRequests
    #expect(requests[1].target == .devices([apple.id, android.id]))
    #expect(requests[1].command == .setAppearance(.dark))
    #expect(requests[2].target == .devices([android.id]))
    #expect(requests[2].command == .adjustTextSize(.larger))
    #expect(model.selectedAppearanceState == .dark)
    #expect(model.selectedTextSizeSummary == "110%")
}

@MainActor
@Test func incompletePreferenceReadbackRemainsUnknownInsteadOfAssumingACommonValue() async {
    let first = fixtureDevice(
        name: "First Android",
        platform: .android,
        capabilities: FleetDevice.baselineCapabilities(for: .android)
    )
    let second = fixtureDevice(
        name: "Second Android",
        platform: .android,
        capabilities: FleetDevice.baselineCapabilities(for: .android)
    )
    let fake = FakeFleetCoordinator(
        devices: [first, second],
        preferenceResults: [
            first.id: DevicePreferences(
                appearance: .dark,
                textScale: 1,
                canSetAppearance: true,
                canSetTextSize: true
            )
        ]
    )
    let model = testModel(coordinator: fake, initialDevices: [first, second])
    model.chooseDevice(first.id)
    model.chooseDevice(second.id, mode: .toggle)

    await model.refreshSelectedDevicePreferences()

    #expect(model.selectedAppearanceState == .unknown)
    #expect(model.selectedTextSizeSummary == "Unknown")
    #expect(model.appearanceSelectionNote == nil)
    #expect(model.canChangeSelectedAppearance)
}

@MainActor
@Test func failedPreferenceReadShowsUnknownWithRetryInsteadOfUnsupported() async {
    let device = fixtureDevice(
        name: "Pixel",
        platform: .android,
        capabilities: FleetDevice.baselineCapabilities(for: .android)
    )
    let fake = FakeFleetCoordinator(
        devices: [device],
        preferenceResults: [
            device.id: DevicePreferences(
                appearanceDetail: "Appearance could not be read.",
                textSizeDetail: "Text size could not be read.",
                appearanceAvailability: .unknown,
                textSizeAvailability: .unknown
            )
        ]
    )
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)

    await model.refreshSelectedDevicePreferences()

    #expect(model.selectedAppearanceState == .unknown)
    #expect(model.selectedTextSizeSummary == "Unknown")
    #expect(model.appearanceSelectionNote == nil)
    #expect(model.canChangeSelectedAppearance)
    #expect(model.textSizeSelectionNote?.contains("not yet checked") == true)
}

@MainActor
@Test func partialPreferenceReadKeepsTheSuccessfulMetricIndependent() async {
    let device = fixtureDevice(
        name: "Pixel",
        platform: .android,
        capabilities: FleetDevice.baselineCapabilities(for: .android)
    )
    let fake = FakeFleetCoordinator(
        devices: [device],
        preferenceResults: [
            device.id: DevicePreferences(
                appearance: .dark,
                textSizeDetail: "Text size could not be read.",
                canSetAppearance: true,
                appearanceAvailability: .available,
                textSizeAvailability: .unknown
            )
        ]
    )
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)

    await model.refreshSelectedDevicePreferences()

    #expect(model.selectedAppearanceState == .dark)
    #expect(model.canChangeSelectedAppearance)
    #expect(model.selectedTextSizeSummary == "Unknown")
    #expect(!model.canAdjustSelectedTextSize)
    #expect(model.textSizeSelectionNote?.contains("Refresh device settings and try again") == true)
}

@MainActor
@Test func unknownAppearanceWithConfirmedSupportChoosesDarkOnFirstToggle() async {
    let device = fixtureDevice(
        name: "Pixel",
        platform: .android,
        capabilities: FleetDevice.baselineCapabilities(for: .android)
    )
    let fake = FakeFleetCoordinator(
        devices: [device],
        preferenceResults: [
            device.id: DevicePreferences(
                appearance: nil,
                textScale: 1,
                canSetAppearance: true,
                canSetTextSize: true
            )
        ]
    )
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)

    await model.refreshSelectedDevicePreferences()
    #expect(model.selectedAppearanceState == .unknown)

    await model.toggleSelectedAppearance()

    let requests = await fake.submittedRequests
    #expect(requests.last?.command == .setAppearance(.dark))
    #expect(model.selectedAppearanceState == .dark)
}

@MainActor
@Test func failedAppearanceWriteKeepsTheLastConfirmedReadback() async {
    let device = fixtureDevice(
        name: "Pixel",
        platform: .android,
        capabilities: FleetDevice.baselineCapabilities(for: .android)
    )
    let fake = FakeFleetCoordinator(
        devices: [device],
        preferenceResults: [
            device.id: DevicePreferences(
                appearance: .light,
                textScale: 1,
                canSetAppearance: true,
                canSetTextSize: true
            )
        ]
    )
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)
    await model.refreshSelectedDevicePreferences()
    #expect(model.selectedAppearanceState == .light)

    await fake.setFailingDeviceIDs([device.id])
    await model.toggleSelectedAppearance()

    #expect(model.selectedAppearanceState == .light)
    #expect(model.presentedError != nil)
}

@MainActor
@Test func discoveryRefreshRetainsCachedPreferencesUntilExplicitReadback() async {
    let device = fixtureDevice(
        name: "Pixel",
        platform: .android,
        capabilities: FleetDevice.baselineCapabilities(for: .android)
    )
    let fake = FakeFleetCoordinator(
        devices: [device],
        preferenceResults: [
            device.id: DevicePreferences(
                appearance: .dark,
                textScale: 1,
                canSetAppearance: true,
                canSetTextSize: true
            )
        ]
    )
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)
    await model.refreshSelectedDevicePreferences()
    #expect(model.selectedAppearanceState == .dark)

    await fake.replacePreferenceResults([
        device.id: DevicePreferences(
            appearance: .light,
            textScale: 1.2,
            canSetAppearance: true,
            canSetTextSize: true
        )
    ])
    await model.refreshNow()

    #expect(model.selectedAppearanceState == .dark)
    #expect(model.selectedTextSizeSummary == "100%")

    await model.refreshSelectedDevicePreferences()
    #expect(model.selectedAppearanceState == .light)
    #expect(model.selectedTextSizeSummary == "120%")
}

@MainActor
@Test func selectionChangeDuringAnActionDoesNotQueueAPreferenceRead() async throws {
    let first = fixtureDevice(name: "iPhone", capabilities: FleetDevice.baselineCapabilities(for: .apple))
    let second = fixtureDevice(
        name: "Pixel",
        platform: .android,
        capabilities: FleetDevice.baselineCapabilities(for: .android)
    )
    let fake = FakeFleetCoordinator(
        devices: [first, second],
        preferenceResults: [
            second.id: DevicePreferences(
                appearance: .dark,
                textScale: 1,
                canSetAppearance: true,
                canSetTextSize: true
            )
        ],
        blocksSubmission: true
    )
    let model = testModel(coordinator: fake, initialDevices: [first, second])
    model.chooseDevice(first.id)
    model.urlText = "example.com"

    let action = Task { await model.performURLAction() }
    defer { action.cancel() }
    for _ in 0..<200 {
        if await !fake.submittedRequests.isEmpty { break }
        try await Task.sleep(for: .milliseconds(1))
    }
    try #require(await fake.submittedRequests.count == 1)
    model.chooseDevice(second.id)
    await model.refreshSelectedDevicePreferences()
    await fake.resumeSubmission()
    await action.value
    #expect(await fake.submittedRequests.count == 1)
    #expect(model.selectedAppearanceState == .unknown)
    await model.refreshSelectedDevicePreferences()
    try #require(await fake.submittedRequests.count == 2)

    let requests = await fake.submittedRequests
    #expect(requests[0].target == .devices([first.id]))
    #expect(requests[1].target == .devices([second.id]))
    #expect(requests[1].command == .readPreferences)
}

@MainActor
@Test func initialCurrentDevicePrefersReadyEnrolledInventoryWithStableOrdering() async {
    let offlineEnrolled = fixtureDevice(name: "Offline iPhone", connections: [], readiness: .offline)
    let reachableSetup = fixtureDevice(
        name: "New Pixel",
        platform: .android,
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    var reserved = fixtureDevice(name: "Reserved Pixel", platform: .android)
    reserved.readiness = .reserved
    var interacting = fixtureDevice(name: "Interacting iPhone")
    interacting.readiness = .interacting
    let attention = fixtureDevice(name: "Attention iPad", formFactor: .tablet, readiness: .needsAttention)
    let readyZulu = fixtureDevice(name: "Zulu ready")
    let readyAlpha = fixtureDevice(name: "Alpha ready", platform: .android)
    let fixtures = [
        interacting,
        offlineEnrolled,
        readyZulu,
        reachableSetup,
        attention,
        reserved,
        readyAlpha,
    ]
    let fake = FakeFleetCoordinator(devices: fixtures)
    let model = testModel(coordinator: fake, initialDevices: fixtures)

    #expect(model.focusedDeviceID == readyAlpha.id)
    #expect(model.targetDevices.isEmpty)
    #expect(model.actionableTargetCount == 0)
}

@MainActor
@Test func laterReadyDeviceDoesNotRerouteAnExistingAttentionTarget() async {
    let attention = fixtureDevice(name: "Attention iPad", formFactor: .tablet, readiness: .needsAttention)
    let ready = fixtureDevice(name: "Ready Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [attention])
    let model = testModel(coordinator: fake, initialDevices: [], initiallyLoading: true)

    await model.start()
    #expect(model.focusedDeviceID == attention.id)

    await fake.replaceDevices([attention, ready])
    await model.refreshNow()

    #expect(model.focusedDeviceID == attention.id)
    model.stop()
}

@MainActor
@Test func presentationOrdersUrgentConnectedDevicesBeforeOfflineInventory() async {
    var interacting = fixtureDevice(name: "Zulu interacting")
    interacting.readiness = .interacting
    var reserved = fixtureDevice(name: "Reserved device")
    reserved.readiness = .reserved
    let attention = fixtureDevice(
        name: "Needs setup",
        platform: .android,
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    let readyZulu = fixtureDevice(name: "Zulu ready")
    let readyAlpha = fixtureDevice(name: "Alpha ready")
    let offline = fixtureDevice(name: "Aardvark offline", connections: [], readiness: .offline)
    let fixtures = [offline, readyZulu, attention, reserved, readyAlpha, interacting]
    let fake = FakeFleetCoordinator(devices: fixtures)
    let model = testModel(coordinator: fake, initialDevices: fixtures)

    #expect(
        model.presentationOrderedDevices.map(\.name)
            == [
                "Zulu interacting",
                "Reserved device",
                "Needs setup",
                "Alpha ready",
                "Zulu ready",
                "Aardvark offline",
            ])
}

@MainActor
@Test func reservedLeasesRemainReadyUntilACommandIsInUse() async {
    var reserved = fixtureDevice(name: "Reserved internally")
    reserved.readiness = .reserved
    var interacting = fixtureDevice(name: "Running command")
    interacting.readiness = .interacting
    let ready = fixtureDevice(name: "Ready")
    let fixtures = [reserved, interacting, ready]
    let fake = FakeFleetCoordinator(devices: fixtures)
    let model = testModel(coordinator: fake, initialDevices: fixtures)

    #expect(model.statusText == "3 here")
}

@MainActor
@Test(arguments: [DeviceReadiness.ready, .reserved])
func reservedLeaseCannotPresentAnAutomationUnreadyDeviceAsReady(readiness: DeviceReadiness) {
    var device = fixtureDevice(name: "iPhone", automationReady: false)
    device.readiness = readiness
    device.statusDetail = "Reserved by menu"
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, initialDevices: [device])

    #expect(device.conciseStatus == "Connected")
    #expect(model.statusText == "1 here")
    #expect(
        device.accessibilitySummary(
            isSelected: true,
            isFocused: true,
            outcome: nil,
            iconOverrideTitle: nil
        ).contains("Status: Connected"))
}

@MainActor
@Test func activeCommandOnAnAutomationUnreadyDeviceStillPresentsAsInUse() {
    var device = fixtureDevice(name: "iPhone", automationReady: false)
    device.readiness = .interacting
    device.statusDetail = "menu: Opening URL"

    #expect(device.conciseStatus == "In use")
    #expect(
        device.accessibilitySummary(
            isSelected: true,
            isFocused: true,
            outcome: nil,
            iconOverrideTitle: nil
        ).contains("Status: In use"))
}

@MainActor
@Test func compactPresentationDefaultsOnAndPersistsWithoutChangingCurrentDevice() async {
    let defaults = UserDefaults.isolated()
    let device = fixtureDevice(name: "Pixel")
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])
    model.chooseDevice(device.id)

    #expect(model.usesCompactDevicePresentation)
    model.usesCompactDevicePresentation = false

    #expect(model.focusedDeviceID == device.id)
    #expect(defaults.bool(forKey: DeviceFleetKey.compactDevicePresentation.rawValue) == false)

    let restored = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])
    #expect(restored.usesCompactDevicePresentation == false)
    #expect(DeviceFleetModel.preview(.compact).usesCompactDevicePresentation)
}

@MainActor
@Test func addDeviceFlowRoutesThroughTheChosenDeviceType() async {
    let iPhone = fixtureDevice(
        name: "New iPhone",
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    let iPad = fixtureDevice(
        name: "New iPad",
        formFactor: .tablet,
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    let android = fixtureDevice(
        name: "New Pixel",
        platform: .android,
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    let androidCandidate = androidWirelessCandidate(for: android)
    let fake = FakeFleetCoordinator(
        devices: [android, iPad, iPhone],
        androidWirelessCandidates: [androidCandidate]
    )
    let model = testModel(coordinator: fake, initialDevices: [android, iPad, iPhone])

    for (type, expectedID) in [
        (DeviceSetupType.iPhone, iPhone.id),
        (.iPad, iPad.id),
        (.android, android.id),
    ] {
        model.beginAddDeviceFlow()
        model.selectAddDeviceType(type)
        await model.continueAddDeviceType()

        #expect(model.activeFlow == .addDiscover(type))
        #expect(model.addDeviceCandidates.map(\.id) == [expectedID])
        if type == .android {
            #expect(model.selectedAndroidWirelessCandidateID == androidCandidate.id)
            #expect(model.addSelectedDeviceID == nil)
        } else {
            #expect(model.addSelectedDeviceID == expectedID)
        }
        model.cancelMenuFlow()
    }

    #expect(await fake.discoveryCount == 3)
    #expect(await fake.androidWirelessBrowseCount == 1)
}

@MainActor
@Test func addDeviceFlowExplainsWhenNoMatchingDeviceIsReachable() async {
    let offlineAndroid = fixtureDevice(
        name: "Offline Pixel",
        platform: .android,
        enrolled: false,
        automationReady: false,
        connections: [],
        readiness: .offline
    )
    let enrolledAndroid = fixtureDevice(name: "Ready Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [offlineAndroid, enrolledAndroid])
    let model = testModel(coordinator: fake, initialDevices: [offlineAndroid, enrolledAndroid])

    model.beginAddDeviceFlow()
    model.selectAddDeviceType(.android)
    await model.continueAddDeviceType()

    #expect(model.activeFlow == .addDiscover(.android))
    #expect(model.addDeviceCandidates.map(\.id) == [offlineAndroid.id])
    #expect(model.reachableAddDeviceCandidates.isEmpty)
    #expect(model.addSelectedDeviceID == nil)
}

@MainActor
@Test func androidBrowseIsReadOnlyDeduplicatesAndPrefersConnectedPhones() async {
    let connected = fixtureDevice(
        name: "Connected Android",
        platform: .android,
        enrolled: false,
        automationReady: false,
        connections: [.wifi],
        readiness: .needsAttention
    )
    let available = fixtureDevice(
        name: "Available Android",
        platform: .android,
        enrolled: false,
        automationReady: false,
        connections: [],
        readiness: .offline
    )
    let connectedCandidate = androidWirelessCandidate(for: connected, instance: "first")
    let duplicateCandidate = androidWirelessCandidate(for: connected, instance: "first (2)")
    let availableCandidate = androidWirelessCandidate(for: available, instance: "second")
    let initialDevices = [available, connected]
    let fake = FakeFleetCoordinator(
        devices: initialDevices,
        androidWirelessCandidates: [availableCandidate, duplicateCandidate, connectedCandidate]
    )
    let model = testModel(coordinator: fake, initialDevices: initialDevices)

    model.beginAddDeviceFlow()
    await model.chooseAddDeviceType(.android)

    #expect(await fake.androidWirelessBrowseCount == 1)
    #expect(await fake.discoveryCount == 1)
    #expect(await fake.connectedAndroidCandidateIDs.isEmpty)
    #expect(await fake.storedDevices == initialDevices)
    #expect(model.androidWirelessCandidates.count == 2)
    #expect(model.connectedAndroidWirelessCandidates.count == 1)
    #expect(model.availableAndroidWirelessCandidates.map(\.id) == [availableCandidate.id])
    #expect(model.selectedAndroidWirelessCandidate?.serialHint == connectedCandidate.serialHint)
    #expect(model.androidWirelessDisplayName(connectedCandidate) == connected.name)
    #expect(model.androidWirelessDisplayName(availableCandidate) == availableCandidate.displayName)
}

@MainActor
@Test func androidBrowsePreservesConnectedUSBDevicesWithoutBonjour() async {
    let usbDevice = fixtureDevice(
        name: "USB Android",
        platform: .android,
        enrolled: false,
        automationReady: false,
        connections: [.usb],
        readiness: .needsAttention
    )
    let fake = FakeFleetCoordinator(devices: [usbDevice])
    let model = testModel(coordinator: fake, initialDevices: [usbDevice])

    model.beginAddDeviceFlow()
    await model.chooseAddDeviceType(.android)

    #expect(model.connectedUnadvertisedAndroidDevices.map(\.id) == [usbDevice.id])
    #expect(model.selectedConnectedAndroidDevice?.id == usbDevice.id)
    #expect(model.selectedAndroidWirelessCandidate == nil)
    #expect(await fake.connectedAndroidCandidateIDs.isEmpty)

    model.continueAddDeviceFlow()
    #expect(model.activeFlow == .addEnroll(usbDevice.id, .android))
}

@MainActor
@Test func androidRefreshDiscoversAUSBDeviceAttachedAfterTheFlowOpened() async {
    let usbDevice = fixtureDevice(
        name: "Newly attached Android",
        platform: .android,
        enrolled: false,
        automationReady: false,
        connections: [.usb],
        readiness: .needsAttention
    )
    let fake = FakeFleetCoordinator(devices: [])
    let model = testModel(coordinator: fake)

    model.beginAddDeviceFlow()
    await model.chooseAddDeviceType(.android)
    #expect(model.connectedUnadvertisedAndroidDevices.isEmpty)

    await fake.replaceDevices([usbDevice])
    await model.refreshAddDeviceCandidates()

    #expect(await fake.discoveryCount == 2)
    #expect(await fake.androidWirelessBrowseCount == 2)
    #expect(await fake.connectedAndroidCandidateIDs.isEmpty)
    #expect(model.connectedUnadvertisedAndroidDevices.map(\.id) == [usbDevice.id])
    #expect(model.selectedConnectedAndroidDevice?.id == usbDevice.id)
}

@MainActor
@Test func androidConnectUsesOnlyTheExplicitlySelectedCandidate() async {
    let first = fixtureDevice(
        name: "First Android",
        platform: .android,
        enrolled: false,
        automationReady: false,
        connections: [],
        readiness: .offline
    )
    let second = fixtureDevice(
        name: "Second Android",
        platform: .android,
        enrolled: false,
        automationReady: false,
        connections: [],
        readiness: .offline
    )
    let firstCandidate = androidWirelessCandidate(for: first, instance: "first")
    let secondCandidate = androidWirelessCandidate(for: second, instance: "second")
    var connectedSecond = second
    connectedSecond.connections = [.wifi]
    connectedSecond.recomputeReadiness()
    let fake = FakeFleetCoordinator(
        devices: [first, second],
        androidWirelessCandidates: [firstCandidate, secondCandidate],
        androidWirelessConnectionResults: [secondCandidate.id: connectedSecond]
    )
    let model = testModel(coordinator: fake, initialDevices: [first, second])

    model.beginAddDeviceFlow()
    await model.chooseAddDeviceType(.android)
    model.selectAndroidWirelessCandidate(secondCandidate.id)
    await model.connectSelectedAndroidWirelessDevice()

    #expect(await fake.connectedAndroidCandidateIDs == [secondCandidate.id])
    #expect(model.activeFlow == .addEnroll(second.id, .android))
    #expect(model.devices.first(where: { $0.id == first.id })?.isReachable == false)
    #expect(model.devices.first(where: { $0.id == second.id })?.isReachable == true)
}

@MainActor
@Test func androidConnectionFailureShowsPairingGuidanceAndKeepsTheExactError() async {
    let device = fixtureDevice(
        name: "Available Android",
        platform: .android,
        enrolled: false,
        automationReady: false,
        connections: [],
        readiness: .offline
    )
    let candidate = androidWirelessCandidate(for: device)
    let rawFailure = #"HTTP 401: {"error":"unauthorized","stacktrace":"backend details"}"#
    let fake = FakeFleetCoordinator(
        devices: [device],
        androidWirelessConnectionErrorMessage: rawFailure,
        androidWirelessCandidates: [candidate]
    )
    let model = testModel(coordinator: fake, initialDevices: [device])

    model.beginAddDeviceFlow()
    await model.chooseAddDeviceType(.android)
    await model.connectSelectedAndroidWirelessDevice()

    #expect(model.activeFlow == .addDiscover(.android))
    #expect(model.presentedError == "Couldn’t connect Android phone")
    #expect(
        model.errorMessage
            == "On the phone, open Developer options and Wireless debugging, confirm it is paired with this Mac, then refresh and try again."
    )
    #expect(model.errorMessage?.contains("HTTP") == false)
    #expect(model.errorMessage?.contains("stacktrace") == false)
    #expect(model.exactErrorWords?.contains("Code: transport_error") == true)
    #expect(model.exactErrorWords?.contains(rawFailure) == true)
}

@MainActor
@Test func staleAndroidBrowseCannotOverwriteAReenteredDiscoveryFlow() async {
    let device = fixtureDevice(
        name: "Available Android",
        platform: .android,
        enrolled: false,
        automationReady: false,
        connections: [],
        readiness: .offline
    )
    let candidate = androidWirelessCandidate(for: device)
    let fake = FakeFleetCoordinator(
        devices: [device],
        blocksAndroidWirelessBrowse: true,
        androidWirelessCandidates: [candidate]
    )
    let model = testModel(coordinator: fake, initialDevices: [device])

    model.beginAddDeviceFlow()
    model.selectAddDeviceType(.android)
    let firstBrowse = Task { await model.continueAddDeviceType() }
    while await fake.androidWirelessBrowseCount == 0 {
        await Task.yield()
    }

    model.cancelMenuFlow()
    model.beginAddDeviceFlow()
    model.selectAddDeviceType(.android)
    await model.continueAddDeviceType()
    await fake.resumeAndroidWirelessBrowse()
    await firstBrowse.value

    #expect(model.activeFlow == .addDiscover(.android))
    #expect(model.androidWirelessCandidates.isEmpty)
    #expect(model.selectedAndroidWirelessCandidate == nil)
    #expect(model.errorMessage == nil)
    #expect(await fake.connectedAndroidCandidateIDs.isEmpty)
}

@MainActor
@Test func activeAndroidConnectionBlocksCancellationAndRefreshUntilItSettles() async {
    let device = fixtureDevice(
        name: "Available Android",
        platform: .android,
        enrolled: false,
        automationReady: false,
        connections: [],
        readiness: .offline
    )
    let candidate = androidWirelessCandidate(for: device)
    var connected = device
    connected.connections = [.wifi]
    connected.recomputeReadiness()
    let fake = FakeFleetCoordinator(
        devices: [device],
        blocksAndroidWirelessConnection: true,
        androidWirelessCandidates: [candidate],
        androidWirelessConnectionResults: [candidate.id: connected]
    )
    let model = testModel(coordinator: fake, initialDevices: [device])

    model.beginAddDeviceFlow()
    await model.chooseAddDeviceType(.android)
    let connection = Task { await model.connectSelectedAndroidWirelessDevice() }
    while await fake.connectedAndroidCandidateIDs.isEmpty {
        await Task.yield()
    }

    model.cancelMenuFlow()
    await model.refreshAddDeviceCandidates()

    #expect(model.activeFlow == .addDiscover(.android))
    #expect(await fake.androidWirelessBrowseCount == 1)
    #expect(await fake.connectedAndroidCandidateIDs == [candidate.id])

    await fake.resumeAndroidWirelessConnection()
    await connection.value

    #expect(model.activeFlow == .addEnroll(device.id, .android))
}

@MainActor
@Test func addDeviceFlowCompletesEnrollmentWithoutStartingAutomation() async {
    let defaults = UserDefaults.isolated()
    let device = fixtureDevice(
        name: "New Pixel", platform: .android, enrolled: false,
        automationReady: false, readiness: .needsAttention)
    let fake = FakeFleetCoordinator(
        devices: [device], androidWirelessCandidates: [androidWirelessCandidate(for: device)])
    let model = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])
    model.beginAddDeviceFlow()
    await model.chooseAddDeviceType(.android)
    model.continueSelectedConnectedAndroidWirelessDevice()
    await model.enrollAddDevice()
    guard case let .addDone(message) = model.activeFlow else {
        Issue.record("Enrollment should complete without optional automation setup")
        return
    }
    #expect(message.contains("open apps and links"))
    #expect(model.focusedDevice?.readiness == .online)
    #expect(model.focusedDeviceID == device.id)
    #expect(defaults.string(forKey: DeviceFleetKey.currentDeviceID.rawValue) == device.id.rawValue)
    await model.runAddDeviceAutomationCheck()
    #expect(await fake.preparedDeviceIDs.isEmpty)
    #expect(await fake.submittedRequests.isEmpty)
    model.stop()
}

@MainActor
@Test func explicitAutomationKeepsOperationBusyUntilPreparationCompletes() async {
    let device = fixtureDevice(name: "New Pixel", platform: .android, automationReady: false, readiness: .online)
    let fake = FakeFleetCoordinator(devices: [device], blocksPreparation: true)
    let model = testModel(coordinator: fake, initialDevices: [device])
    let automation = Task { await model.startAutomation(deviceID: device.id) }
    while await fake.preparedDeviceIDs.isEmpty { await Task.yield() }
    #expect(model.isWorking)
    #expect(model.currentActivity?.contains("Starting automation") == true)
    #expect(!model.canStartAutomation(deviceID: device.id))
    await fake.stopAllAutomation()
    await automation.value
    #expect(!model.isWorking)
    #expect(await fake.activeLeaseCount == 0)
}

@MainActor
@Test func cancellingAddDeviceFlowDoesNotEnrollOrRemoveAnything() async {
    let device = fixtureDevice(
        name: "New iPhone",
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, initialDevices: [device])

    model.beginAddDeviceFlow()
    model.selectAddDeviceType(.iPhone)
    model.cancelMenuFlow()

    #expect(model.activeFlow == nil)
    #expect(model.addSelectedDeviceType == nil)
    #expect(await fake.storedDevices.first?.isEnrolled == false)
    #expect(await fake.forgottenDeviceIDs.isEmpty)
}

@MainActor
@Test func addControlIsAlwaysTheFinalFleetPresentationItem() async {
    let second = fixtureDevice(name: "Zulu")
    let first = fixtureDevice(name: "Alpha")
    let fake = FakeFleetCoordinator(devices: [second, first])
    let model = testModel(coordinator: fake, initialDevices: [second, first])

    #expect(
        model.presentationItems
            == [
                .device(first),
                .device(second),
                .addDevice,
            ])

    let empty = testModel(coordinator: FakeFleetCoordinator(devices: []))
    #expect(empty.presentationItems == [.addDevice])
}

@MainActor
@Test func removeDeviceRequiresConfirmationAndCancelIsNonDestructive() async {
    let device = fixtureDevice(name: "iPhone XS", connections: [], readiness: .offline)
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, initialDevices: [device])

    model.beginRemoveDevice(device.id)
    #expect(model.activeFlow == .removeConfirmation(device.id))
    #expect(await fake.forgottenDeviceIDs.isEmpty)

    model.cancelMenuFlow()
    #expect(model.activeFlow == nil)
    #expect(await fake.forgottenDeviceIDs.isEmpty)
    #expect(model.devices.map(\.id) == [device.id])
}

@MainActor
@Test func confirmingRemoveDeviceForgetsOnlyTheNamedDevice() async {
    let removed = fixtureDevice(name: "Old iPhone", connections: [], readiness: .offline)
    let kept = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [removed, kept])
    let model = testModel(coordinator: fake, initialDevices: [removed, kept])

    model.beginRemoveDevice(removed.id)
    await model.confirmRemoveDevice()

    #expect(await fake.forgottenDeviceIDs == [removed.id])
    #expect(model.devices.map(\.id) == [kept.id])
    #expect(model.activeFlow == .removeDone(removed.name))
}

@MainActor
@Test func connectedRemovedDeviceStaysHiddenButRemainsAvailableToAddAfterRelaunch() async {
    let defaults = UserDefaults.isolated()
    let device = fixtureDevice(name: "Connected iPhone")
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])

    model.beginRemoveDevice(device.id)
    await model.confirmRemoveDevice()

    var rediscovered = device
    rediscovered.isEnrolled = false
    rediscovered.isAutomationReady = false
    rediscovered.readiness = .needsAttention
    await fake.replaceDevices([rediscovered])
    await model.refreshNow()

    #expect(model.devices == [rediscovered])
    #expect(model.presentationItems == [.addDevice])
    #expect(model.focusedDeviceID == nil)
    #expect(model.isDeviceRemovedFromFleet(rediscovered.id))

    let restored = testModel(
        coordinator: fake,
        defaults: defaults,
        initialDevices: [rediscovered]
    )
    #expect(restored.presentationItems == [.addDevice])
    #expect(restored.isDeviceRemovedFromFleet(rediscovered.id))
    restored.beginAddDeviceFlow()
    restored.selectAddDeviceType(.iPhone)
    await restored.continueAddDeviceType()
    #expect(restored.addDeviceCandidates.map(\.id) == [rediscovered.id])
}

@MainActor
@Test func reEnrollingARemovedDeviceRestoresItToTheFleetAndMakesItCurrent() async {
    let defaults = UserDefaults.isolated()
    let enrolled = fixtureDevice(name: "Connected iPhone")
    let fake = FakeFleetCoordinator(devices: [enrolled])
    let model = testModel(coordinator: fake, defaults: defaults, initialDevices: [enrolled])

    model.beginRemoveDevice(enrolled.id)
    await model.confirmRemoveDevice()

    var rediscovered = enrolled
    rediscovered.isEnrolled = false
    rediscovered.isAutomationReady = false
    rediscovered.readiness = .needsAttention
    await fake.replaceDevices([rediscovered])
    await model.refreshNow()

    model.beginAddDeviceFlow()
    model.selectAddDeviceType(.iPhone)
    await model.continueAddDeviceType()
    model.continueAddDeviceFlow()
    await model.enrollAddDevice()

    #expect(!model.isDeviceRemovedFromFleet(rediscovered.id))
    #expect(model.presentationItems == [.device(model.devices[0]), .addDevice])
    #expect(model.focusedDeviceID == rediscovered.id)
    #expect(model.focusedDevice?.isEnrolled == true)
}

@MainActor
@Test func successfulReEnrollmentUnsuppressesEvenWhenTheInventoryReloadFails() async {
    let device = fixtureDevice(name: "Connected iPhone")
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, initialDevices: [device])

    model.beginRemoveDevice(device.id)
    await model.confirmRemoveDevice()

    var rediscovered = device
    rediscovered.isEnrolled = false
    rediscovered.isAutomationReady = false
    rediscovered.readiness = .needsAttention
    await fake.replaceDevices([rediscovered])
    await model.refreshNow()
    model.beginAddDeviceFlow()
    model.selectAddDeviceType(.iPhone)
    await model.continueAddDeviceType()
    model.continueAddDeviceFlow()
    await fake.setInventoryReadsFail(true)

    await model.enrollAddDevice()

    #expect(!model.isDeviceRemovedFromFleet(device.id))
    #expect(model.presentationOrderedDevices.map(\.id) == [device.id])
    #expect(model.focusedDeviceID == device.id)
    #expect(model.focusedDevice?.isEnrolled == true)
}

@MainActor
@Test func successfulRemovalSuppressesEvenWhenTheInventoryReloadFails() async {
    let defaults = UserDefaults.isolated()
    let device = fixtureDevice(name: "Connected iPad", formFactor: .tablet)
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])
    model.beginRemoveDevice(device.id)
    await fake.setInventoryReadsFail(true)

    await model.confirmRemoveDevice()

    #expect(model.isDeviceRemovedFromFleet(device.id))
    #expect(model.presentationItems == [.addDevice])
    #expect(model.activeFlow == .removeDone(device.name))
    let restored = testModel(
        coordinator: fake,
        defaults: defaults,
        initialDevices: [device]
    )
    #expect(restored.presentationItems == [.addDevice])
}

@MainActor
@Test func deviceIconOverridePersistsAcrossRefreshAndRelaunch() async throws {
    let defaults = UserDefaults.isolated()
    let device = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])
    let override = try #require(model.availableDeviceIcons.first(where: { $0.symbol == "iphone" }))

    model.setDeviceIcon(override.symbol, for: device.id)
    await model.refreshNow()

    #expect(model.iconSymbol(for: device) == "iphone")
    #expect(model.iconOverrideTitle(for: device.id) == override.title)

    let restored = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])
    #expect(restored.iconSymbol(for: device) == "iphone")
}

@MainActor
@Test func deviceIconMenuIncludesTheVerifiedPhoneAndTabletRange() async {
    let model = testModel(coordinator: FakeFleetCoordinator(devices: []))
    let symbols = Set(model.availableDeviceIcons.compactMap(\.symbol))

    #expect(
        symbols.isSuperset(
            of: [
                "iphone", "iphone.gen1", "iphone.gen2", "iphone.gen3", "iphone.sizes",
                "ipad", "ipad.gen1", "ipad.gen2", "ipad.landscape", "ipad.gen2.landscape",
                "smartphone", "rectangle.portrait", "rectangle.portrait.fill",
            ]))
}

@MainActor
@Test func invalidOrMissingDeviceIconFallsBackSafely() async {
    let defaults = UserDefaults.isolated()
    let device = fixtureDevice(name: "Pixel", platform: .android)
    let invalid = [device.id.rawValue: "symbol.that.does.not.exist"]
    let data = try! JSONEncoder().encode(invalid)
    defaults.set(String(data: data, encoding: .utf8), forKey: DeviceFleetKey.deviceIconOverrides.rawValue)
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])

    #expect(model.iconSymbol(for: device) == device.defaultIconSymbol)
    #expect(model.deviceIconOverride(for: device.id) == nil)
    model.setDeviceIcon("still.not.valid", for: device.id)
    #expect(model.iconSymbol(for: device) == device.defaultIconSymbol)
}

@MainActor
@Test func confirmedRemovalClearsTheStableDeviceIconOverride() async throws {
    let defaults = UserDefaults.isolated()
    let device = fixtureDevice(name: "Old iPad", formFactor: .tablet)
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])
    let override = try #require(model.availableDeviceIcons.first(where: { $0.symbol == "iphone" }))
    model.setDeviceIcon(override.symbol, for: device.id)

    model.beginRemoveDevice(device.id)
    await model.confirmRemoveDevice()

    let encoded = try #require(defaults.string(forKey: DeviceFleetKey.deviceIconOverrides.rawValue))
    let saved = try JSONDecoder().decode([String: String].self, from: Data(encoded.utf8))
    #expect(saved[device.id.rawValue] == nil)
}

@MainActor
@Test func contextActionsAcceptEnrolledSetupAndOfflineDevices() async throws {
    let enrolled = fixtureDevice(name: "Ready")
    let setup = fixtureDevice(
        name: "Setup",
        platform: .android,
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    let offline = fixtureDevice(name: "Offline", connections: [], readiness: .offline)
    let fake = FakeFleetCoordinator(devices: [enrolled, setup, offline])
    let model = testModel(coordinator: fake, initialDevices: [enrolled, setup, offline])
    let override = try #require(model.availableDeviceIcons.first(where: { $0.symbol == "iphone" }))

    for device in [enrolled, setup, offline] {
        model.setDeviceIcon(override.symbol, for: device.id)
        #expect(model.iconSymbol(for: device) == "iphone")
        model.beginRemoveDevice(device.id)
        #expect(model.activeFlow == .removeConfirmation(device.id))
        model.cancelMenuFlow()
    }

    #expect(await fake.forgottenDeviceIDs.isEmpty)
}

@MainActor
@Test func urlActionUsesMenuOwnerAndTargetsOnlyTheCurrentDevice() async {
    let online = fixtureDevice(name: "iPhone")
    let offline = fixtureDevice(name: "iPhone XS", connections: [], readiness: .offline)
    let fake = FakeFleetCoordinator(devices: [online, offline])
    let model = testModel(coordinator: fake, initialDevices: [online, offline])
    model.chooseDevice(online.id)
    model.urlText = "https://example.com/device-test"

    await model.performURLAction()

    let request = await fake.submittedRequests.first
    #expect(request?.owner == "menu")
    #expect(request?.target == .devices([online.id]))
    #expect(request?.command == .openURL("https://example.com/device-test"))
    #expect(model.lastOutcome(for: online.id)?.status == .succeeded)
    #expect(model.lastOutcome(for: offline.id) == nil)
    #expect(model.errorMessage == nil)
}

@MainActor
@Test func invalidLocalURLNeverReachesCoordinator() async {
    let device = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)
    model.urlText = "http://device-fleet.localhost"

    await model.performURLAction()

    #expect(await fake.submittedRequests.isEmpty)
    #expect(model.errorMessage?.contains("only reachable from this Mac") == true)
    #expect(model.urlHistory.isEmpty)
}

@MainActor
@Test func bareURLIsNormalizedBeforeMenuJobSubmission() async {
    let device = fixtureDevice(name: "iPhone 15")
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)
    model.urlText = "  example.org/member  "

    await model.performURLAction()

    #expect(model.urlText == "https://example.org/member")
    #expect(await fake.submittedRequests.first?.command == .openURL("https://example.org/member"))
    #expect(model.urlHistory == ["https://example.org/member"])
}

@MainActor
@Test func urlHistoryKeepsFiveUniqueCanonicalAddressesMostRecentFirst() async {
    let device = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)

    for index in 1...6 {
        model.urlText = "example.com/page-\(index)"
        await model.performURLAction()
    }
    model.urlText = "  example.com/page-3  "
    await model.performURLAction()

    #expect(
        model.urlHistory
            == [
                "https://example.com/page-3",
                "https://example.com/page-6",
                "https://example.com/page-5",
                "https://example.com/page-4",
                "https://example.com/page-2",
            ])
}

@MainActor
@Test func urlHistoryPersistsAcrossModelRelaunch() async {
    let defaults = UserDefaults.isolated()
    let device = fixtureDevice(name: "iPhone")
    let fake = FakeFleetCoordinator(devices: [device])
    let initial = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])
    initial.chooseDevice(device.id)
    initial.urlText = "example.com/device-test"
    await initial.performURLAction()

    let restored = testModel(coordinator: fake, defaults: defaults, initialDevices: [device])

    #expect(restored.urlHistory == ["https://example.com/device-test"])
}

@MainActor
@Test func selectingURLHistoryOnlyRefillsTheField() async {
    let device = fixtureDevice(name: "iPhone")
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)
    model.urlText = "example.com/first"
    await model.performURLAction()
    model.urlText = ""

    model.selectHistoryURL("https://example.com/first")

    #expect(model.urlText == "https://example.com/first")
    #expect(await fake.submittedRequests.count == 1)
}

@MainActor
@Test func rejectedURLSubmissionDoesNotEnterHistory() async {
    let device = fixtureDevice(name: "iPhone")
    let fake = FakeFleetCoordinator(devices: [device], submissionErrorMessage: "Coordinator is stopping")
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)
    model.urlText = "example.com/rejected"

    await model.performURLAction()

    #expect(model.urlHistory.isEmpty)
    #expect(model.errorMessage == "Coordinator is stopping")
}

@MainActor
@Test func acceptedURLJobEntersHistoryEvenWhenTheDeviceResultFails() async {
    let device = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [device], failingDeviceIDs: [device.id])
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)
    model.urlText = "example.com/failing-device"

    await model.performURLAction()

    #expect(model.urlHistory == ["https://example.com/failing-device"])
    #expect(model.lastOutcome(for: device.id)?.status == .failed)
}

@MainActor
@Test func enrollmentThenAutomationCheckDrivesReadiness() async {
    let newDevice = fixtureDevice(
        name: "New Android",
        platform: .android,
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention
    )
    let defaults = UserDefaults.isolated()
    let fake = FakeFleetCoordinator(devices: [newDevice])
    let model = testModel(coordinator: fake, defaults: defaults, initialDevices: [newDevice])
    model.chooseDevice(newDevice.id)

    await model.enrollFocusedDevice()
    #expect(model.focusedDevice?.isEnrolled == true)
    #expect(model.targetDevices.map(\.id) == [newDevice.id])
    #expect(defaults.string(forKey: DeviceFleetKey.currentDeviceID.rawValue) == newDevice.id.rawValue)
    #expect(model.focusedDevice?.isAutomationReady == false)
    #expect(model.focusedDevice?.readiness == .online)

    await model.prepareFocusedAutomation()
    #expect(await fake.preparedDeviceIDs == [newDevice.id])
    #expect(model.focusedDevice?.isAutomationReady == true)
    #expect(model.focusedDevice?.readiness == .ready)

}

@MainActor
@Test func contextAutomationLifecyclePreservesSelectionAndProvidesUnlockGuidance() async {
    let selected = fixtureDevice(name: "Selected Pixel", platform: .android)
    let other = fixtureDevice(name: "Other iPhone", automationReady: false, readiness: .online)
    let fake = FakeFleetCoordinator(devices: [selected, other])
    let model = testModel(coordinator: fake, initialDevices: [selected, other])
    model.chooseDevice(selected.id)
    let selection = model.selectedDeviceIDs
    let focus = model.focusedDeviceID

    #expect(model.canStartAutomation(deviceID: other.id))
    #expect(!model.canStopAutomation(deviceID: other.id))
    #expect(model.automationUnlockGuidance.contains("enter it on the device"))
    await model.startAutomation(deviceID: other.id)
    #expect(await fake.preparedDeviceIDs == [other.id])
    #expect(model.canStopAutomation(deviceID: other.id))
    #expect(!model.canStartAutomation(deviceID: other.id))
    #expect(model.selectedDeviceIDs == selection)
    #expect(model.focusedDeviceID == focus)
    await model.stopAutomation(deviceID: other.id)
    #expect(await fake.stoppedDeviceIDs == [other.id])
    #expect(model.devices.first(where: { $0.id == other.id })?.readiness == .online)
    #expect(model.selectedDeviceIDs == selection)
    #expect(model.focusedDeviceID == focus)
    #expect(await fake.activeLeaseCount == 0)
}

@MainActor
@Test func passiveSelectionRefreshAndSettingsDoNotStartInactiveAppleAutomation() async {
    let apple = fixtureDevice(name: "Quiet iPhone", automationReady: false, readiness: .online)
    let fake = FakeFleetCoordinator(devices: [apple])
    let model = testModel(coordinator: fake, initialDevices: [apple])
    model.chooseDevice(apple.id)
    await model.refreshSelectedDevicePreferences()
    await model.refreshNow()
    await model.refreshSelectedDevicePreferences()
    #expect(await fake.preparedDeviceIDs.isEmpty)
    #expect(await fake.submittedRequests.isEmpty)
    #expect(model.selectedAppearanceState == .unknown)
    #expect(model.canChangeSelectedAppearance)
    #expect(model.statusText == "1 here")
}

@MainActor
@Test func passiveMixedSettingsReadSkipsInactiveAppleButExplicitAppearanceIncludesIt() async {
    let apple = fixtureDevice(name: "Quiet iPhone", automationReady: false, readiness: .online)
    let android = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(
        devices: [apple, android],
        preferenceResults: [
            apple.id: DevicePreferences(appearance: .light, canSetAppearance: true),
            android.id: DevicePreferences(appearance: .light, canSetAppearance: true),
        ]
    )
    let model = testModel(coordinator: fake, initialDevices: [apple, android])
    model.chooseDevice(apple.id)
    model.chooseDevice(android.id, mode: .toggle)
    await model.refreshSelectedDevicePreferences()
    #expect(await fake.submittedRequests.first?.target == .devices([android.id]))
    #expect(model.selectedAppearanceState == .unknown)
    await model.toggleSelectedAppearance()
    let request = await fake.submittedRequests.last
    #expect(request?.command == .setAppearance(.dark))
    guard case let .devices(targetIDs) = request?.target else {
        Issue.record("Expected explicit per-device targets")
        return
    }
    #expect(Set(targetIDs) == Set([apple.id, android.id]))
    #expect(await fake.preparedDeviceIDs.isEmpty)
    #expect(model.selectedAppearanceState == .dark)
}

@MainActor
@Test func explicitAppearancePreparationShowsUnlockGuidanceAndStopInvalidatesReadback() async {
    let apple = fixtureDevice(name: "Quiet iPhone", automationReady: false, readiness: .online)
    let fake = FakeFleetCoordinator(
        devices: [apple],
        preferenceResults: [
            apple.id: DevicePreferences(appearance: .light, canSetAppearance: true)
        ], blocksSubmission: true)
    let model = testModel(coordinator: fake, initialDevices: [apple])
    model.chooseDevice(apple.id)
    let action = Task { await model.toggleSelectedAppearance() }
    while await fake.submittedRequests.isEmpty { await Task.yield() }
    #expect(model.currentActivity?.contains("Starting full control") == true)
    #expect(model.selectedAppearanceState == .unknown)
    await fake.resumeSubmission()
    await action.value
    #expect(model.selectedAppearanceState == .dark)
    await model.stopAutomation(deviceID: apple.id)
    #expect(model.selectedAppearanceState == .unknown)
    await model.refreshSelectedDevicePreferences()
    #expect(await fake.submittedRequests.count == 1)
}

@MainActor
@Test(arguments: [DevicePreferenceAvailability.unsupported, .available])
func explicitlyUnsupportedAppleAppearanceIsNotIncludedInWrites(availability: DevicePreferenceAvailability) async {
    let apple = fixtureDevice(name: "Unsupported iPhone")
    let fake = FakeFleetCoordinator(
        devices: [apple],
        preferenceResults: [
            apple.id: DevicePreferences(appearanceAvailability: availability)
        ])
    let model = testModel(coordinator: fake, initialDevices: [apple])
    model.chooseDevice(apple.id)
    await model.refreshSelectedDevicePreferences()
    #expect(!model.canChangeSelectedAppearance)
    #expect(model.selectedAppearanceState == .unavailable)
    #expect(model.appearanceSelectionNote?.contains("unsupported") == true)
    await model.toggleSelectedAppearance()
    #expect(await fake.submittedRequests.count == 1)
}

@MainActor
@Test func onlineHeaderRetainsRealSetupAndAutomationFailuresAsAttention() {
    let online = fixtureDevice(name: "Online iPhone", automationReady: false, readiness: .online)
    var failure = fixtureDevice(name: "Failed iPhone", automationReady: false, readiness: .needsAttention)
    failure.statusDetail = "Automation failed; unlock the device and try again"
    var unpaired = fixtureDevice(name: "Unpaired", automationReady: false, readiness: .needsAttention)
    unpaired.isPaired = false
    let devices = [online, failure, unpaired]
    let model = testModel(coordinator: FakeFleetCoordinator(devices: devices), initialDevices: devices)
    #expect(model.statusText == "3 here")
    #expect(model.canStartAutomation(deviceID: failure.id))
    #expect(!model.canStartAutomation(deviceID: unpaired.id))
}

@MainActor
@Test func focusedPowerActionTargetsOnlyThatDevice() async {
    let first = fixtureDevice(name: "iPhone", capabilities: [.lock, .unlock])
    let second = fixtureDevice(name: "Pixel", platform: .android, capabilities: [.lock, .restart])
    let fake = FakeFleetCoordinator(devices: [first, second])
    let model = testModel(coordinator: fake, initialDevices: [first, second])
    model.chooseDevice(second.id)

    await model.performFocusedAction(.restart)

    let request = await fake.submittedRequests.first
    #expect(request?.target == .devices([second.id]))
    #expect(request?.owner == "menu")
    #expect(request?.command == .restart)
}

@MainActor
@Test func focusedPowerActionRejectsAnUnenrolledCurrentDeviceWithoutRerouting() async {
    let ready = fixtureDevice(name: "Ready iPhone")
    let setup = fixtureDevice(
        name: "Setup Pixel",
        platform: .android,
        enrolled: false,
        automationReady: false,
        readiness: .needsAttention,
        capabilities: [.lock]
    )
    let fake = FakeFleetCoordinator(devices: [ready, setup])
    let model = testModel(coordinator: fake, initialDevices: [ready, setup])
    model.chooseDevice(setup.id)

    await model.performFocusedAction(.lock)

    #expect(model.focusedDeviceID == setup.id)
    #expect(await fake.submittedRequests.isEmpty)
    #expect(model.errorMessage == "Choose a reachable enrolled device")
}

@MainActor
@Test func installTargetsOnlyDevicesMatchingTheArtifactPlatform() async {
    let apple = fixtureDevice(name: "iPhone")
    let android = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [apple, android])
    let model = testModel(coordinator: fake, initialDevices: [apple, android])
    model.chooseDevice(android.id)
    model.artifactPath = "/tmp/DeviceFleetFixture.apk"
    model.applicationIdentifier = "org.example.review.fixture"

    await model.performInstallAction()

    let request = await fake.submittedRequests.first
    #expect(request?.target == .devices([android.id]))
    #expect(request?.owner == "menu")
    #expect(
        request?.command
            == .installApp(
                AppArtifact(
                    platform: .android,
                    path: "/tmp/DeviceFleetFixture.apk",
                    applicationIdentifier: "org.example.review.fixture"
                )))
}

@MainActor
@Test func invalidInstallInputsNeverReachCoordinator() async {
    let apple = fixtureDevice(name: "iPhone")
    let android = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [apple, android])
    let model = testModel(coordinator: fake, initialDevices: [apple, android])
    model.chooseDevice(apple.id)
    model.artifactPath = "/tmp/DeviceFleetFixture.apk"
    model.applicationIdentifier = "   "

    await model.performInstallAction()
    #expect(model.errorMessage == "Enter an application identifier")
    #expect(await fake.submittedRequests.isEmpty)

    model.applicationIdentifier = "org.example.review.fixture"
    #expect(model.hasArtifactPlatformMismatch)
    #expect(model.canInstallArtifact == false)
    await model.performInstallAction()
    #expect(model.errorMessage == "No selected reachable, enrolled Android device can install this app")
    #expect(await fake.submittedRequests.isEmpty)
}

@MainActor
@Test func clickedOfflineDeviceRemainsCurrentAndCannotRerouteAnAction() async {
    let ready = fixtureDevice(name: "Ready Pixel", platform: .android)
    let offline = fixtureDevice(name: "Offline iPhone", connections: [], readiness: .offline)
    let fake = FakeFleetCoordinator(devices: [ready, offline])
    let model = testModel(coordinator: fake, initialDevices: [ready, offline])
    model.chooseDevice(offline.id)
    model.urlText = "example.com/offline"

    await model.performURLAction()

    #expect(model.focusedDeviceID == offline.id)
    #expect(model.actionableTargetCount == 0)
    #expect(await fake.submittedRequests.isEmpty)
    #expect(model.errorMessage == "Choose a reachable enrolled device")
}

@MainActor
@Test func validatedControlsAreRecordedGranularlyAndAppleShutdownIsRejected() async {
    let apple = fixtureDevice(
        name: "iPhone",
        capabilities: FleetDevice.baselineCapabilities(for: .apple)
    )
    let fake = FakeFleetCoordinator(devices: [apple])
    let model = testModel(coordinator: fake, initialDevices: [apple])
    model.chooseDevice(apple.id)

    await model.recordFocusedControlAsValidated(.lock)
    #expect(model.focusedDevice?.capabilities.contains(.lock) == true)
    #expect(await fake.validatedControlSets == [[.lock]])

    await model.recordFocusedControlAsValidated(.shutdown)
    #expect(model.errorMessage == "Apple device shutdown is unavailable")
    #expect(await fake.validatedControlSets == [[.lock]])
}

@MainActor
@Test func automationCheckRespectsAnotherOwnersLease() async {
    var reserved = fixtureDevice(name: "Reserved iPhone")
    reserved.readiness = .reserved
    reserved.isAutomationReady = false
    reserved.statusDetail = "Reserved by agent/test"
    let fake = FakeFleetCoordinator(
        devices: [reserved],
        reservedDeviceOwners: [reserved.id: "agent/test"]
    )
    let model = testModel(coordinator: fake, initialDevices: [reserved])
    model.chooseDevice(reserved.id)

    await model.prepareFocusedAutomation()

    #expect(await fake.preparedDeviceIDs.isEmpty)
    #expect(model.errorMessage?.contains("reserved by agent/test") == true)
}

@MainActor
@Test func automationCheckHidesRawHTTPPayloadAndKeepsTheExactError() async {
    let device = fixtureDevice(name: "Pixel", platform: .android, automationReady: false)
    let rawFailure = """
        Appium session creation failed with HTTP 500:
        {"value":{"error":"unknown error","message":"Could not create session","stacktrace":"WebDriverError: connection refused"}}
        """
    let candidate = androidWirelessCandidate(for: device)
    let fake = FakeFleetCoordinator(
        devices: [device],
        preparationErrorMessage: rawFailure,
        androidWirelessCandidates: [candidate]
    )
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)

    await model.prepareFocusedAutomation()

    #expect(model.presentedError == "Full control didn’t start")
    #expect(
        model.errorMessage
            == "Fleet doesn’t recognise the error, so it can’t say what to fix."
    )
    #expect(model.errorMessage?.contains("HTTP 500") == false)
    #expect(model.errorMessage?.contains("{") == false)
    #expect(model.errorPresentation?.code == "transport_error")
    #expect(model.exactErrorWords?.contains("Code: transport_error") == true)
    #expect(model.exactErrorWords?.contains(rawFailure) == true)

    await model.refreshNow()

    #expect(model.errorMessage == nil)
    #expect(model.shownError == nil)
}

@Test func automationTimeoutOffersConciseRetryAndKeepsTheExactError() {
    let rawMessage =
        "WebDriverAgent did not finish starting within 180 seconds. Appium returned HTTP 500 with a transport stack trace."

    let presentation = DeviceFleetErrorPresentation.make(
        rawMessage: rawMessage,
        code: "transport_error",
        activity: "Checking automation on iPhone 15 Pro"
    )

    #expect(presentation.title == "Full control didn’t start")
    #expect(
        presentation.message
            == "Fleet’s helper took too long to start on the device. Try again. The first start is the slowest."
    )
    #expect(presentation.message.contains("HTTP 500") == false)
    #expect(presentation.exactWords?.contains("Code: transport_error") == true)
    #expect(presentation.exactWords?.contains(rawMessage) == true)
}

@Test func automationFailuresPreserveSpecificXcodeAndSigningRecoverySteps() {
    let sdkMessage =
        "Installed Xcode iOS SDK 26.2 does not support iPhone 15 Pro on iOS 27.0. Install an Xcode version with iOS 27 device support, then run the automation check again."
    let signingMessage =
        "Apple automation signing is unavailable. Sign Fleet with an Apple Development team, then run the automation check again."

    let sdk = DeviceFleetErrorPresentation.make(
        rawMessage: sdkMessage,
        code: "transport_error",
        activity: "Checking automation on iPhone 15 Pro"
    )
    let signing = DeviceFleetErrorPresentation.make(
        rawMessage: signingMessage,
        code: "transport_error",
        activity: "Checking automation on iPhone 15 Pro"
    )

    #expect(sdk.title == "Full control didn’t start")
    #expect(sdk.message == sdkMessage)
    #expect(signing.message == "Sign Fleet with an Apple Development team, then try again.")
}

@MainActor
@Test func genericHTMLFailureUsesRecoveryCopyAndPreservesTechnicalDetails() async {
    let device = fixtureDevice(name: "Pixel", platform: .android)
    let rawFailure = """
        Request failed with HTTP 502
        <!doctype html><html><body>upstream unavailable</body></html>
        """
    let fake = FakeFleetCoordinator(devices: [device], submissionErrorMessage: rawFailure)
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)
    model.urlText = "https://example.com"

    await model.performURLAction()

    #expect(model.presentedError == "Couldn’t open URL")
    #expect(model.errorMessage == "That didn’t work. Try again.")
    #expect(model.errorMessage?.contains("html") == false)
    #expect(model.errorPresentation?.code == "invalid_device")
    #expect(model.exactErrorWords?.contains("Code: invalid_device") == true)
    #expect(model.exactErrorWords?.contains("upstream unavailable") == true)
}

@Test func technicalDetailsAreSanitizedForOutcomeAndAccessibilitySurfaces() {
    let payloads = [
        #"{"value":{"error":"unknown error","stacktrace":"line one\nline two"}}"#,
        #"Server response: {"error":"upstream unavailable"}"#,
        #"Server response: { "error": "unauthorized" }"#,
        "Server response: [401, 403]",
        "HTTP 401: authentication failed",
        "Proxy response: <html><body>Bad gateway</body></html>",
        String(repeating: "backend failure ", count: 30),
    ]

    for payload in payloads {
        let safeDetail = DeviceFleetErrorPresentation.safeDetail(payload, activity: "Device action")
        #expect(safeDetail == "That didn’t work. Try again.")
        #expect(safeDetail != payload)
    }
}

@MainActor
@Test func explicitAutomationFailureKeepsTheExactErrorWithoutReopeningEnrollment() async {
    let device = fixtureDevice(name: "Galaxy", platform: .android, automationReady: false, readiness: .online)
    let rawFailure = #"Appium failed with HTTP 500: { "error": "session not created" }"#
    let fake = FakeFleetCoordinator(devices: [device], preparationErrorMessage: rawFailure)
    let model = testModel(coordinator: fake, initialDevices: [device])
    let selection = model.selectedDeviceIDs
    await model.startAutomation(deviceID: device.id)
    #expect(model.presentedError == "Full control didn’t start")
    #expect(model.activeFlow == nil)
    #expect(model.devices.first?.readiness == .needsAttention)
    #expect(model.selectedDeviceIDs == selection)
    #expect(model.exactErrorWords?.contains("HTTP 500") == true)
    #expect(await fake.activeLeaseCount == 0)
}

@MainActor
@Test func refreshPrunesSelectionAndFocusWhenInventoryChanges() async {
    let removed = fixtureDevice(name: "Removed iPhone")
    let remaining = fixtureDevice(name: "Remaining Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [removed, remaining])
    let model = testModel(coordinator: fake, initialDevices: [removed, remaining])
    model.chooseDevice(removed.id)

    await fake.replaceDevices([remaining])
    await model.refreshNow()

    #expect(model.focusedDeviceID == remaining.id)
    #expect(model.targetDevices.isEmpty)
}

@MainActor
@Test func stopCleansUpOwnedAutomation() async {
    let fake = FakeFleetCoordinator(devices: [])
    let model = testModel(coordinator: fake)

    model.stop()

    #expect(await fake.shutdownCount == 1)
}

@MainActor
@Test func stopReleasesAnActiveMenuReadinessLease() async {
    let device = fixtureDevice(name: "iPhone awaiting automation", automationReady: false)
    let fake = FakeFleetCoordinator(devices: [device], blocksPreparation: true)
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)

    let preparation = Task { await model.prepareFocusedAutomation() }
    while await fake.activeLeaseCount == 0 {
        await Task.yield()
    }

    model.stop()
    await preparation.value

    #expect(await fake.activeLeaseCount == 0)
    #expect(await fake.shutdownCount == 1)
}

@MainActor
private func testModel(
    coordinator: FakeFleetCoordinator,
    defaults: UserDefaults = .isolated(),
    initialDevices: [FleetDevice] = [],
    initiallyLoading: Bool = false
) -> DeviceFleetModel {
    DeviceFleetModel(
        defaults: defaults,
        loginItem: NullLoginItem(),
        coordinator: coordinator,
        startsIPC: false,
        refreshInterval: nil,
        statusRefreshInterval: nil,
        initialDevices: initialDevices,
        initiallyLoading: initiallyLoading
    )
}

private func fixtureDevice(
    name: String,
    platform: DevicePlatform = .apple,
    formFactor: DeviceFormFactor = .phone,
    enrolled: Bool = true,
    automationReady: Bool = true,
    connections: Set<DeviceConnection> = [.wifi],
    readiness: DeviceReadiness = .ready,
    capabilities: Set<DeviceCapability> = Set(DeviceCapability.allCases)
) -> FleetDevice {
    FleetDevice(
        id: DeviceID(platform: platform, nativeIdentifier: "fixture-\(name)"),
        nativeIdentifier: "fixture-\(name)",
        name: name,
        model: name,
        platform: platform,
        formFactor: formFactor,
        osVersion: "26.0",
        connections: connections,
        readiness: readiness,
        capabilities: capabilities,
        lastSeen: Date(timeIntervalSince1970: 1_789_120_800),
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: automationReady,
        isEnrolled: enrolled
    )
}

private func androidWirelessCandidate(
    for device: FleetDevice,
    instance: String = "a1b2c3"
) -> AndroidWirelessCandidate {
    let prefix = "\(DevicePlatform.android.rawValue):"
    let serial =
        device.id.rawValue.hasPrefix(prefix)
        ? String(device.id.rawValue.dropFirst(prefix.count)) : device.id.rawValue
    return AndroidWirelessCandidate(
        serviceName: "adb-\(serial)-\(instance)",
        displayName: "Android phone",
        serialHint: serial
    )
}

private actor FakeFleetCoordinator: DeviceFleetCoordinating {
    var storedDevices: [FleetDevice]
    var submittedRequests: [FleetJobRequest] = []
    var preparedDeviceIDs: [DeviceID] = []
    var stoppedDeviceIDs: [DeviceID] = []
    var stopAllCount = 0
    var shutdownCount = 0
    var discoveryCount = 0
    var activityContinuations: [AsyncStream<Void>.Continuation] = []
    var snapshotCount = 0
    var healthListCount = 0
    var androidWirelessBrowseCount = 0
    var connectedAndroidCandidateIDs: [String] = []
    var validatedControlSets: [Set<DeviceCapability>] = []
    var forgottenDeviceIDs: [DeviceID] = []
    var inventoryReadsFail = false
    var failingDeviceIDs: Set<DeviceID>
    let reservedDeviceOwners: [DeviceID: String]
    let blocksPreparation: Bool
    let blocksAndroidWirelessBrowse: Bool
    let blocksAndroidWirelessConnection: Bool
    let preparationErrorMessage: String?
    let androidWirelessConnectionErrorMessage: String?
    let submissionErrorMessage: String?
    var blocksSubmission: Bool
    let androidWirelessCandidates: [AndroidWirelessCandidate]
    let androidWirelessConnectionResults: [String: FleetDevice]
    var preferenceResults: [DeviceID: DevicePreferences]
    private var jobs: [UUID: FleetJob] = [:]
    private var leases: [UUID: DeviceLease] = [:]
    private var prepareContinuation: CheckedContinuation<Void, Never>?
    private var androidBrowseContinuation: CheckedContinuation<Void, Never>?
    private var androidConnectionContinuation: CheckedContinuation<Void, Never>?
    private var submissionContinuation: CheckedContinuation<Void, Never>?

    var activeLeaseCount: Int { leases.count }

    init(
        devices: [FleetDevice],
        failingDeviceIDs: Set<DeviceID> = [],
        reservedDeviceOwners: [DeviceID: String] = [:],
        blocksPreparation: Bool = false,
        blocksAndroidWirelessBrowse: Bool = false,
        blocksAndroidWirelessConnection: Bool = false,
        preparationErrorMessage: String? = nil,
        androidWirelessConnectionErrorMessage: String? = nil,
        androidWirelessCandidates: [AndroidWirelessCandidate] = [],
        androidWirelessConnectionResults: [String: FleetDevice] = [:],
        preferenceResults: [DeviceID: DevicePreferences] = [:],
        blocksSubmission: Bool = false,
        submissionErrorMessage: String? = nil
    ) {
        storedDevices = devices
        self.failingDeviceIDs = failingDeviceIDs
        self.reservedDeviceOwners = reservedDeviceOwners
        self.blocksPreparation = blocksPreparation
        self.blocksAndroidWirelessBrowse = blocksAndroidWirelessBrowse
        self.blocksAndroidWirelessConnection = blocksAndroidWirelessConnection
        self.preparationErrorMessage = preparationErrorMessage
        self.androidWirelessConnectionErrorMessage = androidWirelessConnectionErrorMessage
        self.androidWirelessCandidates = androidWirelessCandidates
        self.androidWirelessConnectionResults = androidWirelessConnectionResults
        self.preferenceResults = preferenceResults
        self.blocksSubmission = blocksSubmission
        self.submissionErrorMessage = submissionErrorMessage
    }

    func devices() async throws -> [FleetDevice] {
        healthListCount += 1
        return try await snapshotDevices()
    }

    func activityUpdates() async -> AsyncStream<Void> {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        activityContinuations.append(pair.continuation)
        return pair.stream
    }

    func emitActivity(devices: [FleetDevice]) {
        storedDevices = devices
        for continuation in activityContinuations { continuation.yield(()) }
    }

    func snapshotDevices() async throws -> [FleetDevice] {
        snapshotCount += 1
        if inventoryReadsFail {
            throw DeviceFleetError.invalidDevice("Inventory temporarily unavailable")
        }
        return storedDevices
    }

    func setInventoryReadsFail(_ shouldFail: Bool) {
        inventoryReadsFail = shouldFail
    }

    func replaceDevices(_ devices: [FleetDevice]) {
        storedDevices = devices
    }

    func replacePreferenceResults(_ results: [DeviceID: DevicePreferences]) {
        preferenceResults = results
    }

    func setFailingDeviceIDs(_ deviceIDs: Set<DeviceID>) {
        failingDeviceIDs = deviceIDs
    }

    func discover() async throws -> [FleetDevice] {
        discoveryCount += 1
        return storedDevices
    }

    func browseAndroidWirelessDevices() async throws -> [AndroidWirelessCandidate] {
        androidWirelessBrowseCount += 1
        if blocksAndroidWirelessBrowse {
            await withCheckedContinuation { continuation in
                androidBrowseContinuation = continuation
            }
        }
        return androidWirelessCandidates
    }

    func connectAndroidWirelessDevice(_ candidate: AndroidWirelessCandidate) async throws -> FleetDevice {
        connectedAndroidCandidateIDs.append(candidate.id)
        if blocksAndroidWirelessConnection {
            await withCheckedContinuation { continuation in
                androidConnectionContinuation = continuation
            }
        }
        if let androidWirelessConnectionErrorMessage {
            throw DeviceFleetError.transport(androidWirelessConnectionErrorMessage)
        }
        if let result = androidWirelessConnectionResults[candidate.id] {
            if let index = storedDevices.firstIndex(where: { $0.id == result.id }) {
                storedDevices[index] = result
            } else {
                storedDevices.append(result)
            }
            return result
        }
        guard
            let serialHint = candidate.serialHint,
            let index = storedDevices.firstIndex(where: {
                $0.id == DeviceID(platform: .android, nativeIdentifier: serialHint)
            })
        else {
            throw DeviceFleetError.invalidDevice("Search again and choose the Android phone once more")
        }
        storedDevices[index].connections = [.wifi]
        storedDevices[index].recomputeReadiness()
        return storedDevices[index]
    }

    func resumeAndroidWirelessBrowse() {
        androidBrowseContinuation?.resume()
        androidBrowseContinuation = nil
    }

    func resumeAndroidWirelessConnection() {
        androidConnectionContinuation?.resume()
        androidConnectionContinuation = nil
    }

    func enroll(
        deviceID: DeviceID,
        automationReady: Bool,
        validatedControls: Set<DeviceCapability>
    ) async throws -> FleetDevice {
        guard let index = storedDevices.firstIndex(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        storedDevices[index].isEnrolled = true
        storedDevices[index].isAutomationReady = automationReady
        validatedControlSets.append(validatedControls)
        storedDevices[index].capabilities.formUnion(validatedControls)
        storedDevices[index].recomputeReadiness()
        return storedDevices[index]
    }

    func prepareAutomation(deviceID: DeviceID) async throws -> FleetDevice {
        guard let index = storedDevices.firstIndex(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        preparedDeviceIDs.append(deviceID)
        if let preparationErrorMessage {
            storedDevices[index].isAutomationReady = false
            storedDevices[index].readiness = .needsAttention
            storedDevices[index].statusDetail = "Automation failed: " + preparationErrorMessage
            throw DeviceFleetError.transport(preparationErrorMessage)
        }
        if blocksPreparation {
            await withCheckedContinuation { continuation in
                prepareContinuation = continuation
            }
        }
        storedDevices[index].isAutomationReady = true
        storedDevices[index].recomputeReadiness()
        return storedDevices[index]
    }

    func stopAutomation(deviceID: DeviceID) async throws -> FleetDevice {
        guard let index = storedDevices.firstIndex(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        stoppedDeviceIDs.append(deviceID)
        storedDevices[index].isAutomationReady = false
        storedDevices[index].recomputeReadiness()
        return storedDevices[index]
    }

    func stopAllAutomation() async {
        stopAllCount += 1
        prepareContinuation?.resume()
        prepareContinuation = nil
    }

    func setAutomationReady(_ ready: Bool, deviceID: DeviceID) async throws -> FleetDevice {
        guard let index = storedDevices.firstIndex(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        storedDevices[index].isAutomationReady = ready
        storedDevices[index].recomputeReadiness()
        return storedDevices[index]
    }

    func updateAlias(_ alias: String, deviceID: DeviceID) async throws -> FleetDevice {
        guard let index = storedDevices.firstIndex(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        storedDevices[index].customName = alias
        storedDevices[index].name = alias
        return storedDevices[index]
    }

    func resetAlias(deviceID: DeviceID) async throws -> FleetDevice {
        guard let index = storedDevices.firstIndex(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        storedDevices[index].customName = nil
        storedDevices[index].name = storedDevices[index].model
        return storedDevices[index]
    }

    func forget(deviceID: DeviceID) async throws {
        guard storedDevices.contains(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        forgottenDeviceIDs.append(deviceID)
        storedDevices.removeAll { $0.id == deviceID }
    }

    func acquire(deviceID: DeviceID, owner: String, ttl: TimeInterval) async throws -> DeviceLease {
        if let currentOwner = reservedDeviceOwners[deviceID] {
            throw DeviceFleetError.leaseConflict(device: deviceID, owner: currentOwner)
        }
        if let existing = leases.values.first(where: { $0.deviceID == deviceID }) {
            throw DeviceFleetError.leaseConflict(device: deviceID, owner: existing.owner)
        }
        let now = Date()
        let lease = DeviceLease(
            deviceID: deviceID,
            owner: owner,
            acquiredAt: now,
            expiresAt: now.addingTimeInterval(ttl)
        )
        leases[lease.id] = lease
        return lease
    }

    func release(sessionID: UUID, owner: String) async throws {
        guard let lease = leases[sessionID] else {
            throw DeviceFleetError.leaseNotFound(sessionID.uuidString)
        }
        guard lease.owner == owner else { throw DeviceFleetError.leaseOwnerMismatch }
        leases.removeValue(forKey: sessionID)
    }

    func submit(_ request: FleetJobRequest) async throws -> FleetJob {
        if let submissionErrorMessage {
            throw DeviceFleetError.invalidDevice(submissionErrorMessage)
        }
        submittedRequests.append(request)
        if case .setAppearance = request.command,
            case let .devices(deviceIDs) = request.target
        {
            for index in storedDevices.indices where deviceIDs.contains(storedDevices[index].id) {
                if storedDevices[index].platform == .apple {
                    storedDevices[index].isAutomationReady = true
                    storedDevices[index].recomputeReadiness()
                }
            }
        }
        if blocksSubmission {
            blocksSubmission = false
            await withCheckedContinuation { continuation in
                submissionContinuation = continuation
            }
        }
        guard case let .devices(deviceIDs) = request.target else {
            throw DeviceFleetError.invalidDevice("Tests expect explicit menu targets")
        }
        let results = deviceIDs.map { deviceID in
            if failingDeviceIDs.contains(deviceID) {
                return DeviceOperationResult(
                    deviceID: deviceID,
                    status: .failed,
                    errorMessage: "Device is offline",
                    finishedAt: Date()
                )
            }
            var preferences = preferenceResults[deviceID]
            switch request.command {
            case let .setVolume(percent):
                preferences = preferences ?? DevicePreferences()
                preferences?.volumePercent = percent
                preferences?.canSetVolume = true
                preferenceResults[deviceID] = preferences
            case let .setBrightness(percent):
                preferences = preferences ?? DevicePreferences()
                preferences?.brightnessPercent = percent
                preferences?.canSetBrightness = true
                preferenceResults[deviceID] = preferences
            case let .setAppearance(appearance):
                if preferences?.canSetAppearance == true {
                    preferences?.appearance = appearance
                    preferences?.appearanceAvailability = .available
                    preferenceResults[deviceID] = preferences
                }
            case let .adjustTextSize(adjustment):
                if preferences?.canSetTextSize == true, let scale = preferences?.textScale {
                    preferences?.textScale = min(2, max(0.5, scale + (adjustment == .larger ? 0.1 : -0.1)))
                    preferences?.textSizeAvailability = .available
                    preferenceResults[deviceID] = preferences
                }
            default:
                break
            }
            return DeviceOperationResult(
                deviceID: deviceID,
                status: .succeeded,
                output: DeviceCommandOutput(
                    message: request.command.activityDescription,
                    preferences: preferences
                ),
                finishedAt: Date()
            )
        }
        let job = FleetJob(
            request: request,
            status: .completed,
            results: results,
            createdAt: Date(),
            finishedAt: Date()
        )
        jobs[job.id] = job
        return job
    }

    func resumeSubmission() {
        submissionContinuation?.resume()
        submissionContinuation = nil
    }

    func job(id: UUID) async throws -> FleetJob {
        guard let job = jobs[id] else { throw DeviceFleetError.jobNotFound(id) }
        return job
    }

    func cancelJob(id: UUID) async throws {
        guard jobs[id] != nil else { throw DeviceFleetError.jobNotFound(id) }
        jobs[id]?.status = .cancelled
    }

    func cancelAllJobs() async {
        for id in jobs.keys {
            jobs[id]?.status = .cancelled
        }
    }

    func shutdown() async {
        shutdownCount += 1
        await cancelAllJobs()
        leases.removeAll()
        await stopAllAutomation()
    }
}

@MainActor
@Test func freshSelectionRemainsEmptyAcrossRefreshAndNeverRoutesActions() async {
    let device = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [device])
    let model = testModel(coordinator: fake, initialDevices: [device])
    #expect(!model.hasSelectedDevices)
    #expect(!model.canTakeSelectedScreenshots)
    #expect(!model.canPerformSelectedAction(.lock))
    await model.refreshNow()
    await model.performSelectedAction(.lock)
    await model.takeSelectedScreenshots()
    #expect(model.selectedDeviceIDs.isEmpty)
    #expect(await fake.submittedRequests.isEmpty)
}

@MainActor
@Test func contextualActionsRetainEligibleSubsetAndScreenshotDestination() async {
    let apple = fixtureDevice(name: "iPhone", capabilities: [.openURL, .screenshot])
    let android = fixtureDevice(name: "Pixel", platform: .android, capabilities: [.openURL, .screenshot, .lock])
    let fake = FakeFleetCoordinator(devices: [apple, android])
    let model = testModel(coordinator: fake, initialDevices: [apple, android])
    model.chooseDevice(apple.id)
    model.chooseDevice(android.id, mode: .toggle)
    #expect(model.canPerformSelectedAction(.lock))
    #expect(model.selectedActionNote(.lock)?.contains("1 of 2") == true)
    await model.performSelectedAction(.lock)
    #expect(await fake.submittedRequests.last?.target == .devices([android.id]))
    await model.takeSelectedScreenshots()
    let screenshot = await fake.submittedRequests.last
    #expect(screenshot?.target == .devices(model.targetDevices.map(\.id)))
    guard case let .screenshot(destination) = screenshot?.command else {
        Issue.record("Expected screenshot request")
        return
    }
    #expect(destination.contains("/Desktop/Fleet Screenshots "))
    #expect(destination.hasSuffix("/"))
    #expect(model.selectedDeviceIDs == [apple.id, android.id])
}

@MainActor
@Test func renameAndResetPreserveSelectionEnrollmentAndCustomIcon() async {
    let first = fixtureDevice(name: "Personal phone")
    let second = fixtureDevice(name: "Test phone", platform: .android)
    let fake = FakeFleetCoordinator(devices: [first, second])
    let model = testModel(coordinator: fake, initialDevices: [first, second])
    model.chooseDevice(first.id)
    model.setDeviceIcon("ipad", for: second.id)
    model.beginRenameDevice(second.id)
    #expect(model.renameText == "Test phone")
    model.renameText = "  Bench Pixel  "
    await model.saveDeviceName()
    #expect(model.devices.first { $0.id == second.id }?.name == "Bench Pixel")
    #expect(model.devices.first { $0.id == second.id }?.customName == "Bench Pixel")
    #expect(model.selectedDeviceIDs == [first.id])
    #expect(model.focusedDeviceID == first.id)
    #expect(model.devices.first { $0.id == second.id }?.isEnrolled == true)
    #expect(model.activeFlow == nil)
    await model.resetDeviceName(second.id)
    #expect(model.devices.first { $0.id == second.id }?.customName == nil)
    #expect(model.devices.first { $0.id == second.id }?.name == second.model)
    #expect(model.selectedDeviceIDs == [first.id])
    #expect(model.deviceIconOverride(for: second.id) == "ipad")
}

@MainActor
@Test func automaticRefreshDefaultsOffAndSelectionRemainsReadOnly() async throws {
    let apple = fixtureDevice(name: "iPhone", automationReady: false, readiness: .online)
    let android = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(devices: [apple, android])
    let model = DeviceFleetModel(
        defaults: .isolated(), loginItem: NullLoginItem(), coordinator: fake,
        startsIPC: false, refreshInterval: .milliseconds(10), statusRefreshInterval: .milliseconds(5))
    await model.start()
    #expect(!model.automaticallyRefreshDevices)
    let initialSnapshots = await fake.snapshotCount
    model.chooseDevice(apple.id)
    model.chooseDevice(android.id, mode: .toggle)
    model.chooseDevice(android.id, mode: .range)
    try await Task.sleep(for: .milliseconds(50))
    #expect(await fake.discoveryCount == 1)
    #expect(await fake.snapshotCount == initialSnapshots)
    #expect(await fake.healthListCount == 0)
    #expect(await fake.submittedRequests.isEmpty)
    #expect(await fake.preparedDeviceIDs.isEmpty)
    model.stop()
}

@MainActor
@Test func automaticRefreshIsPersistedAndDoesNotReorderOrReadDisplaySettings() async throws {
    let defaults = UserDefaults.isolated()
    let first = fixtureDevice(name: "Alpha", platform: .android)
    var second = fixtureDevice(name: "Zulu", platform: .android)
    let fake = FakeFleetCoordinator(devices: [first, second])
    let model = DeviceFleetModel(
        defaults: defaults, loginItem: NullLoginItem(), coordinator: fake,
        startsIPC: false, refreshInterval: .milliseconds(10), statusRefreshInterval: .milliseconds(5))
    await model.start()
    model.chooseDevice(first.id)
    let order = model.presentationOrderedDevices.map(\.id)
    second.readiness = .interacting
    await fake.replaceDevices([first, second])
    model.automaticallyRefreshDevices = true
    // Other tests share the main actor, so wait for the refresh, not for a set time.
    let deadline = ContinuousClock.now + .seconds(5)
    while await fake.discoveryCount <= 1, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await fake.discoveryCount > 1)
    #expect(await fake.healthListCount == 0)
    #expect(await fake.submittedRequests.isEmpty)
    #expect(model.presentationOrderedDevices.map(\.id) == order)
    #expect(model.selectedDeviceIDs == [first.id])
    let restored = testModel(coordinator: fake, defaults: defaults)
    #expect(restored.automaticallyRefreshDevices)
    model.automaticallyRefreshDevices = false
    let disabledCount = await fake.discoveryCount
    try await Task.sleep(for: .milliseconds(30))
    #expect(await fake.discoveryCount == disabledCount)
    await model.refreshNow()
    #expect(model.presentationOrderedDevices.first?.id == second.id)
    model.stop()
}

@MainActor
@Test func absoluteLevelCommitUsesSelectedSupportedSubsetAndReadback() async {
    let apple = fixtureDevice(name: "iPhone", capabilities: FleetDevice.baselineCapabilities(for: .apple))
    let android = fixtureDevice(
        name: "Pixel", platform: .android,
        capabilities: FleetDevice.baselineCapabilities(for: .android))
    let fake = FakeFleetCoordinator(devices: [apple, android])
    let model = testModel(coordinator: fake, initialDevices: [apple, android])
    model.chooseDevice(apple.id)
    model.chooseDevice(android.id, mode: .toggle)
    #expect(model.selectedVolumePercent == nil)
    #expect(model.selectedVolumeSummary == "Unknown")
    #expect(model.selectedBrightnessSummary == "Unknown")
    #expect(model.selectedActionScope(.setVolume(percent: 50)) == "1 of 2")
    // Reading cached labels does not submit slider drafts or a preference read.
    _ = model.selectedVolumeSummary
    _ = model.selectedBrightnessPercent
    #expect(await fake.submittedRequests.isEmpty)
    await model.commitSelectedVolume(35)
    #expect(await fake.submittedRequests.count == 1)
    #expect(await fake.submittedRequests.first?.target == .devices([android.id]))
    #expect(await fake.submittedRequests.first?.command == .setVolume(percent: 35))
    #expect(model.selectedVolumePercent == 35)
    await model.commitSelectedBrightness(70)
    #expect(await fake.submittedRequests.count == 2)
    #expect(model.selectedBrightnessSummary == "70%")
    #expect(model.selectedVolumeSummary == "35%")
}

@MainActor
@Test func cachedLevelsDistinguishMixedAndMissingReadback() async {
    let first = fixtureDevice(name: "A", platform: .android)
    let second = fixtureDevice(name: "B", platform: .android)
    let fake = FakeFleetCoordinator(
        devices: [first, second],
        preferenceResults: [
            first.id: DevicePreferences(
                volumePercent: 20, brightnessPercent: 60, canSetVolume: true, canSetBrightness: true),
            second.id: DevicePreferences(volumePercent: 80, canSetVolume: true, canSetBrightness: true),
        ])
    let model = testModel(coordinator: fake, initialDevices: [first, second])
    model.chooseDevice(first.id)
    model.chooseDevice(second.id, mode: .toggle)
    await model.refreshSelectedDevicePreferences()
    #expect(model.selectedVolumePercent == nil)
    #expect(model.selectedVolumeSummary == "Mixed")
    #expect(model.selectedBrightnessSummary == "Unknown")
    #expect(await fake.submittedRequests.count == 1)
}

@MainActor
@Test func activityEventsUpdateUseStatusWithoutPollingReadingOrReordering() async throws {
    let first = fixtureDevice(name: "Alpha", platform: .android)
    var second = fixtureDevice(name: "Zulu", platform: .android)
    let fake = FakeFleetCoordinator(devices: [first, second])
    let model = testModel(coordinator: fake, initialDevices: [first, second])
    await model.start()
    await model.start()
    #expect(await fake.discoveryCount == 1)
    #expect(await fake.activityContinuations.count == 1)
    model.chooseDevice(first.id)
    let originalOrder = model.presentationOrderedDevices.map(\.id)
    second.readiness = .interacting
    await fake.emitActivity(devices: [first, second])
    for _ in 0..<100 where model.devices.last?.readiness != .interacting {
        try await Task.sleep(for: .milliseconds(1))
    }
    #expect(model.devices.last?.readiness == .interacting)
    #expect(model.presentationOrderedDevices.map(\.id) == originalOrder)
    #expect(model.selectedDeviceIDs == [first.id])
    #expect(await fake.healthListCount == 0)
    #expect(await fake.discoveryCount == 1)
    #expect(await fake.submittedRequests.isEmpty)
    model.stop()
    let finalCount = await fake.snapshotCount
    await fake.emitActivity(devices: [])
    try await Task.sleep(for: .milliseconds(5))
    #expect(await fake.snapshotCount == finalCount)
}

@MainActor
@Test func confirmedAdaptiveBrightnessKeepsControlVisibleButRequiresAnotherRead() async {
    let device = fixtureDevice(name: "Pixel", platform: .android)
    let fake = FakeFleetCoordinator(
        devices: [device],
        preferenceResults: [
            device.id: DevicePreferences(
                brightnessDetail: "Turn off adaptive brightness on the device to use this slider")
        ])
    let model = testModel(coordinator: fake, initialDevices: [device])
    model.chooseDevice(device.id)
    #expect(model.canPerformSelectedAction(.setBrightness(percent: 50)))
    await model.refreshSelectedDevicePreferences()
    #expect(model.selectedBrightnessActionVisible)
    #expect(!model.canPerformSelectedAction(.setBrightness(percent: 50)))
    #expect(model.selectedBrightnessDetail?.contains("adaptive brightness") == true)
    await model.commitSelectedBrightness(60)
    #expect(await fake.submittedRequests.count == 1)
}

// MARK: Setup, Away and actions people make

@MainActor
@Test func hiddenDevicesComeBackOnceAndDuplicateAddressesStayHidden() {
    let defaults = UserDefaults.isolated()
    let phone = fixtureDevice(name: "demophone")
    let stale = ["android:192.0.2.11:38695", "android:adb-SAMPLE0000-demo00"]
    let hidden = #"["\#(phone.id.rawValue)","\#(stale[0])","\#(stale[1])"]"#
    defaults.set(hidden, forKey: DeviceFleetKey.removedDeviceIDs.rawValue)

    let model = testModel(
        coordinator: FakeFleetCoordinator(devices: [phone]), defaults: defaults, initialDevices: [phone])
    #expect(model.presentationOrderedDevices.map(\.id) == [phone.id])
    #expect(stale.allSatisfy { model.isDeviceRemovedFromFleet(DeviceID(rawValue: $0)) })
    #expect(defaults.string(forKey: DeviceFleetKey.removedDeviceIDsBeforeReturn.rawValue) == hidden)

    // Removing one afterwards has to last.
    defaults.set(#"["\#(phone.id.rawValue)"]"#, forKey: DeviceFleetKey.removedDeviceIDs.rawValue)
    let relaunched = testModel(
        coordinator: FakeFleetCoordinator(devices: [phone]), defaults: defaults, initialDevices: [phone])
    #expect(relaunched.presentationOrderedDevices.isEmpty)
}

@MainActor
@Test func devicesThatAreNotAroundGoUnderAway() {
    let here = fixtureDevice(name: "Here")
    let away = fixtureDevice(name: "Away", connections: [], readiness: .offline)
    let model = testModel(coordinator: FakeFleetCoordinator(devices: [here, away]), initialDevices: [here, away])
    #expect(model.hereDevices.map(\.id) == [here.id])
    #expect(model.awayDevices.map(\.id) == [away.id])
    #expect(model.statusText == "1 here, 1 away")
}

private actor SetupCoordinator {
    var device: FleetDevice
    var stored: [DeviceAction] = []
    private(set) var namesRead: [Bool] = []
    init(device: FleetDevice) { self.device = device }
    func change(_ edit: @Sendable (inout FleetDevice) -> Void) { edit(&device) }
    func readApps(names: Bool) -> [InstalledApp] {
        namesRead.append(names)
        return [
            InstalledApp(
                identifier: "org.example.review.storagebattery", name: names ? "Storage battery" : "Storagebattery",
                isOwnBuild: true, hasProperName: names),
            InstalledApp(identifier: "com.example.maps", name: "Maps"),
        ]
    }
    func add(_ action: DeviceAction) { stored.append(action) }
    func remove(_ id: UUID) { stored.removeAll { $0.id == id } }
}

/// The usual fake, plus setup and actions.
private struct SetupFake: DeviceFleetCoordinating {
    let base: FakeFleetCoordinator
    let state: SetupCoordinator

    func devices() async throws -> [FleetDevice] { [await state.device] }
    func snapshotDevices() async throws -> [FleetDevice] { [await state.device] }
    func activityUpdates() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func discover() async throws -> [FleetDevice] { [await state.device] }
    func browseAndroidWirelessDevices() async throws -> [AndroidWirelessCandidate] { [] }
    func connectAndroidWirelessDevice(_ candidate: AndroidWirelessCandidate) async throws -> FleetDevice {
        await state.device
    }
    func enroll(
        deviceID: DeviceID, automationReady: Bool, validatedControls: Set<DeviceCapability>
    ) async throws
        -> FleetDevice
    { await state.device }
    func prepareAutomation(deviceID: DeviceID) async throws -> FleetDevice { await state.device }
    func stopAutomation(deviceID: DeviceID) async throws -> FleetDevice { await state.device }
    func stopAllAutomation() async {}
    func setAutomationReady(_ ready: Bool, deviceID: DeviceID) async throws -> FleetDevice { await state.device }
    func updateAlias(_ alias: String, deviceID: DeviceID) async throws -> FleetDevice { await state.device }
    func resetAlias(deviceID: DeviceID) async throws -> FleetDevice { await state.device }
    func forget(deviceID: DeviceID) async throws {}
    func acquire(deviceID: DeviceID, owner: String, ttl: TimeInterval) async throws -> DeviceLease {
        try await base.acquire(deviceID: deviceID, owner: owner, ttl: ttl)
    }
    func release(sessionID: UUID, owner: String) async throws {
        try await base.release(sessionID: sessionID, owner: owner)
    }
    func submit(_ request: FleetJobRequest) async throws -> FleetJob { try await base.submit(request) }
    func job(id: UUID) async throws -> FleetJob { try await base.job(id: id) }
    func cancelJob(id: UUID) async throws {}
    func cancelAllJobs() async {}
    func shutdown() async {}
    func installedApps(deviceID: DeviceID, readingNames: Bool) async throws -> [InstalledApp] {
        await state.readApps(names: readingNames)
    }
    func actions(deviceID: DeviceID?) async throws -> [DeviceAction] { await state.stored }
    func addAction(deviceID: DeviceID, appIdentifier: String, appName: String) async throws -> DeviceAction {
        let action = DeviceAction(deviceID: deviceID, appIdentifier: appIdentifier, appName: appName)
        await state.add(action)
        return action
    }
    func removeAction(id: UUID) async throws { await state.remove(id) }
}

@MainActor
private func setupModel(_ device: FleetDevice) -> (DeviceFleetModel, SetupCoordinator, FakeFleetCoordinator) {
    let state = SetupCoordinator(device: device)
    let base = FakeFleetCoordinator(devices: [device])
    let model = DeviceFleetModel(
        defaults: .isolated(), loginItem: NullLoginItem(), coordinator: SetupFake(base: base, state: state),
        startsIPC: false, refreshInterval: nil, statusRefreshInterval: nil, setupCheckInterval: .milliseconds(5),
        initialDevices: [device], initiallyLoading: false)
    return (model, state, base)
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<400 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@MainActor
@Test func checklistMovesOnByItselfWhenTheDeviceIsUnlocked() async {
    var phone = fixtureDevice(name: "demophone", automationReady: false, readiness: .online)
    phone.isDeveloperModeEnabled = false
    phone.liveState = DeviceLiveState(isHere: true, isLocked: true, hidesDetailsUntilUnlocked: true)
    let (model, state, _) = setupModel(phone)
    model.beginSetup(phone.id)
    #expect(model.setupChecklist?.title == "Unlock demophone")
    #expect(model.statusText == "Checking demophone")

    await state.change {
        $0.liveState = DeviceLiveState(isHere: true, isLocked: false, isDeveloperModeOn: false)
    }
    #expect(await eventually { model.setupChecklist?.title == "Turn on Developer Mode" })

    await state.change {
        $0.isDeveloperModeEnabled = true
        $0.liveState = DeviceLiveState(isHere: true, isLocked: false, isDeveloperModeOn: true)
    }
    #expect(await eventually { model.setupChecklist?.canOpenAndCapture == true })
    #expect(model.setupChecklist?.hasFullControl == false)
    model.cancelMenuFlow()
    #expect(model.activeFlow == nil)
    #expect(model.setupChecklist == nil)
}

@MainActor
@Test func choosingAnAppMakesAOneClickAction() async throws {
    let phone = fixtureDevice(name: "Pixel", platform: .android)
    let (model, state, base) = setupModel(phone)
    model.chooseDevice(phone.id)
    model.beginCreateAction(phone.id)
    #expect(await eventually { model.appChoices.first?.name == "Storage battery" && !model.isLoadingApps })
    #expect(await state.namesRead == [false, true])
    model.appSearchText = "map"
    #expect(model.filteredAppChoices.map(\.name) == ["Maps"])
    model.appSearchText = ""
    model.selectApp("org.example.review.storagebattery")
    await model.saveNewAction()
    #expect(model.activeFlow == nil)

    let action = try #require(model.actions(for: phone.id).first)
    #expect(action.title == "Open Storage battery")
    await model.runDeviceAction(action)
    #expect(
        await base.submittedRequests.last?.command
            == .launchApp(applicationIdentifier: "org.example.review.storagebattery"))
    #expect(model.line(for: phone) == "Opened Storage battery")

    await model.removeDeviceAction(action)
    #expect(model.actions(for: phone.id).isEmpty)
}

@Test func macFaultsAreNamedAsTheMacsAndKeepTheRealError() {
    let error = DeviceFleetError.macFault(.nodeMissing, detail: "env: node: No such file or directory")
    let shown = DeviceFleetErrorPresentation.make(error: error, activity: "Starting automation on iPhone")
    #expect(shown.title == "This one is your Mac")
    #expect(shown.message == MacFault.nodeMissing.summary)
    #expect(!shown.message.localizedCaseInsensitiveContains("unlock"))
    #expect(shown.exactWords?.contains("env: node: No such file or directory") == true)
}
