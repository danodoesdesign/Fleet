import AppKit
import BarKit
import DeviceFleetCore
import SwiftUI
import Testing

@testable import DeviceFleetUI

/// The menu's window is as tall as its content, so a change in height is
/// something moving under the pointer.
@MainActor
@Test func theMenuKeepsItsHeightThroughFixAndTryAgain() async throws {
    let suite = "layout-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let fleet = FailingFleet()
    let phone = FailingFleet.phone
    let model = DeviceFleetModel(
        defaults: defaults, coordinator: fleet, startsIPC: false, refreshInterval: nil, statusRefreshInterval: nil,
        setupCheckInterval: .milliseconds(30), initialDevices: [phone], initiallyLoading: false)
    model.chooseDevice(phone.id)

    let host = NSHostingView(rootView: MenuContentView(model: model))
    let window = NSWindow(
        contentRect: NSRect(x: -20_000, y: -20_000, width: 320, height: 900), styleMask: [.borderless],
        backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    func height() async throws -> CGFloat {
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    let menu = try await height()
    #expect(menu > 200)
    model.beginSetup(phone.id)
    #expect(try await height() == menu, "pressing Fix")
    let attempt = Task { await model.performSetupAction() }
    #expect(try await height() == menu, "while it works")
    #expect(model.isWorking)
    await fleet.fail()
    await attempt.value
    #expect(model.setupChecklist?.issue?.deviceNeed == .enableUIAutomation)
    #expect(try await height() == menu, "after it failed for another reason")
    model.showsSetupDetails = true
    #expect(try await height() == menu, "with the exact error open")
    model.cancelMenuFlow()
    #expect(try await height() == menu, "back at the menu")
}

@MainActor
@Test func anErrorStaysUntilSomeoneClosesIt() async throws {
    let fleet = FailingFleet()
    let suite = "layout-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = DeviceFleetModel(
        defaults: defaults, coordinator: fleet, startsIPC: false, refreshInterval: .milliseconds(20),
        statusRefreshInterval: nil, initialDevices: [FailingFleet.phone], initiallyLoading: false)
    model.automaticallyRefreshDevices = true
    await model.start()
    model.chooseDevice(FailingFleet.phone.id)
    model.urlText = "https://example.com"
    await model.performURLAction()
    try await Task.sleep(for: .milliseconds(150))
    #expect(model.shownError?.title == "Couldn’t open URL")
    model.dismissError()
    #expect(model.shownError == nil)
    model.stop()
}

@MainActor
@Test func theMenuBarShowsAPhoneWhateverADeviceNeeds() throws {
    let suite = "layout-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    func symbol(_ change: (inout FleetDevice) -> Void) -> MenuBarSymbol {
        var phone = FailingFleet.phone
        change(&phone)
        phone.recomputeReadiness()
        return DeviceFleetModel(
            defaults: defaults, coordinator: FailingFleet(), startsIPC: false, refreshInterval: nil,
            statusRefreshInterval: nil, initialDevices: [phone], initiallyLoading: false
        ).statusSymbol
    }

    let ranOut = AutomationIssue(cause: .unknown, code: AutomationIssue.stoppedCode, summary: "It stopped answering.")
    #expect(symbol { $0.automationIssue = nil } == .name("iphone.gen3"), "full control is off")
    #expect(symbol { $0.automationIssue = ranOut } == .name("iphone.gen3"), "full control ran out")
    #expect(symbol { _ in } == .name("iphone.gen3"), "full control failed")
    #expect(symbol { $0.isDeveloperModeEnabled = false } == .name("iphone.gen3"), "it wants something done")
    #expect(symbol { $0.connections = [] } == .name("iphone.slash"), "nothing is connected")
}

private actor FailingFleet: DeviceFleetCoordinating {
    static let phone: FleetDevice = {
        var device = FleetDevice(
            id: DeviceID(platform: .apple, nativeIdentifier: "XS"), nativeIdentifier: "XS", name: "demophone XS",
            model: "iPhone XS", platform: .apple, formFactor: .phone, osVersion: "18.7", connections: [.wifi],
            capabilities: FleetDevice.baselineCapabilities(for: .apple), isPaired: true,
            isDeveloperModeEnabled: true, isEnrolled: true)
        device.automationIssue = AutomationIssue(DeviceFleetError.transport("Unknown device or simulator UDID"))
        device.recomputeReadiness()
        return device
    }()

    private var device = FailingFleet.phone
    private var hasFailed = false

    func fail() { hasFailed = true }

    func devices() -> [FleetDevice] { [device] }
    func snapshotDevices() -> [FleetDevice] { [device] }
    func activityUpdates() -> AsyncStream<Void> { AsyncStream { _ in } }
    func discover() -> [FleetDevice] { [device] }
    func browseAndroidWirelessDevices() -> [AndroidWirelessCandidate] { [] }
    func connectAndroidWirelessDevice(_ candidate: AndroidWirelessCandidate) -> FleetDevice { device }
    func enroll(deviceID: DeviceID, automationReady: Bool, validatedControls: Set<DeviceCapability>) -> FleetDevice {
        device
    }
    func prepareAutomation(deviceID: DeviceID) async throws -> FleetDevice {
        while !hasFailed { try await Task.sleep(for: .milliseconds(5)) }
        let error = DeviceFleetError.deviceNeeds(
            .enableUIAutomation, device: device.name, detail: String(repeating: "Timed out. ", count: 60))
        device.automationIssue = AutomationIssue(error)
        throw error
    }
    func stopAutomation(deviceID: DeviceID) -> FleetDevice { device }
    func stopAllAutomation() {}
    func setAutomationReady(_ ready: Bool, deviceID: DeviceID) -> FleetDevice { device }
    func updateAlias(_ alias: String, deviceID: DeviceID) -> FleetDevice { device }
    func resetAlias(deviceID: DeviceID) -> FleetDevice { device }
    func forget(deviceID: DeviceID) {}
    func acquire(deviceID: DeviceID, owner: String, ttl: TimeInterval) -> DeviceLease {
        DeviceLease(deviceID: deviceID, owner: owner, acquiredAt: Date(), expiresAt: Date(timeIntervalSinceNow: ttl))
    }
    func release(sessionID: UUID, owner: String) {}
    func submit(_ request: FleetJobRequest) throws -> FleetJob { throw DeviceFleetError.transport("No answer") }
    func job(id: UUID) throws -> FleetJob { throw DeviceFleetError.cancelled }
    func cancelJob(id: UUID) {}
    func cancelAllJobs() {}
    func shutdown() {}
}
