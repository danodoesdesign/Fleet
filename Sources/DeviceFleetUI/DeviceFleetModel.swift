import AppKit
import BarKit
import DeviceFleetCore
import Foundation
import Observation
import UniformTypeIdentifiers

/// The Core surface used by the menu. Keeping the protocol in the UI target
/// makes previews and tests hardware-free while the live app still talks to
/// the same coordinator as the CLI and MCP bridge.
public protocol DeviceFleetCoordinating: Sendable {
    func devices() async throws -> [FleetDevice]
    func snapshotDevices() async throws -> [FleetDevice]
    func activityUpdates() async -> AsyncStream<Void>
    func discover() async throws -> [FleetDevice]
    func browseAndroidWirelessDevices() async throws -> [AndroidWirelessCandidate]
    func connectAndroidWirelessDevice(_ candidate: AndroidWirelessCandidate) async throws -> FleetDevice
    func enroll(
        deviceID: DeviceID,
        automationReady: Bool,
        validatedControls: Set<DeviceCapability>
    ) async throws -> FleetDevice
    func prepareAutomation(deviceID: DeviceID) async throws -> FleetDevice
    func stopAutomation(deviceID: DeviceID) async throws -> FleetDevice
    func stopAllAutomation() async
    func setAutomationReady(_ ready: Bool, deviceID: DeviceID) async throws -> FleetDevice
    func updateAlias(_ alias: String, deviceID: DeviceID) async throws -> FleetDevice
    func resetAlias(deviceID: DeviceID) async throws -> FleetDevice
    func forget(deviceID: DeviceID) async throws
    func acquire(deviceID: DeviceID, owner: String, ttl: TimeInterval) async throws -> DeviceLease
    func release(sessionID: UUID, owner: String) async throws
    func submit(_ request: FleetJobRequest) async throws -> FleetJob
    func job(id: UUID) async throws -> FleetJob
    func cancelJob(id: UUID) async throws
    func cancelAllJobs() async
    func shutdown() async
    func continueSetup(deviceID: DeviceID) async throws -> DeviceSetupChecklist
    func installedApps(deviceID: DeviceID, readingNames: Bool) async throws -> [InstalledApp]
    func actions(deviceID: DeviceID?) async throws -> [DeviceAction]
    func addAction(deviceID: DeviceID, appIdentifier: String, appName: String) async throws -> DeviceAction
    func removeAction(id: UUID) async throws
}

/// Coordinators that only list and drive devices don't have to know about setup or actions.
public extension DeviceFleetCoordinating {
    func continueSetup(deviceID: DeviceID) async throws -> DeviceSetupChecklist {
        guard let device = try await snapshotDevices().first(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device \(deviceID.rawValue) was not found")
        }
        return DeviceSetupChecklist(device: device)
    }
    func installedApps(deviceID: DeviceID, readingNames: Bool) async throws -> [InstalledApp] { [] }
    func actions(deviceID: DeviceID?) async throws -> [DeviceAction] { [] }
    func addAction(deviceID: DeviceID, appIdentifier: String, appName: String) async throws -> DeviceAction {
        DeviceAction(deviceID: deviceID, appIdentifier: appIdentifier, appName: appName)
    }
    func removeAction(id: UUID) async throws {}
}

extension DeviceFleetCoordinator: DeviceFleetCoordinating {}

public enum DeviceFleetPreviewState: String, CaseIterable, Sendable {
    case unknownLevels = "unknown-levels"
    case mixedLevels = "mixed-levels"
    case noSelection = "no-selection"
    case renameDevice = "rename-device"
    case connectedSelection = "connected-selection"
    case loading
    case empty
    case mixed
    case compact
    case working
    case partialFailure = "partial-failure"
    case settings
    case addDevice = "add-device"
    case addDeviceEmpty = "add-device-empty"
    case addDeviceAutomation = "add-device-automation"
    case removeDevice = "remove-device"
    case customIcon = "custom-icon"
    case automationFailure = "automation-failure"
    case error
    case addAndroidWireless = "add-android-wireless"
    case addAndroidConnectionFailure = "add-android-connection-failure"
    case multiSelection = "multi-selection"
    case mixedDeviceSettings = "mixed-device-settings"
    case settingsAccessibility = "settings-accessibility"
    case simpleList = "simple-list"
    case simpleListAway = "simple-list-away"
    case setupUnlock = "setup-unlock"
    case setupDeveloperMode = "setup-developer-mode"
    case setupMacFault = "setup-mac-fault"
    case createAction = "create-action"
    case olderPhone = "older-phone"
    case olderPhoneSetup = "older-phone-setup"
    case olderPhoneTrust = "older-phone-trust"

    var awayExpanded: Bool { self == .simpleListAway }

    var settingsExpanded: Bool {
        self == .settings || self == .partialFailure || self == .mixedDeviceSettings
            || self == .settingsAccessibility
    }
    var setupExpanded: Bool { self == .mixed }
    var urlExpanded: Bool { self == .working }
}

public enum DeviceSetupType: String, CaseIterable, Identifiable, Sendable {
    case iPhone
    case iPad
    case android

    public var id: String { rawValue }
}

public enum DeviceFleetMenuFlow: Equatable, Sendable {
    case addType
    case addDiscover(DeviceSetupType)
    case addEnroll(DeviceID, DeviceSetupType)
    case addAutomation(DeviceID, DeviceSetupType)
    case addDone(String)
    case renameDevice(DeviceID)
    case removeConfirmation(DeviceID)
    case removeDone(String)
    case setup(DeviceID)
    case createAction(DeviceID)
}

public enum FleetPresentationItem: Identifiable, Equatable, Sendable {
    case device(FleetDevice)
    case addDevice

    public var id: String {
        switch self {
        case let .device(device): "device:\(device.id.rawValue)"
        case .addDevice: "add-device"
        }
    }
}

public enum DeviceSelectionMode: Equatable, Sendable {
    case click
    case exclusive
    case toggle
    case range
}

public enum SelectedAppearanceState: String, Equatable, Sendable {
    case light
    case dark
    case automatic
    case mixed
    case unknown
    case unavailable

    public var title: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .automatic: "Automatic"
        case .mixed: "Mixed"
        case .unknown: "Unknown"
        case .unavailable: "Unavailable"
        }
    }
}

public struct DeviceIconChoice: Identifiable, Equatable, Sendable {
    public let title: String
    public let symbol: String?

    public var id: String { symbol ?? "automatic" }

    public init(title: String, symbol: String?) {
        self.title = title
        self.symbol = symbol
    }
}

/// Observable state for the menu. All manual operations become coordinator
/// jobs owned by `menu`, so agent reservations and the two-device scheduler
/// remain authoritative.
@Observable
@MainActor
public final class DeviceFleetModel: MenuBarAppModel {
    /// The installed app's identity. A copy built for testing names itself in
    /// its Info.plist, which also gives it its own settings, inventory, and
    /// socket, so it can run beside the real one without touching any of them.
    public static let appIdentity =
        testCopyIdentity(in: .main)
        ?? AppIdentity(
            name: "Fleet",
            bundleIdentifier: installedBundleIdentifier,
            supportDirectoryName: "Fleet Review"
        )

    private static let installedBundleIdentifier = "org.example.review.DeviceFleet"

    private static func testCopyIdentity(in bundle: Bundle) -> AppIdentity? {
        guard let name = bundle.object(forInfoDictionaryKey: "DeviceFleetTestCopyName") as? String, !name.isEmpty,
            let identifier = bundle.bundleIdentifier, identifier != installedBundleIdentifier
        else { return nil }
        return AppIdentity(name: name, bundleIdentifier: identifier, supportDirectoryName: name)
    }
    public static let shared = DeviceFleetModel()

    public let identity: AppIdentity
    public let presence: MenuBarPresence
    public let loginItem: LoginItemController

    public private(set) var devices: [FleetDevice]
    public private(set) var focusedDeviceID: DeviceID?
    public private(set) var selectedDeviceIDs: Set<DeviceID> = []
    public private(set) var selectionAnchorDeviceID: DeviceID?
    public var renameText = ""
    public var urlText = ""
    public private(set) var urlHistory: [String]
    public var applicationIdentifier = ""
    public var artifactPath = ""
    public var automaticallyRefreshDevices: Bool {
        didSet {
            preferences.set(automaticallyRefreshDevices, for: DeviceFleetKey.automaticallyRefreshDevices)
            configureAutomaticRefresh()
        }
    }
    public var usesCompactDevicePresentation: Bool {
        didSet {
            preferences.set(usesCompactDevicePresentation, for: DeviceFleetKey.compactDevicePresentation)
        }
    }
    public private(set) var lastOutcomes: [DeviceID: DeviceOperationResult] = [:]
    public private(set) var isLoading: Bool
    public private(set) var isRefreshing = false
    public private(set) var isWorking = false
    public private(set) var currentActivity: String?
    public private(set) var currentJobID: UUID?
    public private(set) var errorMessage: String?
    public private(set) var errorPresentation: DeviceFleetErrorPresentation?
    public private(set) var agentConnectionError: String?
    public private(set) var activeFlow: DeviceFleetMenuFlow?
    public private(set) var addSelectedDeviceType: DeviceSetupType?
    public private(set) var addSelectedDeviceID: DeviceID?
    public private(set) var androidWirelessCandidates: [AndroidWirelessCandidate] = []
    public private(set) var selectedAndroidWirelessCandidateID: String?
    public private(set) var devicePreferences: [DeviceID: DevicePreferences] = [:]
    public private(set) var preferenceReadRevision = 0
    public private(set) var setupChecklist: DeviceSetupChecklist?
    public private(set) var deviceActions: [DeviceAction] = []
    public private(set) var appChoices: [InstalledApp] = []
    public private(set) var isLoadingApps = false
    public var showsSetupDetails = false
    public private(set) var selectedAppIdentifier: String?
    public private(set) var otherActionDeviceIDs: Set<DeviceID> = []
    public var appSearchText = ""
    /// A short "Opened Storage battery" shown in place of the device's status for a moment.
    public private(set) var recentOutcomes: [DeviceID: String] = [:]

    private let coordinator: any DeviceFleetCoordinating
    private let preferences: Preferences
    private let socketServer: FleetSocketServer?
    private let socketHandler: (@Sendable (FleetWireRequest) async -> FleetWireResponse)?
    private let refreshInterval: Duration?
    private let statusRefreshInterval: Duration?
    private var refreshTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var activityTask: Task<Void, Never>?
    private var hasResolvedInitialFocus = false
    private var savedCurrentDeviceID: DeviceID?
    private var deviceIconOverrides: [String: String]
    private var removedDeviceIDs: Set<String>
    private var flowDismissTask: Task<Void, Never>?
    private var agentConnectionPresentation: DeviceFleetErrorPresentation?
    private var dismissedError: DeviceFleetErrorPresentation?
    private var addFlowGeneration = 0
    private var setupTask: Task<Void, Never>?
    private var appsTask: Task<Void, Never>?
    private let setupCheckInterval: Duration
    private var hasStarted = false
    private var presentationOrderIDs: [DeviceID]

    public var isConnected: Bool {
        presentationOrderedDevices.contains(where: \.isReachable)
    }

    /// A phone, whatever state the phones are in. A device that wants something
    /// says so in the menu, and full control that has run out isn't a fault.
    public var statusSymbol: MenuBarSymbol {
        // A test copy can sit beside the real Fleet, so it must look different there too.
        if identity.bundleIdentifier != Self.installedBundleIdentifier { return .name("testtube.2") }
        if isWorking { return .name("dot.radiowaves.left.and.right") }
        return .name(isConnected ? "iphone.gen3" : "iphone.slash")
    }

    public var statusText: String {
        if case let .setup(deviceID) = activeFlow, let device = devices.first(where: { $0.id == deviceID }) {
            return "Checking \(device.name)"
        }
        guard !isLoading else { return "Discovering devices…" }
        let fleetDevices = presentationOrderedDevices
        guard !fleetDevices.isEmpty else { return "No devices in fleet" }
        let away = fleetDevices.filter(\.isAway).count
        return away == 0 ? "\(fleetDevices.count) here" : "\(fleetDevices.count - away) here, \(away) away"
    }

    public var presentedError: String? {
        errorPresentation?.title ?? agentConnectionError
    }

    /// The error to show over the menu. An error in a flow is shown by the flow.
    public var shownError: DeviceFleetErrorPresentation? {
        errorPresentation ?? agentConnectionPresentation
    }

    public var exactErrorWords: String? { shownError?.exactWords }

    public func dismissError() {
        if errorPresentation == nil {
            agentConnectionPresentation = nil
        } else {
            dismissedError = errorPresentation
            clearError()
        }
    }

    /// What the device being set up is asking for right now.
    public var setupPrompt: DevicePrompt? {
        guard case let .setup(deviceID) = activeFlow else { return nil }
        return devices.first { $0.id == deviceID }?.liveState?.prompt
    }

    public var focusedDevice: FleetDevice? {
        guard let focusedDeviceID else { return nil }
        return presentationOrderedDevices.first { $0.id == focusedDeviceID }
    }

    public var currentTargetDeviceID: DeviceID? {
        focusedDeviceID
    }

    /// Devices in a deterministic presentation order. Active and actionable
    /// devices stay ahead of merely ready devices, while offline inventory
    /// remains available at the end of either presentation.
    public var presentationOrderedDevices: [FleetDevice] {
        let byID = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0) })
        return presentationOrderIDs.compactMap { byID[$0] }
            .filter { !removedDeviceIDs.contains($0.id.rawValue) }
    }

    public var hereDevices: [FleetDevice] { presentationOrderedDevices.filter { !$0.isAway } }
    public var awayDevices: [FleetDevice] { presentationOrderedDevices.filter(\.isAway) }

    public var presentationItems: [FleetPresentationItem] {
        hereDevices.map(FleetPresentationItem.device) + [.addDevice]
    }

    public var targetDevices: [FleetDevice] {
        presentationOrderedDevices.filter { selectedDeviceIDs.contains($0.id) }
    }

    public var hasSelectedDevices: Bool { !targetDevices.isEmpty }

    public func canPerformSelectedAction(_ command: DeviceCommand) -> Bool {
        !eligibleSelectedDevices(for: command).isEmpty
    }

    public func selectedActionScope(_ command: DeviceCommand) -> String? {
        let eligibleCount = eligibleSelectedDevices(for: command).count
        guard eligibleCount != targetDevices.count else { return nil }
        return "\(eligibleCount) of \(targetDevices.count)"
    }

    public var screenshotSelectionScope: String? {
        selectedActionScope(.screenshot(destinationPath: ""))
    }

    public func selectedActionNote(_ command: DeviceCommand) -> String? {
        selectionEligibilityNote(for: command)
    }

    public func performSelectedAction(_ command: DeviceCommand) async {
        let targetIDs = eligibleSelectedDevices(for: command).map(\.id)
        _ = await submit(command, to: targetIDs, activity: command.activityDescription)
    }

    /// An action from one device's own menu, whatever else is picked.
    public func perform(_ command: DeviceCommand, on deviceID: DeviceID) async {
        _ = await submit(command, to: [deviceID], activity: command.activityDescription)
    }

    public func takeSelectedScreenshots() async {
        let desktop =
            FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let folder = desktop.appendingPathComponent("Fleet Screenshots \(UUID().uuidString)", isDirectory: true)
        await performSelectedAction(.screenshot(destinationPath: folder.path + "/"))
    }

    public var canTakeSelectedScreenshots: Bool {
        canPerformSelectedAction(.screenshot(destinationPath: ""))
    }

    public var screenshotSelectionNote: String? {
        selectedActionNote(.screenshot(destinationPath: ""))
    }

    public var selectedAppearanceActionVisible: Bool {
        !eligibleSelectedDevices(for: .setAppearance(.dark)).isEmpty
    }

    public var actionableTargetCount: Int {
        eligibleSelectedDevices(for: .openURL("")).count
    }

    public var selectedCount: Int {
        selectedDeviceIDs.count
    }

    public var selectionReadKey: String {
        "\(preferenceReadRevision):" + selectedDeviceIDs.map(\.rawValue).sorted().joined(separator: "|")
    }

    public var selectedAppearanceState: SelectedAppearanceState {
        let potential = baseEligibleSelectedDevices(for: .setAppearance(.dark))
        guard !potential.isEmpty else { return .unavailable }
        if potential.contains(where: {
            guard let preferences = devicePreferences[$0.id] else { return true }
            return preferences.appearanceAvailability == .unknown
        }) {
            return .unknown
        }
        let supported = potential.filter {
            devicePreferences[$0.id]?.appearanceAvailability == .available
                && devicePreferences[$0.id]?.canSetAppearance == true
        }
        guard !supported.isEmpty else { return .unavailable }
        let automatic = supported.filter { devicePreferences[$0.id]?.isAppearanceAutomatic == true }
        if !automatic.isEmpty { return automatic.count == supported.count ? .automatic : .mixed }
        let observed = supported.compactMap { devicePreferences[$0.id]?.appearance }
        let unique = Set(observed)
        if unique.count > 1 { return .mixed }
        guard observed.count == supported.count, let appearance = observed.first else { return .unknown }
        return appearance == .dark ? .dark : .light
    }

    public var selectedVolumeActionVisible: Bool {
        !baseEligibleSelectedDevices(for: .setVolume(percent: 0)).isEmpty
    }

    public var selectedBrightnessActionVisible: Bool {
        !baseEligibleSelectedDevices(for: .setBrightness(percent: 0)).isEmpty
    }

    public var selectedVolumePercent: Double? {
        selectedLevelPercent(for: .setVolume(percent: 0), value: \.volumePercent)
    }

    public var selectedBrightnessPercent: Double? {
        selectedLevelPercent(for: .setBrightness(percent: 0), value: \.brightnessPercent)
    }

    public var selectedVolumeDetail: String? {
        let details = baseEligibleSelectedDevices(for: .setVolume(percent: 0))
            .compactMap { devicePreferences[$0.id]?.volumeDetail }
        return details.isEmpty ? nil : Array(Set(details)).sorted().joined(separator: " ")
    }

    public var selectedBrightnessDetail: String? {
        let details = baseEligibleSelectedDevices(for: .setBrightness(percent: 0))
            .compactMap { devicePreferences[$0.id]?.brightnessDetail }
        return details.isEmpty ? nil : Array(Set(details)).sorted().joined(separator: " ")
    }

    public var selectedVolumeSummary: String {
        selectedLevelSummary(for: .setVolume(percent: 0), value: \.volumePercent)
    }

    public var selectedBrightnessSummary: String {
        selectedLevelSummary(for: .setBrightness(percent: 0), value: \.brightnessPercent)
    }

    public func commitSelectedVolume(_ percentage: Double) async {
        await performSelectedAction(.setVolume(percent: percentage))
    }

    public func commitSelectedBrightness(_ percentage: Double) async {
        await performSelectedAction(.setBrightness(percent: percentage))
    }

    private func selectedLevelPercent(
        for command: DeviceCommand, value: KeyPath<DevicePreferences, Double?>
    ) -> Double? {
        let eligible = baseEligibleSelectedDevices(for: command)
        guard !eligible.isEmpty else { return nil }
        let observed = eligible.compactMap { devicePreferences[$0.id]?[keyPath: value] }
        guard observed.count == eligible.count, let first = observed.first,
            observed.allSatisfy({ abs($0 - first) < 0.5 })
        else { return nil }
        return first
    }

    private func selectedLevelSummary(
        for command: DeviceCommand, value: KeyPath<DevicePreferences, Double?>
    ) -> String {
        let eligible = baseEligibleSelectedDevices(for: command)
        guard !eligible.isEmpty else { return "Unavailable" }
        let observed = eligible.compactMap { devicePreferences[$0.id]?[keyPath: value] }
        guard observed.count == eligible.count else { return "Unknown" }
        guard let percentage = selectedLevelPercent(for: command, value: value) else { return "Mixed" }
        return "\(Int(percentage.rounded()))%"
    }

    public var selectedTextSizeSummary: String {
        let potential = baseEligibleSelectedDevices(for: .adjustTextSize(.larger))
        guard !potential.isEmpty else { return "Unavailable" }
        if potential.contains(where: {
            guard let preferences = devicePreferences[$0.id] else { return true }
            return preferences.textSizeAvailability == .unknown
        }) {
            return "Unknown"
        }
        let supported = potential.filter {
            devicePreferences[$0.id]?.textSizeAvailability == .available
                && devicePreferences[$0.id]?.canSetTextSize == true
        }
        guard !supported.isEmpty else { return "Unavailable" }
        let percentages = supported.compactMap { devicePreferences[$0.id]?.textScale }.map {
            Int(($0 * 100).rounded())
        }
        let unique = Set(percentages)
        if unique.count > 1 { return "Mixed" }
        guard percentages.count == supported.count, let percentage = percentages.first else { return "Unknown" }
        return "\(percentage)%"
    }

    public var canChangeSelectedAppearance: Bool {
        !eligibleSelectedDevices(for: .setAppearance(.dark)).isEmpty && !isWorking
    }

    public var canAdjustSelectedTextSize: Bool {
        !eligibleSelectedDevices(for: .adjustTextSize(.larger)).isEmpty && !isWorking
    }

    public var appearanceSelectionNote: String? {
        selectionEligibilityNote(for: .setAppearance(.dark))
    }

    public var textSizeSelectionNote: String? {
        let base = selectionEligibilityNote(for: .adjustTextSize(.larger))
        let hasSelectedAppleDevice = targetDevices.contains { $0.platform == .apple }
        let appleGuidance =
            hasSelectedAppleDevice
            ? "On iPhone and iPad, change text size in Settings → Accessibility → Display & Text Size → Larger Text."
            : nil
        let notes = [base, appleGuidance].compactMap { $0 }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    public var canInstallArtifact: Bool {
        guard
            !applicationIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let artifactPlatform
        else { return false }
        return !eligibleSelectedDevices(
            for: .installApp(
                AppArtifact(
                    platform: artifactPlatform, path: artifactPath, applicationIdentifier: applicationIdentifier)),
            platform: artifactPlatform
        ).isEmpty
    }

    public var hasArtifactPlatformMismatch: Bool {
        guard let artifactPlatform else { return false }
        return targetDevices.contains { $0.platform != artifactPlatform }
    }

    public var installTargetSummary: String {
        guard let artifactPlatform else { return "" }
        let artifact = AppArtifact(
            platform: artifactPlatform,
            path: artifactPath,
            applicationIdentifier: applicationIdentifier
        )
        return selectionEligibilityNote(
            for: .installApp(artifact),
            platform: artifactPlatform
        ) ?? ""
    }

    public var launchTargetSummary: String {
        guard let artifactPlatform else {
            return selectionEligibilityNote(for: .launchApp(applicationIdentifier: "")) ?? ""
        }
        return selectionEligibilityNote(
            for: .launchApp(applicationIdentifier: ""),
            platform: artifactPlatform
        ) ?? ""
    }

    public var canLaunchApp: Bool {
        !applicationIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !eligibleSelectedDevices(
                for: .launchApp(applicationIdentifier: applicationIdentifier),
                platform: artifactPlatform
            ).isEmpty
    }

    public var urlSelectionNote: String? {
        selectionEligibilityNote(for: .openURL(""))
    }

    public var activeAddDeviceType: DeviceSetupType? {
        switch activeFlow {
        case let .addDiscover(type), let .addEnroll(_, type), let .addAutomation(_, type): type
        default: nil
        }
    }

    public var addDeviceCandidates: [FleetDevice] {
        guard let activeAddDeviceType else { return [] }
        return
            devices
            .filter { !$0.isEnrolled && activeAddDeviceType.matches($0) }
            .sorted(by: Self.devicePresentationPrecedes)
    }

    public var reachableAddDeviceCandidates: [FleetDevice] {
        addDeviceCandidates.filter(\.isReachable)
    }

    public var selectedAddDevice: FleetDevice? {
        guard let addSelectedDeviceID else { return nil }
        return addDeviceCandidates.first { $0.id == addSelectedDeviceID }
    }

    public var selectedAndroidWirelessCandidate: AndroidWirelessCandidate? {
        guard let selectedAndroidWirelessCandidateID else { return nil }
        return androidWirelessCandidates.first { $0.id == selectedAndroidWirelessCandidateID }
    }

    public var selectedConnectedAndroidWirelessDevice: FleetDevice? {
        guard let selectedAndroidWirelessCandidate else { return nil }
        return connectedDevice(for: selectedAndroidWirelessCandidate)
    }

    public var connectedAndroidWirelessCandidates: [AndroidWirelessCandidate] {
        androidWirelessCandidates.filter { connectedDevice(for: $0) != nil }
    }

    public var availableAndroidWirelessCandidates: [AndroidWirelessCandidate] {
        androidWirelessCandidates.filter { connectedDevice(for: $0) == nil }
    }

    public var connectedUnadvertisedAndroidDevices: [FleetDevice] {
        let advertisedDeviceIDs = Set(androidWirelessCandidates.compactMap(androidDeviceID(for:)))
        return addDeviceCandidates.filter {
            $0.platform == .android && $0.isReachable && !advertisedDeviceIDs.contains($0.id)
        }
    }

    public var selectedConnectedAndroidDevice: FleetDevice? {
        guard let addSelectedDeviceID else { return nil }
        return connectedUnadvertisedAndroidDevices.first { $0.id == addSelectedDeviceID }
    }

    public var availableDeviceIcons: [DeviceIconChoice] {
        Self.deviceIconChoices
    }

    public init(
        defaults: UserDefaults = .standard,
        loginItem: any LoginItemManaging = SMAppServiceLoginItem(),
        coordinator: (any DeviceFleetCoordinating)? = nil,
        socketServer: FleetSocketServer? = nil,
        startsIPC: Bool = true,
        refreshInterval: Duration? = .seconds(10),
        statusRefreshInterval: Duration? = .seconds(1),
        setupCheckInterval: Duration = .seconds(2),
        initialDevices: [FleetDevice] = [],
        initiallyLoading: Bool = true
    ) {
        let identity = Self.appIdentity
        let preferences = Preferences(defaults: defaults)
        let resolvedCoordinator = coordinator ?? Self.makeLiveCoordinator(identity: identity)
        let savedCurrentDeviceID = preferences.string(DeviceFleetKey.currentDeviceID).map(DeviceID.init(rawValue:))
        Self.bringBackHiddenDevices(in: preferences)
        let removedDeviceIDs = Self.loadRemovedDeviceIDs(from: preferences)

        self.identity = identity
        self.coordinator = resolvedCoordinator
        self.preferences = preferences
        self.refreshInterval = refreshInterval
        self.statusRefreshInterval = statusRefreshInterval
        self.setupCheckInterval = setupCheckInterval
        self.devices = initialDevices
        self.presentationOrderIDs = initialDevices.sorted(by: Self.devicePresentationPrecedes).map(\.id)
        self.automaticallyRefreshDevices = preferences.bool(DeviceFleetKey.automaticallyRefreshDevices, default: false)
        self.savedCurrentDeviceID = savedCurrentDeviceID
        self.urlHistory = Self.loadURLHistory(from: preferences)
        self.deviceIconOverrides = Self.loadDeviceIconOverrides(from: preferences)
        self.removedDeviceIDs = removedDeviceIDs
        self.usesCompactDevicePresentation = preferences.bool(
            DeviceFleetKey.compactDevicePresentation,
            default: true
        )
        self.isLoading = initiallyLoading
        self.presence = MenuBarPresence(
            preferences: preferences,
            key: DeviceFleetKey.showOnlyWhileConnected,
            identity: identity
        )
        self.loginItem = LoginItemController(loginItem: loginItem, identity: identity)

        if startsIPC, let liveCoordinator = resolvedCoordinator as? DeviceFleetCoordinator {
            let server =
                socketServer
                ?? FleetSocketServer(path: identity.supportDirectoryURL.appendingPathComponent("device-fleet.sock"))
            self.socketServer = server
            self.socketHandler = { request in
                await liveCoordinator.handle(request)
            }
        } else {
            self.socketServer = nil
            self.socketHandler = nil
        }

        let initialFleetDevices = initialDevices.filter { !removedDeviceIDs.contains($0.id.rawValue) }
        if let savedCurrentDeviceID,
            initialFleetDevices.contains(where: {
                $0.id == savedCurrentDeviceID && $0.isReachable && $0.isEnrolled
            })
        {
            self.focusedDeviceID = savedCurrentDeviceID
            self.hasResolvedInitialFocus = true
        } else {
            self.focusedDeviceID = Self.defaultCurrentDevice(in: initialFleetDevices)?.id
        }
        syncPresence()
    }

    public func start() async {
        guard !hasStarted else { return }
        hasStarted = true
        startIPC()
        let updates = await coordinator.activityUpdates()
        guard hasStarted else { return }
        activityTask = Task { [weak self] in
            for await _ in updates {
                guard let self, self.hasStarted, !Task.isCancelled else { return }
                guard let snapshot = try? await self.coordinator.snapshotDevices() else { continue }
                guard self.hasStarted, !Task.isCancelled else { return }
                self.applyDevices(snapshot)
                await self.loadDeviceActions()
            }
        }
        await loadDeviceActions()
        await refreshNow()
        configureAutomaticRefresh()
    }

    public func stop() {
        hasStarted = false
        activityTask?.cancel()
        activityTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        statusTask?.cancel()
        statusTask = nil
        flowDismissTask?.cancel()
        flowDismissTask = nil
        endFlowTasks()
        socketServer?.stop()
        let coordinator = coordinator
        let cleanupFinished = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) {
            defer { cleanupFinished.signal() }
            await coordinator.shutdown()
        }
        _ = cleanupFinished.wait(timeout: .now() + 15)
    }

    public func refresh() {
        guard !isRefreshing else { return }
        Task { await refreshNow() }
    }

    public func refreshNow() async {
        await refreshInventory(reorder: true)
    }

    private func refreshInventory(reorder: Bool) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer {
            isRefreshing = false
            isLoading = false
        }

        do {
            _ = try await coordinator.discover()
            applyDevices(try await coordinator.snapshotDevices(), reorder: reorder)
            dismissedError = nil
            // A refresh nobody asked for mustn't take away an error they're reading.
            if reorder || errorPresentation?.title == DeviceFleetErrorPresentation.refreshTitle { clearError() }
        } catch let discoveryError {
            do {
                applyDevices(try await coordinator.snapshotDevices())
            } catch {
                // Preserve the last useful inventory when both discovery and
                // inventory loading fail.
            }
            let failure = DeviceFleetErrorPresentation.make(error: discoveryError, activity: "Refreshing devices")
            // Nor should it cover an error with its own, or bring back one they closed.
            if reorder || errorPresentation == nil && failure != dismissedError { setError(failure) }
        }
    }

    public func chooseDevice(_ deviceID: DeviceID) {
        chooseDevice(deviceID, mode: .exclusive)
    }

    public func chooseDevice(_ deviceID: DeviceID, mode: DeviceSelectionMode) {
        guard presentationOrderedDevices.contains(where: { $0.id == deviceID }) else { return }
        focusedDeviceID = deviceID
        switch mode {
        case .click, .exclusive:
            selectedDeviceIDs = [deviceID]
            selectionAnchorDeviceID = deviceID
        case .toggle:
            if selectedDeviceIDs.contains(deviceID) {
                selectedDeviceIDs.remove(deviceID)
            } else {
                selectedDeviceIDs.insert(deviceID)
            }
            selectionAnchorDeviceID = selectionAnchorDeviceID ?? deviceID
        case .range:
            let orderedIDs = presentationOrderedDevices.map(\.id)
            guard
                let clickedIndex = orderedIDs.firstIndex(of: deviceID),
                let anchorID = selectionAnchorDeviceID,
                let anchorIndex = orderedIDs.firstIndex(of: anchorID)
            else {
                selectedDeviceIDs = [deviceID]
                selectionAnchorDeviceID = deviceID
                break
            }
            let bounds = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
            selectedDeviceIDs = Set(bounds.map { orderedIDs[$0] })
        }
        hasResolvedInitialFocus = true
        savedCurrentDeviceID = nil
        preferences.set(deviceID.rawValue, for: DeviceFleetKey.currentDeviceID)
    }

    public func isDeviceSelected(_ deviceID: DeviceID) -> Bool {
        selectedDeviceIDs.contains(deviceID)
    }

    public func beginAddDeviceFlow() {
        guard !isWorking else { return }
        addFlowGeneration &+= 1
        flowDismissTask?.cancel()
        flowDismissTask = nil
        addSelectedDeviceID = nil
        addSelectedDeviceType = nil
        androidWirelessCandidates = []
        selectedAndroidWirelessCandidateID = nil
        clearError()
        activeFlow = .addType
    }

    public func selectAddDeviceType(_ type: DeviceSetupType) {
        guard activeFlow == .addType else { return }
        addSelectedDeviceType = type
    }

    public func continueAddDeviceType() async {
        guard activeFlow == .addType, let addSelectedDeviceType else { return }
        await chooseAddDeviceType(addSelectedDeviceType)
    }

    public func chooseAddDeviceType(_ type: DeviceSetupType) async {
        addFlowGeneration &+= 1
        addSelectedDeviceType = type
        addSelectedDeviceID = nil
        androidWirelessCandidates = []
        selectedAndroidWirelessCandidateID = nil
        activeFlow = .addDiscover(type)
        await refreshAddDeviceCandidates()
    }

    public func refreshAddDeviceCandidates() async {
        guard case let .addDiscover(type) = activeFlow, !isWorking else { return }
        if type == .android {
            await refreshAndroidWirelessCandidates()
            return
        }
        await refreshNow()
        let reachableIDs = Set(reachableAddDeviceCandidates.map(\.id))
        if addSelectedDeviceID.map({ !reachableIDs.contains($0) }) ?? true {
            addSelectedDeviceID = reachableAddDeviceCandidates.first?.id
        }
    }

    public func selectAndroidWirelessCandidate(_ candidateID: String) {
        guard
            activeFlow == .addDiscover(.android),
            androidWirelessCandidates.contains(where: { $0.id == candidateID }),
            !isWorking
        else { return }
        selectedAndroidWirelessCandidateID = candidateID
        addSelectedDeviceID = nil
    }

    public func connectSelectedAndroidWirelessDevice() async {
        guard
            activeFlow == .addDiscover(.android),
            let candidate = selectedAndroidWirelessCandidate,
            !isWorking,
            !isRefreshing
        else { return }
        let expectedFlow = activeFlow
        let expectedCandidateID = candidate.id
        let expectedGeneration = addFlowGeneration
        guard
            let device = await performModelChange(
                "Connecting Android phone",
                operation: {
                    try await coordinator.connectAndroidWirelessDevice(candidate)
                })
        else { return }
        guard
            activeFlow == expectedFlow,
            addFlowGeneration == expectedGeneration,
            selectedAndroidWirelessCandidateID == expectedCandidateID
        else { return }
        upsertDevice(device)
        addSelectedDeviceID = device.id
        activeFlow = .addEnroll(device.id, .android)
    }

    public func continueSelectedConnectedAndroidWirelessDevice() {
        guard
            activeFlow == .addDiscover(.android),
            let device = selectedConnectedAndroidWirelessDevice,
            !isWorking,
            !isRefreshing
        else { return }
        selectedAndroidWirelessCandidateID = nil
        addSelectedDeviceID = device.id
        activeFlow = .addEnroll(device.id, .android)
    }

    public func isAndroidWirelessCandidateConnected(_ candidate: AndroidWirelessCandidate) -> Bool {
        connectedDevice(for: candidate) != nil
    }

    public func androidWirelessDisplayName(_ candidate: AndroidWirelessCandidate) -> String {
        connectedDevice(for: candidate)?.name ?? candidate.displayName
    }

    public func selectAddDevice(_ deviceID: DeviceID) {
        guard
            case .addDiscover = activeFlow,
            reachableAddDeviceCandidates.contains(where: { $0.id == deviceID })
        else { return }
        addSelectedDeviceID = deviceID
        selectedAndroidWirelessCandidateID = nil
    }

    public func continueAddDeviceFlow() {
        guard
            case let .addDiscover(type) = activeFlow,
            let device = selectedAddDevice,
            device.isReachable
        else { return }
        activeFlow = .addEnroll(device.id, type)
    }

    public func enrollAddDevice() async {
        guard
            case let .addEnroll(deviceID, _) = activeFlow,
            let device = devices.first(where: { $0.id == deviceID }),
            device.isReachable,
            !device.isEnrolled
        else { return }
        let expectedFlow = activeFlow
        guard
            let enrolled = await performModelChange(
                "Enrolling \(device.name)",
                operation: {
                    try await coordinator.enroll(
                        deviceID: deviceID,
                        automationReady: false,
                        validatedControls: []
                    )
                })
        else { return }
        removedDeviceIDs.remove(deviceID.rawValue)
        persistRemovedDeviceIDs()
        upsertDevice(enrolled)
        chooseDevice(deviceID)
        syncPresence()
        if activeFlow == expectedFlow {
            finishAddDeviceFlow(device: enrolled, automationReady: false)
        }
    }

    public func runAddDeviceAutomationCheck() async {
        guard
            case let .addAutomation(deviceID, _) = activeFlow,
            devices.contains(where: { $0.id == deviceID })
        else { return }
        let expectedFlow = activeFlow
        chooseDevice(deviceID)
        await prepareFocusedAutomation()
        if activeFlow == expectedFlow,
            let device = devices.first(where: { $0.id == deviceID }), device.isAutomationReady
        {
            finishAddDeviceFlow(device: device, automationReady: true)
        }
    }

    public func finishAddDeviceWithoutAutomation() {
        guard !isWorking else { return }
        guard
            case let .addAutomation(deviceID, _) = activeFlow,
            let device = devices.first(where: { $0.id == deviceID })
        else { return }
        finishAddDeviceFlow(device: device, automationReady: false)
    }

    public func cancelMenuFlow() {
        guard !isWorking else { return }
        addFlowGeneration &+= 1
        flowDismissTask?.cancel()
        flowDismissTask = nil
        endFlowTasks()
        activeFlow = nil
        addSelectedDeviceType = nil
        addSelectedDeviceID = nil
        androidWirelessCandidates = []
        selectedAndroidWirelessCandidateID = nil
        clearError()
    }

    // MARK: Setup

    /// Shows what a device needs next and keeps looking until it has it.
    public func beginSetup(_ deviceID: DeviceID) {
        guard !isWorking, let device = devices.first(where: { $0.id == deviceID }) else { return }
        flowDismissTask?.cancel()
        flowDismissTask = nil
        endFlowTasks()
        clearError()
        setupChecklist = DeviceSetupChecklist(device: device)
        activeFlow = .setup(deviceID)
        setupTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.activeFlow == .setup(deviceID) else { return }
                if !self.isWorking { await self.checkSetup(deviceID) }
                do { try await Task.sleep(for: self.setupCheckInterval) } catch { return }
            }
        }
    }

    private func checkSetup(_ deviceID: DeviceID) async {
        guard let checklist = try? await coordinator.continueSetup(deviceID: deviceID),
            activeFlow == .setup(deviceID)
        else { return }
        if setupChecklist != checklist { setupChecklist = checklist }
        if let latest = try? await coordinator.snapshotDevices() { applyDevices(latest) }
        // Someone who opens setup to get a device going doesn't have to pick it afterwards.
        if checklist.isSetUp, selectedDeviceIDs.isEmpty { chooseDevice(deviceID) }
    }

    /// Starts full control, or tries again after something was fixed.
    public func performSetupAction() async {
        guard case let .setup(deviceID) = activeFlow, let checklist = setupChecklist, checklist.action != nil else {
            return
        }
        let previousFault = checklist.issue?.macFault
        await startAutomation(deviceID: deviceID)
        // The checklist says what went wrong, so the banner would only repeat it.
        clearError()
        guard activeFlow == .setup(deviceID), let device = devices.first(where: { $0.id == deviceID }) else { return }
        setupChecklist = DeviceSetupChecklist(device: device)
        // Trying again didn't fix it, so show the exact words.
        if device.automationIssue != nil, previousFault != nil { showsSetupDetails = true }
        // Fleet has now looked for Node everywhere twice. Installing it is the only fix left.
        if let fault = device.automationIssue?.macFault, fault == previousFault,
            fault == .nodeMissing || fault == .nodeTooOld, let page = URL(string: "https://nodejs.org/en/download")
        {
            NSWorkspace.shared.open(page)
        }
    }

    private func endFlowTasks() {
        setupTask?.cancel()
        setupTask = nil
        appsTask?.cancel()
        appsTask = nil
        setupChecklist = nil
        showsSetupDetails = false
        appChoices = []
        isLoadingApps = false
        selectedAppIdentifier = nil
        otherActionDeviceIDs = []
        appSearchText = ""
    }

    // MARK: Actions people make

    public func actions(for deviceID: DeviceID) -> [DeviceAction] {
        deviceActions.filter { $0.deviceID == deviceID }
    }

    private func loadDeviceActions() async {
        guard let latest = try? await coordinator.actions(deviceID: nil), latest != deviceActions else { return }
        deviceActions = latest
    }

    public func beginCreateAction(_ deviceID: DeviceID) {
        guard !isWorking, let device = devices.first(where: { $0.id == deviceID }), device.setupStage == .ready,
            !device.lacksDeveloperFiles
        else { return }
        flowDismissTask?.cancel()
        flowDismissTask = nil
        endFlowTasks()
        clearError()
        activeFlow = .createAction(deviceID)
        loadAppChoices(deviceID)
    }

    public func reloadAppChoices() {
        guard case let .createAction(deviceID) = activeFlow else { return }
        clearError()
        loadAppChoices(deviceID)
    }

    private func loadAppChoices(_ deviceID: DeviceID) {
        appsTask?.cancel()
        isLoadingApps = true
        appsTask = Task { [weak self] in
            guard let self else { return }
            do {
                // The quick answer first, then the same list with every name read properly.
                for readingNames in [false, true] {
                    let apps = try await self.coordinator.installedApps(
                        deviceID: deviceID, readingNames: readingNames)
                    guard !Task.isCancelled, self.activeFlow == .createAction(deviceID) else { return }
                    self.appChoices = apps
                    if apps.allSatisfy(\.hasProperName) { break }
                }
            } catch {
                guard !Task.isCancelled, self.activeFlow == .createAction(deviceID) else { return }
                self.setError(error, activity: "Listing apps")
            }
            self.isLoadingApps = false
        }
    }

    public var filteredAppChoices: [InstalledApp] {
        let search = appSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return appChoices }
        return appChoices.filter {
            $0.name.localizedStandardContains(search) || $0.identifier.localizedStandardContains(search)
        }
    }

    public func selectApp(_ identifier: String) { selectedAppIdentifier = identifier }

    /// Other set-up devices on the same platform, which could have the same app.
    public var otherActionDevices: [FleetDevice] {
        guard case let .createAction(deviceID) = activeFlow,
            let device = devices.first(where: { $0.id == deviceID })
        else { return [] }
        return presentationOrderedDevices.filter {
            $0.id != deviceID && $0.platform == device.platform && $0.isEnrolled && !$0.lacksDeveloperFiles
        }
    }

    public func setAlsoAdd(_ isOn: Bool, to deviceID: DeviceID) {
        if isOn { otherActionDeviceIDs.insert(deviceID) } else { otherActionDeviceIDs.remove(deviceID) }
    }

    public func saveNewAction() async {
        guard case let .createAction(deviceID) = activeFlow,
            let app = appChoices.first(where: { $0.identifier == selectedAppIdentifier })
        else { return }
        let targets = [deviceID] + otherActionDevices.map(\.id).filter(otherActionDeviceIDs.contains)
        guard
            await performModelChange(
                "Adding the action",
                operation: {
                    for target in targets {
                        _ = try await coordinator.addAction(
                            deviceID: target, appIdentifier: app.identifier, appName: app.name)
                    }
                    return true
                }) == true
        else { return }
        await loadDeviceActions()
        cancelMenuFlow()
    }

    public func removeDeviceAction(_ action: DeviceAction) async {
        guard
            await performModelChange(
                "Removing the action",
                operation: {
                    try await coordinator.removeAction(id: action.id)
                    return true
                }) == true
        else { return }
        await loadDeviceActions()
    }

    public func runDeviceAction(_ action: DeviceAction) async {
        _ = await submit(action.command, to: [action.deviceID], activity: "Opening \(action.appName)")
        if lastOutcomes[action.deviceID]?.status == .succeeded {
            showOutcome("Opened \(action.appName)", for: action.deviceID)
        }
    }

    private func showOutcome(_ text: String, for deviceID: DeviceID) {
        recentOutcomes[deviceID] = text
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.recentOutcomes[deviceID] == text else { return }
            self.recentOutcomes[deviceID] = nil
        }
    }

    /// The one line under a device's name.
    public func line(for device: FleetDevice) -> String {
        recentOutcomes[device.id] ?? device.shortStatus
    }

    public func beginRenameDevice(_ deviceID: DeviceID) {
        guard !isWorking, let device = devices.first(where: { $0.id == deviceID }) else { return }
        flowDismissTask?.cancel()
        flowDismissTask = nil
        renameText = device.customName ?? device.name
        clearError()
        activeFlow = .renameDevice(deviceID)
    }

    public func saveDeviceName() async {
        guard case let .renameDevice(deviceID) = activeFlow else { return }
        let value = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { setUserError("Enter a device name"); return }
        let expectedFlow = activeFlow
        guard
            let updated = await performModelChange(
                "Renaming device",
                operation: {
                    try await coordinator.updateAlias(value, deviceID: deviceID)
                })
        else { return }
        applyDevices(devices.map { $0.id == updated.id ? updated : $0 })
        if activeFlow == expectedFlow { activeFlow = nil }
    }

    public func resetDeviceName(_ deviceID: DeviceID) async {
        guard
            let updated = await performModelChange(
                "Resetting device name",
                operation: {
                    try await coordinator.resetAlias(deviceID: deviceID)
                })
        else { return }
        applyDevices(devices.map { $0.id == updated.id ? updated : $0 })
        if activeFlow == .renameDevice(deviceID) { activeFlow = nil }
    }

    public func beginRemoveDevice(_ deviceID: DeviceID) {
        guard !isWorking else { return }
        guard presentationOrderedDevices.contains(where: { $0.id == deviceID }) else { return }
        flowDismissTask?.cancel()
        flowDismissTask = nil
        clearError()
        activeFlow = .removeConfirmation(deviceID)
    }

    public func confirmRemoveDevice() async {
        guard
            case let .removeConfirmation(deviceID) = activeFlow,
            let device = devices.first(where: { $0.id == deviceID })
        else { return }
        let expectedFlow = activeFlow
        guard
            await performModelChange(
                "Removing \(device.name)",
                operation: {
                    try await coordinator.forget(deviceID: deviceID)
                    return true
                }) == true
        else { return }
        removedDeviceIDs.insert(deviceID.rawValue)
        persistRemovedDeviceIDs()
        deviceIconOverrides.removeValue(forKey: deviceID.rawValue)
        persistDeviceIconOverrides()
        applyDevices(devices.filter { $0.id != deviceID })
        if activeFlow == expectedFlow {
            activeFlow = .removeDone(device.name)
            scheduleFlowDismissal()
        }
    }

    public func setDeviceIcon(_ symbol: String?, for deviceID: DeviceID) {
        guard presentationOrderedDevices.contains(where: { $0.id == deviceID }) else { return }
        if let symbol {
            guard Self.deviceIconChoices.contains(where: { $0.symbol == symbol }) else { return }
            deviceIconOverrides[deviceID.rawValue] = symbol
        } else {
            deviceIconOverrides.removeValue(forKey: deviceID.rawValue)
        }
        persistDeviceIconOverrides()
    }

    public func deviceIconOverride(for deviceID: DeviceID) -> String? {
        guard
            let symbol = deviceIconOverrides[deviceID.rawValue],
            Self.deviceIconChoices.contains(where: { $0.symbol == symbol })
        else { return nil }
        return symbol
    }

    public func iconSymbol(for device: FleetDevice) -> String {
        deviceIconOverride(for: device.id) ?? device.defaultIconSymbol
    }

    public func iconOverrideTitle(for deviceID: DeviceID) -> String? {
        guard let symbol = deviceIconOverride(for: deviceID) else { return nil }
        return Self.deviceIconChoices.first(where: { $0.symbol == symbol })?.title
    }

    public func isDeviceRemovedFromFleet(_ deviceID: DeviceID) -> Bool {
        removedDeviceIDs.contains(deviceID.rawValue)
    }

    public func enrollFocusedDevice() async {
        guard let focusedDevice else { return }
        chooseDevice(focusedDevice.id)
        guard
            let enrolled = await performModelChange(
                "Enrolling \(focusedDevice.name)",
                operation: {
                    try await coordinator.enroll(
                        deviceID: focusedDevice.id,
                        automationReady: false,
                        validatedControls: []
                    )
                })
        else { return }
        upsertDevice(enrolled)
    }

    public func recordFocusedControlAsValidated(_ capability: DeviceCapability) async {
        guard let focusedDevice else { return }
        let allowedControls: Set<DeviceCapability> = [.lock, .unlock, .restart, .shutdown]
        guard allowedControls.contains(capability) else {
            setUserError("Only device controls can be recorded as validated")
            return
        }
        guard focusedDevice.platform != .apple || capability != .shutdown else {
            setUserError("Apple device shutdown is unavailable")
            return
        }
        var validatedControls = focusedDevice.capabilities.intersection(allowedControls)
        validatedControls.insert(capability)
        guard
            let updated = await performLeasedModelChange(
                "Recording validated control",
                deviceID: focusedDevice.id,
                operation: {
                    try await coordinator.enroll(
                        deviceID: focusedDevice.id,
                        automationReady: focusedDevice.isAutomationReady,
                        validatedControls: validatedControls
                    )
                })
        else { return }
        upsertDevice(updated)
    }

    public var automationUnlockGuidance: String {
        "Keep the device unlocked. If a passcode is requested, enter it on the device. Fleet does not store or enter passcodes."
    }

    public func canStartAutomation(deviceID: DeviceID) -> Bool {
        guard let device = devices.first(where: { $0.id == deviceID }) else { return false }
        return isReadyForBasicActions(device) && !device.isOlderApple && !device.isAutomationReady && !isWorking
    }

    public func canStopAutomation(deviceID: DeviceID) -> Bool {
        devices.contains { $0.id == deviceID && $0.isAutomationReady } && !isWorking
    }

    public func startAutomation(deviceID: DeviceID) async {
        guard let device = devices.first(where: { $0.id == deviceID }), !isWorking else { return }
        guard isReadyForBasicActions(device) else {
            setUserError(
                "Connect and enrol the device, confirm developer access, then start automation. "
                    + automationUnlockGuidance)
            return
        }
        guard
            let updated = await performLeasedModelChange(
                "Starting automation on \(device.name)",
                deviceID: deviceID,
                operation: { try await coordinator.prepareAutomation(deviceID: deviceID) })
        else { return }
        upsertDevice(updated)
    }

    public func stopAutomation(deviceID: DeviceID) async {
        guard let device = devices.first(where: { $0.id == deviceID }), !isWorking else { return }
        guard
            let updated = await performLeasedModelChange(
                "Stopping automation on \(device.name)",
                deviceID: deviceID,
                operation: { try await coordinator.stopAutomation(deviceID: deviceID) })
        else { return }
        upsertDevice(updated)
        devicePreferences.removeValue(forKey: deviceID)
    }

    public func prepareFocusedAutomation() async {
        guard let focusedDeviceID else { return }
        await startAutomation(deviceID: focusedDeviceID)
    }

    public func resetFocusedAutomation() async {
        guard let focusedDeviceID else { return }
        await stopAutomation(deviceID: focusedDeviceID)
    }

    public func performURLAction() async {
        do {
            let url = try FleetValidation.deviceReachableURL(urlText)
            let canonicalURL = url.absoluteString
            let targetIDs = eligibleSelectedDevices(for: .openURL(canonicalURL)).map(\.id)
            if await submit(.openURL(canonicalURL), to: targetIDs, activity: "Opening URL") {
                urlText = canonicalURL
                recordURLInHistory(canonicalURL)
            }
        } catch {
            setError(error, activity: "Opening URL")
        }
    }

    public func selectHistoryURL(_ url: String) {
        guard urlHistory.contains(url) else { return }
        urlText = url
    }

    public func performInstallAction() async {
        let identifier = applicationIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else {
            setUserError("Enter an application identifier")
            return
        }
        guard let platform = artifactPlatform else {
            setUserError("Choose a physical-device .app bundle or a single APK")
            return
        }
        let artifact = AppArtifact(platform: platform, path: artifactPath, applicationIdentifier: identifier)
        let targetIDs = eligibleSelectedDevices(for: .installApp(artifact), platform: platform).map(\.id)
        guard !targetIDs.isEmpty else {
            setUserError(
                "No selected reachable, enrolled \(platform == .apple ? "Apple" : "Android") device can install this app"
            )
            return
        }
        _ = await submit(.installApp(artifact), to: targetIDs, activity: "Installing app")
    }

    public func performLaunchAction() async {
        let identifier = applicationIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else {
            setUserError("Enter an application identifier")
            return
        }
        let command = DeviceCommand.launchApp(applicationIdentifier: identifier)
        let targetIDs = eligibleSelectedDevices(for: command, platform: artifactPlatform).map(\.id)
        _ = await submit(
            command, to: targetIDs, activity: "Launching app")
    }

    public func refreshSelectedDevicePreferences() async {
        let targetIDs = eligibleSelectedDevices(for: .readPreferences).map(\.id)
        guard !targetIDs.isEmpty else { return }
        guard !isWorking, !isRefreshing else { return }
        _ = await submit(.readPreferences, to: targetIDs, activity: "Reading display settings")
    }

    public func toggleSelectedAppearance() async {
        await setSelectedAppearance(selectedAppearanceState == .dark ? .light : .dark)
    }

    public func setSelectedAppearance(_ requested: DeviceAppearance) async {
        let command = DeviceCommand.setAppearance(requested)
        let targetIDs = eligibleSelectedDevices(for: command).map(\.id)
        guard !targetIDs.isEmpty else {
            setUserError(appearanceSelectionNote ?? "No selected device supports appearance changes")
            return
        }
        _ = await submit(command, to: targetIDs, activity: "Changing appearance")
    }

    public func adjustSelectedTextSize(_ adjustment: TextSizeAdjustment) async {
        let command = DeviceCommand.adjustTextSize(adjustment)
        let targetIDs = eligibleSelectedDevices(for: command).map(\.id)
        guard !targetIDs.isEmpty else {
            setUserError(textSizeSelectionNote ?? "No selected device supports text size changes")
            return
        }
        _ = await submit(command, to: targetIDs, activity: "Changing text size")
    }

    public func performFocusedAction(_ command: DeviceCommand) async {
        guard let focusedDevice, focusedDevice.isEnrolled, focusedDevice.isReachable else {
            setUserError("Choose a reachable enrolled device")
            return
        }
        _ = await submit(command, to: [focusedDevice.id], activity: command.activityDescription)
    }

    public func cancelCurrentJob() async {
        guard let currentJobID else { return }
        do {
            try await coordinator.cancelJob(id: currentJobID)
            let job = try await coordinator.job(id: currentJobID)
            apply(job)
        } catch {
            setError(error, activity: "Cancelling action")
        }
    }

    public func chooseArtifact() {
        let panel = NSOpenPanel()
        panel.title = "Choose an app to install"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        var contentTypes = [UTType.applicationBundle]
        if let apk = UTType(filenameExtension: "apk") {
            contentTypes.append(apk)
        }
        panel.allowedContentTypes = contentTypes
        guard panel.runModal() == .OK, let url = panel.url else { return }
        acceptArtifactSelection(url)
    }

    @discardableResult
    public func acceptArtifactSelection(_ url: URL) -> Bool {
        guard ["app", "apk"].contains(url.pathExtension.lowercased()) else {
            artifactPath = ""
            setUserError("Choose a physical-device .app bundle or a single APK")
            return false
        }
        artifactPath = url.path
        clearError()
        return true
    }

    public func quit() {
        NSApplication.shared.terminate(nil)
    }

    public func lastOutcome(for deviceID: DeviceID) -> DeviceOperationResult? {
        lastOutcomes[deviceID]
    }

    public static func preview(_ state: DeviceFleetPreviewState) -> DeviceFleetModel {
        let suiteName = appIdentity.previewIdentity.bundleIdentifier + ".\(state.rawValue)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        var fixtures = state == .empty || state == .loading ? [] : previewDevices
        if state == .mixedDeviceSettings,
            let index = fixtures.firstIndex(where: { $0.name == "iPad mini" })
        {
            fixtures[index].readiness = .reserved
            fixtures[index].isAutomationReady = true
            fixtures[index].statusDetail = nil
        }
        let model = DeviceFleetModel(
            defaults: defaults,
            loginItem: NullLoginItem(),
            coordinator: PreviewCoordinator(devices: fixtures),
            startsIPC: false,
            refreshInterval: nil,
            statusRefreshInterval: nil,
            initialDevices: fixtures,
            initiallyLoading: state == .loading
        )
        model.focusedDeviceID = fixtures.first?.id

        switch state {
        case .loading, .empty, .settings, .settingsAccessibility, .noSelection:
            break
        case .unknownLevels, .mixedLevels:
            let androids = model.devices.filter { $0.platform == .android && $0.isReachable }
            for (offset, device) in androids.enumerated() {
                if let index = model.devices.firstIndex(where: { $0.id == device.id }) {
                    model.devices[index].isEnrolled = true
                    model.devices[index].readiness = .online
                    model.devices[index].statusDetail = nil
                }
                model.chooseDevice(device.id, mode: offset == 0 ? .exclusive : .toggle)
                if state == .mixedLevels {
                    model.devicePreferences[device.id] = DevicePreferences(
                        appearance: offset == 0 ? .light : .dark, canSetAppearance: true,
                        volumePercent: offset == 0 ? 25 : 75, brightnessPercent: 60,
                        canSetVolume: true, canSetBrightness: true)
                }
            }
        case .renameDevice:
            if let device = fixtures.first {
                model.beginRenameDevice(device.id)
                model.renameText = "Personal iPhone"
            }
        case .connectedSelection:
            if let index = model.devices.firstIndex(where: { $0.platform == .apple && $0.isReachable }) {
                model.devices[index].isAutomationReady = false
                model.devices[index].readiness = .online
                model.devices[index].statusDetail = nil
                model.chooseDevice(model.devices[index].id)
            }
        case .compact:
            model.usesCompactDevicePresentation = true
            if let device = model.devices.first(where: { $0.name == "iPad mini" }) {
                model.focusedDeviceID = device.id
            }
        case .mixed:
            model.focusedDeviceID = fixtures.first(where: { !$0.isEnrolled })?.id
        case .working:
            model.usesCompactDevicePresentation = true
            if let device = model.devices.first(where: { $0.name == "iPhone 14 Pro" }) {
                model.chooseDevice(device.id)
            }
            model.isWorking = true
            model.currentActivity = "Opening URL"
            model.currentJobID = UUID(uuidString: "B5E6F2D8-E205-4E0B-9EA1-SAMPLE0001")
            model.urlText = "https://example.com"
            model.urlHistory = ["https://example.com", "https://192.0.2.14:8443/test"]
            if let index = model.devices.firstIndex(where: { $0.name == "iPhone 14 Pro" }) {
                model.devices[index].readiness = .interacting
                model.devices[index].statusDetail = "menu: Opening URL"
                model.focusedDeviceID = model.devices[index].id
            }
        case .partialFailure:
            guard let failedDevice = fixtures.first(where: { $0.readiness == .offline }) else { break }
            model.focusedDeviceID = failedDevice.id
            let request = FleetJobRequest(
                target: .devices([failedDevice.id]),
                command: .openURL("https://example.com"),
                owner: "menu"
            )
            let results = [
                DeviceOperationResult(
                    deviceID: failedDevice.id,
                    status: .failed,
                    errorMessage: "Device is offline",
                    finishedAt: previewDate
                )
            ]
            model.apply(
                FleetJob(
                    request: request, status: .completed, results: results, createdAt: previewDate,
                    finishedAt: previewDate))
        case .simpleList, .simpleListAway:
            model.usePreviewFleet()
            if let device = model.devices.first { model.chooseDevice(device.id) }
        case .setupUnlock, .setupDeveloperMode, .setupMacFault:
            model.usePreviewFleet()
            let name = state == .setupMacFault ? "demoduo" : "demophone 14pro"
            guard var device = model.devices.first(where: { $0.name == name }) else { break }
            if state == .setupDeveloperMode {
                device.liveState = DeviceLiveState(
                    checkedAt: previewDate, isHere: true, isLocked: false, isDeveloperModeOn: false)
            }
            if state == .setupMacFault {
                device.automationIssue = AutomationIssue(
                    DeviceFleetError.macFault(.nodeMissing, detail: "env: node: No such file or directory"))
            }
            model.activeFlow = .setup(device.id)
            model.setupChecklist = DeviceSetupChecklist(device: device)
        case .olderPhone, .olderPhoneSetup, .olderPhoneTrust:
            model.usePreviewFleet()
            var phone = previewOlderPhone
            if state == .olderPhoneTrust {
                phone.isPaired = false
                phone.isEnrolled = false
            }
            phone.recomputeReadiness()
            model.devices.append(phone)
            model.presentationOrderIDs.append(phone.id)
            model.chooseDevice(phone.id)
            guard state != .olderPhone else { break }
            model.activeFlow = .setup(phone.id)
            model.setupChecklist = DeviceSetupChecklist(device: phone)
        case .createAction:
            model.usePreviewFleet()
            guard let device = model.devices.first(where: { $0.name == "Google Pixel 3a" }) else { break }
            model.activeFlow = .createAction(device.id)
            model.appChoices = previewApps
            model.selectedAppIdentifier = previewApps.first?.identifier
        case .addDevice:
            model.activeFlow = .addType
            model.addSelectedDeviceType = .iPhone
        case .addDeviceEmpty:
            if let index = model.devices.firstIndex(where: { $0.platform == .android && !$0.isEnrolled }) {
                model.devices[index].connections = []
                model.devices[index].readiness = .offline
            }
            model.activeFlow = .addDiscover(.android)
        case .addDeviceAutomation:
            if let index = model.devices.firstIndex(where: { $0.platform == .android && !$0.isEnrolled }) {
                model.devices[index].isEnrolled = true
                model.devices[index].readiness = .needsAttention
                model.focusedDeviceID = model.devices[index].id
                model.addSelectedDeviceType = .android
                model.addSelectedDeviceID = model.devices[index].id
                model.activeFlow = .addAutomation(model.devices[index].id, .android)
            }
        case .removeDevice:
            if let device = fixtures.first(where: { $0.name == "iPhone XS" }) {
                model.focusedDeviceID = device.id
                model.activeFlow = .removeConfirmation(device.id)
            }
        case .customIcon:
            model.usesCompactDevicePresentation = true
            if let device = fixtures.first(where: { $0.platform == .android }) {
                model.focusedDeviceID = device.id
                model.setDeviceIcon("rectangle.portrait.fill", for: device.id)
            }
        case .automationFailure:
            if let index = model.devices.firstIndex(where: { $0.platform == .android && !$0.isEnrolled }) {
                model.devices[index].isEnrolled = true
                model.devices[index].readiness = .needsAttention
                model.focusedDeviceID = model.devices[index].id
                model.addSelectedDeviceType = .android
                model.addSelectedDeviceID = model.devices[index].id
                model.activeFlow = .addAutomation(model.devices[index].id, .android)
                model.setError(
                    rawMessage: previewAutomationFailure,
                    code: DeviceFleetError.transport(previewAutomationFailure).code,
                    activity: "Checking automation on \(model.devices[index].name)"
                )
            }
        case .error:
            if let device = fixtures.first(where: { $0.name == "Galaxy S22" }) {
                model.focusedDeviceID = device.id
                model.setError(
                    rawMessage: previewAutomationFailure,
                    code: DeviceFleetError.transport(previewAutomationFailure).code,
                    activity: "Checking automation on \(device.name)"
                )
            }
        case .addAndroidWireless:
            model.activeFlow = .addDiscover(.android)
            model.addSelectedDeviceType = .android
            model.androidWirelessCandidates = previewAndroidWirelessCandidates
            model.selectedAndroidWirelessCandidateID = previewAndroidWirelessCandidates.first?.id
        case .addAndroidConnectionFailure:
            model.activeFlow = .addDiscover(.android)
            model.addSelectedDeviceType = .android
            model.androidWirelessCandidates = previewAndroidWirelessCandidates
            model.selectedAndroidWirelessCandidateID = previewAndroidWirelessCandidates.last?.id
            model.setError(
                rawMessage: previewAndroidConnectionFailure,
                code: DeviceFleetError.transport(previewAndroidConnectionFailure).code,
                activity: "Connecting Android phone"
            )
        case .multiSelection:
            model.usesCompactDevicePresentation = true
            if let apple = fixtures.first(where: { $0.name == "iPad mini" }),
                let secondApple = fixtures.first(where: { $0.name == "iPad Pro" })
            {
                model.chooseDevice(secondApple.id)
                model.chooseDevice(apple.id, mode: .toggle)
                model.urlText = "https://example.com"
            }
        case .mixedDeviceSettings:
            model.usesCompactDevicePresentation = true
            if let apple = fixtures.first(where: { $0.name == "iPad mini" }),
                let android = fixtures.first(where: { $0.name == "Pixel 8" })
            {
                model.chooseDevice(android.id)
                model.chooseDevice(apple.id, mode: .toggle)
                model.devicePreferences = [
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
            }
        }
        model.syncPresence()
        return model
    }

    // MARK: Private

    private func usePreviewFleet() {
        usesCompactDevicePresentation = false
        devices = previewFleet
        presentationOrderIDs = previewFleet.sorted(by: Self.devicePresentationPrecedes).map(\.id)
        deviceActions = [
            DeviceAction(
                deviceID: previewFleet[0].id, appIdentifier: "org.example.review.storagebattery",
                appName: "Storage battery")
        ]
    }

    private var artifactPlatform: DevicePlatform? {
        switch URL(fileURLWithPath: artifactPath).pathExtension.lowercased() {
        case "app": .apple
        case "apk": .android
        default: nil
        }
    }

    private func eligibleSelectedDevices(
        for command: DeviceCommand,
        platform: DevicePlatform? = nil
    ) -> [FleetDevice] {
        baseEligibleSelectedDevices(for: command, platform: platform).filter { device in
            switch command {
            case .setAppearance:
                if device.platform == .apple {
                    switch preferenceAvailability(for: command, deviceID: device.id) {
                    case .unknown: true
                    case .available: devicePreferences[device.id]?.canSetAppearance == true
                    case .unsupported: false
                    }
                } else {
                    switch preferenceAvailability(for: command, deviceID: device.id) {
                    case .unknown: true
                    case .available: devicePreferences[device.id]?.canSetAppearance == true
                    case .unsupported: false
                    }
                }
            case .setVolume:
                devicePreferences[device.id]?.canSetVolume == true
                    || devicePreferences[device.id]?.volumeDetail == nil
            case .setBrightness:
                devicePreferences[device.id]?.canSetBrightness == true
                    || devicePreferences[device.id]?.brightnessDetail == nil
            case .adjustTextSize, .setTextScale:
                devicePreferences[device.id]?.canSetTextSize == true
            case .readPreferences:
                device.platform != .apple || device.isAutomationReady
            default:
                true
            }
        }
    }

    private func isReadyForBasicActions(_ device: FleetDevice) -> Bool {
        device.isEnrolled && device.isReachable && device.isPaired && device.isDeveloperModeEnabled
    }

    private func baseEligibleSelectedDevices(
        for command: DeviceCommand,
        platform: DevicePlatform? = nil
    ) -> [FleetDevice] {
        targetDevices.filter { device in
            isReadyForBasicActions(device)
                && (platform == nil || device.platform == platform)
                && device.capabilities.contains(command.capability)
        }
    }

    private func selectionEligibilityNote(
        for command: DeviceCommand,
        platform: DevicePlatform? = nil
    ) -> String? {
        guard !targetDevices.isEmpty else { return "Select one or more devices above." }
        let eligibleIDs = Set(eligibleSelectedDevices(for: command, platform: platform).map(\.id))
        let skipped = targetDevices.filter { !eligibleIDs.contains($0.id) }
        guard !skipped.isEmpty else { return nil }

        var reasons: [String] = []
        let offline = skipped.filter { !$0.isReachable }.count
        let setup = skipped.filter { $0.isReachable && !isReadyForBasicActions($0) }.count
        let platformMismatch = skipped.filter {
            isReadyForBasicActions($0) && platform != nil && $0.platform != platform
        }.count
        let needsAutomation = skipped.filter {
            command == .readPreferences && $0.platform == .apple
                && isReadyForBasicActions($0) && !$0.isAutomationReady
        }.count
        let supportUnknown = skipped.filter {
            isReadyForBasicActions($0)
                && (platform == nil || $0.platform == platform)
                && $0.capabilities.contains(command.capability)
                && (!command.requiresAutomation(on: $0.platform) || $0.isAutomationReady)
                && requiresObservedPreferenceSupport(command)
                && preferenceAvailability(for: command, deviceID: $0.id) == .unknown
        }.count
        let unsupported =
            skipped.count - offline - setup - platformMismatch - needsAutomation - supportUnknown
        if offline > 0 { reasons.append("\(offline) offline") }
        if setup > 0 { reasons.append("\(setup) needing setup") }
        if platformMismatch > 0 {
            reasons.append("\(platformMismatch) on the other platform")
        }
        if needsAutomation > 0 { reasons.append("\(needsAutomation) with automation stopped") }
        if supportUnknown > 0 { reasons.append("\(supportUnknown) not yet checked") }
        if unsupported > 0 { reasons.append("\(unsupported) unsupported") }

        let eligibleCount = targetDevices.count - skipped.count
        let prefix =
            eligibleCount == 0
            ? "No selected device can use this action."
            : "Runs on \(eligibleCount) of \(targetDevices.count) selected devices."
        let retry = supportUnknown > 0 ? " Refresh device settings and try again." : ""
        return "\(prefix) Skips \(reasons.joined(separator: ", ")).\(retry)"
    }

    private func requiresObservedPreferenceSupport(_ command: DeviceCommand) -> Bool {
        switch command {
        case .setAppearance, .adjustTextSize, .setTextScale: true
        default: false
        }
    }

    private func preferenceAvailability(
        for command: DeviceCommand,
        deviceID: DeviceID
    ) -> DevicePreferenceAvailability {
        guard let preferences = devicePreferences[deviceID] else { return .unknown }
        return switch command {
        case .setAppearance:
            preferences.appearanceAvailability
        case .adjustTextSize, .setTextScale:
            preferences.textSizeAvailability
        default:
            .available
        }
    }

    private func refreshAndroidWirelessCandidates() async {
        guard activeFlow == .addDiscover(.android), !isRefreshing else { return }
        let expectedFlow = activeFlow
        let expectedGeneration = addFlowGeneration
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let discoveredDevices = try await coordinator.discover()
            let candidates = try await coordinator.browseAndroidWirelessDevices()
            guard activeFlow == expectedFlow, addFlowGeneration == expectedGeneration else { return }
            applyDevices(discoveredDevices)
            let enrolledIDs = Set(devices.filter(\.isEnrolled).map(\.id))
            let uniqueCandidates = Dictionary(
                candidates.map { (androidCandidateIdentity($0), $0) },
                uniquingKeysWith: { lhs, rhs in lhs.id < rhs.id ? lhs : rhs }
            ).values
            androidWirelessCandidates =
                uniqueCandidates
                .filter { candidate in
                    guard let deviceID = androidDeviceID(for: candidate) else { return true }
                    return !enrolledIDs.contains(deviceID)
                }
                .sorted(by: androidWirelessCandidatePrecedes)
            let candidateIDs = Set(androidWirelessCandidates.map(\.id))
            let connectedDeviceIDs = Set(connectedUnadvertisedAndroidDevices.map(\.id))
            let hasValidCandidateSelection = selectedAndroidWirelessCandidateID.map(candidateIDs.contains) ?? false
            let hasValidDeviceSelection = addSelectedDeviceID.map(connectedDeviceIDs.contains) ?? false
            if !hasValidCandidateSelection && !hasValidDeviceSelection {
                if let connectedCandidate = connectedAndroidWirelessCandidates.first {
                    selectedAndroidWirelessCandidateID = connectedCandidate.id
                    addSelectedDeviceID = nil
                } else if let connectedDevice = connectedUnadvertisedAndroidDevices.first {
                    addSelectedDeviceID = connectedDevice.id
                    selectedAndroidWirelessCandidateID = nil
                } else {
                    selectedAndroidWirelessCandidateID = androidWirelessCandidates.first?.id
                    addSelectedDeviceID = nil
                }
            }
            clearError()
        } catch is CancellationError {
            guard activeFlow == expectedFlow, addFlowGeneration == expectedGeneration else { return }
            setUserError("The Android device search was cancelled.", title: "Search cancelled")
        } catch {
            guard activeFlow == expectedFlow, addFlowGeneration == expectedGeneration else { return }
            setError(error, activity: "Searching for Android phones")
        }
    }

    private func androidWirelessCandidatePrecedes(
        _ lhs: AndroidWirelessCandidate,
        _ rhs: AndroidWirelessCandidate
    ) -> Bool {
        let lhsConnected = connectedDevice(for: lhs) != nil
        let rhsConnected = connectedDevice(for: rhs) != nil
        if lhsConnected != rhsConnected { return lhsConnected }
        let nameOrder = lhs.displayName.localizedStandardCompare(rhs.displayName)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        return lhs.id < rhs.id
    }

    private func connectedDevice(for candidate: AndroidWirelessCandidate) -> FleetDevice? {
        guard let deviceID = androidDeviceID(for: candidate) else { return nil }
        return devices.first { $0.id == deviceID && $0.isReachable }
    }

    private func androidDeviceID(for candidate: AndroidWirelessCandidate) -> DeviceID? {
        candidate.serialHint.map { DeviceID(platform: .android, nativeIdentifier: $0) }
    }

    private func androidCandidateIdentity(_ candidate: AndroidWirelessCandidate) -> String {
        candidate.serialHint?.lowercased() ?? candidate.id
    }

    private func submit(_ command: DeviceCommand, to deviceIDs: [DeviceID], activity: String) async -> Bool {
        guard !deviceIDs.isEmpty else {
            setUserError("Choose a reachable enrolled device")
            return false
        }
        guard !isWorking else {
            setUserError("Wait for the current menu job to finish or cancel it")
            return false
        }

        let preparationTargets = devices.filter {
            deviceIDs.contains($0.id) && command.requiresAutomation(on: $0.platform) && !$0.isAutomationReady
        }.map(\.id)
        isWorking = true
        currentActivity =
            preparationTargets.isEmpty
            ? activity : "Starting full control. This takes a minute or two"
        clearError()
        defer {
            isWorking = false
            currentActivity = nil
            currentJobID = nil
        }

        var wasAccepted = false
        do {
            let request = FleetJobRequest(
                target: .devices(deviceIDs),
                command: command,
                owner: "menu"
            )
            var job = try await coordinator.submit(request)
            wasAccepted = true
            currentJobID = job.id
            apply(job)
            while !job.status.isTerminal {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(250))
                job = try await coordinator.job(id: job.id)
                apply(job)
                if !job.status.isTerminal {
                    applyDevices(try await coordinator.snapshotDevices())
                    if preparationTargets.allSatisfy({ id in
                        devices.contains { $0.id == id && $0.isAutomationReady }
                    }) {
                        currentActivity = activity
                    }
                }
            }
            applyDevices(try await coordinator.snapshotDevices())
            // Auto-preparation may change readiness during this job. Inventory
            // invalidation runs first; retain the command's actual final readback.
            apply(job)
        } catch is CancellationError {
            setUserError("The menu job was cancelled", title: "Action cancelled")
        } catch {
            setError(error, activity: activity)
        }
        return wasAccepted
    }

    private func apply(_ job: FleetJob) {
        for result in job.results {
            lastOutcomes[result.deviceID] = result
            if var preferences = result.output?.preferences {
                if let previous = devicePreferences[result.deviceID] {
                    switch job.request.command {
                    case .setAppearance, .setAndroidNightMode, .adjustTextSize, .setTextScale:
                        preferences.volumePercent = previous.volumePercent
                        preferences.brightnessPercent = previous.brightnessPercent
                        preferences.volumeDetail = previous.volumeDetail
                        preferences.brightnessDetail = previous.brightnessDetail
                        preferences.canSetVolume = previous.canSetVolume
                        preferences.canSetBrightness = previous.canSetBrightness
                    default:
                        break
                    }
                }
                devicePreferences[result.deviceID] = preferences
            } else if job.request.command == .readPreferences,
                result.status == .failed || result.status == .cancelled
            {
                devicePreferences.removeValue(forKey: result.deviceID)
            }
        }
        if job.status.isTerminal {
            let failures = job.results.filter { $0.status == .failed }
            if !failures.isEmpty {
                let succeeded = job.results.filter { $0.status == .succeeded }.count
                if succeeded > 0 {
                    let rawDetails = failures.compactMap(\.errorMessage).joined(separator: "\n\n")
                    setError(
                        DeviceFleetErrorPresentation(
                            title: "Some devices failed",
                            message:
                                "Completed on \(succeeded) device\(succeeded == 1 ? "" : "s"); \(failures.count) failed.",
                            code: "job_failed",
                            technicalDetails: rawDetails.isEmpty ? nil : rawDetails
                        )
                    )
                } else {
                    setError(
                        rawMessage: failures.first?.errorMessage ?? "The job failed",
                        code: failures.first?.errorCode ?? "job_failed",
                        activity: job.request.command.activityDescription
                    )
                }
            }
        }
    }

    private func setUserError(_ message: String, title: String = "Action unavailable") {
        setError(DeviceFleetErrorPresentation(title: title, message: message))
    }

    private func setError(_ error: Error, activity: String) {
        setError(DeviceFleetErrorPresentation.make(error: error, activity: activity))
    }

    private func setError(rawMessage: String, code: String?, activity: String) {
        setError(
            DeviceFleetErrorPresentation.make(
                rawMessage: rawMessage,
                code: code,
                activity: activity
            )
        )
    }

    private func setError(_ presentation: DeviceFleetErrorPresentation) {
        errorPresentation = presentation
        errorMessage = presentation.message
    }

    private func clearError() {
        errorPresentation = nil
        errorMessage = nil
    }

    private func performModelChange<Result>(
        _ activity: String,
        operation: () async throws -> Result
    ) async -> Result? {
        guard !isWorking else { return nil }
        isWorking = true
        currentActivity = activity
        defer {
            isWorking = false
            currentActivity = nil
        }
        let result: Result
        do {
            result = try await operation()
        } catch {
            // Failed preparation may have changed Core readiness. Refresh only
            // local state, and always keep the original action error.
            if let latest = try? await coordinator.snapshotDevices() {
                applyDevices(latest)
            }
            setError(error, activity: activity)
            return nil
        }
        do {
            applyDevices(try await coordinator.snapshotDevices())
        } catch {
            // The mutation already succeeded. Keep the last inventory and let
            // the caller apply its authoritative result before the next refresh.
        }
        clearError()
        return result
    }

    private func performLeasedModelChange<Result>(
        _ activity: String,
        deviceID: DeviceID,
        operation: () async throws -> Result
    ) async -> Result? {
        await performModelChange(activity) {
            let lease = try await coordinator.acquire(
                deviceID: deviceID,
                owner: "menu",
                ttl: DeviceLeaseManager.defaultTTL
            )
            do {
                let result = try await operation()
                try await coordinator.release(sessionID: lease.id, owner: "menu")
                return result
            } catch {
                try? await coordinator.release(sessionID: lease.id, owner: "menu")
                throw error
            }
        }
    }

    private func upsertDevice(_ device: FleetDevice) {
        var updatedDevices = devices
        if let index = updatedDevices.firstIndex(where: { $0.id == device.id }) {
            updatedDevices[index] = device
        } else {
            updatedDevices.append(device)
        }
        applyDevices(updatedDevices)
    }

    private func applyDevices(_ newDevices: [FleetDevice], reorder: Bool = false) {
        if reorder {
            presentationOrderIDs = newDevices.sorted(by: Self.devicePresentationPrecedes).map(\.id)
        } else {
            let validIDs = Set(newDevices.map(\.id))
            presentationOrderIDs.removeAll { !validIDs.contains($0) }
            let knownIDs = Set(presentationOrderIDs)
            presentationOrderIDs.append(
                contentsOf: newDevices.filter { !knownIDs.contains($0.id) }
                    .sorted(by: Self.devicePresentationPrecedes).map(\.id))
        }
        let previousDevices = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0) })
        devices = newDevices
        var invalidatedPreferenceState = false
        let newIDs = Set(newDevices.map(\.id))
        for (deviceID, previous) in previousDevices {
            guard let updated = newDevices.first(where: { $0.id == deviceID }) else {
                invalidatedPreferenceState =
                    devicePreferences.removeValue(forKey: deviceID) != nil
                    || invalidatedPreferenceState
                continue
            }
            if previous.connections != updated.connections
                || previous.isAutomationReady != updated.isAutomationReady
            {
                invalidatedPreferenceState =
                    devicePreferences.removeValue(forKey: deviceID) != nil
                    || invalidatedPreferenceState
            }
        }
        let stalePreferenceIDs = Set(devicePreferences.keys).subtracting(newIDs)
        for deviceID in stalePreferenceIDs {
            devicePreferences.removeValue(forKey: deviceID)
            invalidatedPreferenceState = true
        }
        if invalidatedPreferenceState {
            preferenceReadRevision &+= 1
        }
        let fleetDevices = newDevices.filter { !removedDeviceIDs.contains($0.id.rawValue) }
        let validIDs = Set(fleetDevices.map(\.id))
        selectedDeviceIDs.formIntersection(validIDs)
        if let selectionAnchorDeviceID, !validIDs.contains(selectionAnchorDeviceID) {
            self.selectionAnchorDeviceID = nil
        }
        if !hasResolvedInitialFocus, let savedCurrentDeviceID {
            if let savedDevice = fleetDevices.first(where: { $0.id == savedCurrentDeviceID }),
                savedDevice.isReachable, savedDevice.isEnrolled
            {
                focusedDeviceID = savedCurrentDeviceID
                hasResolvedInitialFocus = true
                self.savedCurrentDeviceID = nil
                syncPresence()
                return
            }
            self.savedCurrentDeviceID = nil
            if !validIDs.contains(savedCurrentDeviceID) {
                preferences.remove(DeviceFleetKey.currentDeviceID)
            }
        }
        if !hasResolvedInitialFocus {
            if let currentDevice = Self.defaultCurrentDevice(in: fleetDevices) {
                focusedDeviceID = currentDevice.id
                hasResolvedInitialFocus = true
            } else if focusedDeviceID.map({ !validIDs.contains($0) }) ?? true {
                focusedDeviceID = nil
            }
        } else if focusedDeviceID.map({ !validIDs.contains($0) }) ?? true {
            if let focusedDeviceID,
                preferences.string(DeviceFleetKey.currentDeviceID) == focusedDeviceID.rawValue
            {
                preferences.remove(DeviceFleetKey.currentDeviceID)
            }
            let currentDevice =
                fleetDevices.first { selectedDeviceIDs.contains($0.id) }
                ?? Self.defaultCurrentDevice(in: fleetDevices)
            focusedDeviceID = currentDevice?.id
            hasResolvedInitialFocus = currentDevice != nil
        }
        syncPresence()
    }

    private func syncPresence() {
        presence.isConnected = isConnected
    }

    private func startIPC() {
        guard let socketServer, let socketHandler else { return }
        do {
            try socketServer.start(handler: socketHandler)
            agentConnectionError = nil
            agentConnectionPresentation = nil
        } catch {
            let presentation = DeviceFleetErrorPresentation.make(error: error, activity: "Agent connection")
            agentConnectionPresentation = presentation
            agentConnectionError = presentation.title
        }
    }

    private func configureAutomaticRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        statusTask?.cancel()
        statusTask = nil
        guard hasStarted, automaticallyRefreshDevices else { return }
        startPeriodicRefresh()
        startStatusRefresh()
    }

    private func startPeriodicRefresh() {
        guard automaticallyRefreshDevices, let refreshInterval else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: refreshInterval)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                if self.automaticallyRefreshDevices, !self.isWorking {
                    await self.refreshInventory(reorder: false)
                }
            }
        }
    }

    private func startStatusRefresh() {
        guard automaticallyRefreshDevices, let statusRefreshInterval else { return }
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: statusRefreshInterval)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.automaticallyRefreshDevices, !self.isRefreshing else {
                    continue
                }
                do {
                    self.applyDevices(try await self.coordinator.snapshotDevices())
                } catch {
                    // Discovery owns user-facing connection errors. A status
                    // poll keeps the last useful inventory until the next one.
                }
            }
        }
    }

    private static func makeLiveCoordinator(identity: AppIdentity) -> DeviceFleetCoordinator {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let adbURL = adbExecutableURL(environment: environment, homeDirectory: home)
        let sessions = AppiumSessionStore()
        let appium = AppiumClient(sessions: sessions)
        let automationManager = AutomationRuntimeLocator.locate().map {
            AppiumSessionManager(
                runtime: $0, store: sessions, nodeLocator: NodeRuntimeLocator(), usbmux: SystemUsbmuxDeviceList())
        }
        let inventory = DeviceInventoryStore(
            fileURL: identity.supportDirectoryURL.appendingPathComponent("inventory.json")
        )
        let older = OlderApplePhones(developerFiles: .onThisMac(supportDirectory: identity.supportDirectoryURL))
        let discovery = CompositeDeviceDiscovery(sources: [
            AppleDeviceDiscovery(older: older),
            AndroidDeviceDiscovery(adbURL: adbURL),
        ])
        return DeviceFleetCoordinator(
            inventory: inventory,
            discovery: discovery,
            adapters: [
                AppleDeviceAdapter(appium: appium, older: older),
                AndroidDeviceAdapter(appium: appium, adbURL: adbURL),
            ],
            automationManager: automationManager,
            androidWirelessBrowser: DNSSDAndroidWirelessBrowser(),
            androidWirelessConnector: ADBAndroidWirelessConnector(adbURL: adbURL),
            services: DeviceFleetServices(
                stateProbe: CompositeDeviceStateProbe([
                    AppleDeviceStateProbe(appium: appium),
                    older,
                    AndroidDeviceStateProbe(adbURL: adbURL),
                ]),
                appListers: [
                    .apple: AppleInstalledAppLister(older: older),
                    .android: AndroidInstalledAppLister(
                        adbURL: adbURL,
                        cacheURL: identity.supportDirectoryURL.appendingPathComponent("app-names.json")),
                ],
                actionStore: DeviceActionStore(
                    fileURL: identity.supportDirectoryURL.appendingPathComponent("actions.json"))
            )
        )
    }

    private static func adbExecutableURL(
        environment: [String: String],
        homeDirectory: URL
    ) -> URL {
        for key in ["ANDROID_SDK_ROOT", "ANDROID_HOME"] {
            if let root = environment[key], !root.isEmpty {
                return URL(fileURLWithPath: root).appendingPathComponent("platform-tools/adb")
            }
        }
        return homeDirectory.appendingPathComponent("Library/Android/sdk/platform-tools/adb")
    }

    private static func devicePresentationPrecedes(_ lhs: FleetDevice, _ rhs: FleetDevice) -> Bool {
        let leftPriority = devicePresentationPriority(lhs)
        let rightPriority = devicePresentationPriority(rhs)
        if leftPriority != rightPriority { return leftPriority < rightPriority }
        let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        return lhs.id < rhs.id
    }

    private static func defaultCurrentDevice(in devices: [FleetDevice]) -> FleetDevice? {
        devices.sorted { lhs, rhs in
            let leftPriority = defaultCurrentDevicePriority(lhs)
            let rightPriority = defaultCurrentDevicePriority(rhs)
            if leftPriority != rightPriority { return leftPriority < rightPriority }
            let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.id < rhs.id
        }.first
    }

    private static func loadURLHistory(from preferences: Preferences) -> [String] {
        guard
            let encoded = preferences.string(DeviceFleetKey.urlHistory),
            let data = encoded.data(using: .utf8),
            let values = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Array(values.prefix(5))
    }

    private static let deviceIconChoices: [DeviceIconChoice] = {
        let candidates = [
            DeviceIconChoice(title: "iPhone", symbol: "iphone"),
            DeviceIconChoice(title: "iPhone, first generation", symbol: "iphone.gen1"),
            DeviceIconChoice(title: "iPhone, second generation", symbol: "iphone.gen2"),
            DeviceIconChoice(title: "iPhone, third generation", symbol: "iphone.gen3"),
            DeviceIconChoice(title: "Multiple iPhone sizes", symbol: "iphone.sizes"),
            DeviceIconChoice(title: "iPad", symbol: "ipad"),
            DeviceIconChoice(title: "iPad, first generation", symbol: "ipad.gen1"),
            DeviceIconChoice(title: "iPad, second generation", symbol: "ipad.gen2"),
            DeviceIconChoice(title: "iPad, landscape", symbol: "ipad.landscape"),
            DeviceIconChoice(title: "iPad, second generation landscape", symbol: "ipad.gen2.landscape"),
            DeviceIconChoice(title: "Smartphone", symbol: "smartphone"),
            DeviceIconChoice(title: "Generic device", symbol: "rectangle.portrait"),
            DeviceIconChoice(title: "Generic device, filled", symbol: "rectangle.portrait.fill"),
        ]
        let available = candidates.filter { choice in
            guard let symbol = choice.symbol else { return false }
            return NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil
        }
        return [DeviceIconChoice(title: "Automatic", symbol: nil)] + available
    }()

    private static func loadDeviceIconOverrides(from preferences: Preferences) -> [String: String] {
        guard
            let encoded = preferences.string(DeviceFleetKey.deviceIconOverrides),
            let data = encoded.data(using: .utf8),
            let values = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return values
    }

    /// Devices used to be hidden to get them out of the way. They have a place
    /// under Away now, so real ones come back, once. Old network addresses that
    /// only duplicate a phone stay hidden, and removing a device still works.
    private static func bringBackHiddenDevices(in preferences: Preferences) {
        guard preferences.string(DeviceFleetKey.removedDeviceIDsBeforeReturn) == nil else { return }
        let hidden = preferences.string(DeviceFleetKey.removedDeviceIDs) ?? "[]"
        preferences.set(hidden, for: DeviceFleetKey.removedDeviceIDsBeforeReturn)
        let kept = loadRemovedDeviceIDs(from: preferences).filter {
            $0.hasPrefix("android:") && ($0.dropFirst(8).contains(":") || $0.hasPrefix("android:adb-"))
        }
        guard let data = try? JSONEncoder().encode(kept.sorted()),
            let encoded = String(data: data, encoding: .utf8)
        else { return }
        preferences.set(encoded, for: DeviceFleetKey.removedDeviceIDs)
    }

    private static func loadRemovedDeviceIDs(from preferences: Preferences) -> Set<String> {
        guard
            let encoded = preferences.string(DeviceFleetKey.removedDeviceIDs),
            let data = encoded.data(using: .utf8),
            let values = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(values)
    }

    private func persistDeviceIconOverrides() {
        guard
            let data = try? JSONEncoder().encode(deviceIconOverrides),
            let encoded = String(data: data, encoding: .utf8)
        else { return }
        preferences.set(encoded, for: DeviceFleetKey.deviceIconOverrides)
    }

    private func persistRemovedDeviceIDs() {
        guard
            let data = try? JSONEncoder().encode(removedDeviceIDs.sorted()),
            let encoded = String(data: data, encoding: .utf8)
        else { return }
        preferences.set(encoded, for: DeviceFleetKey.removedDeviceIDs)
    }

    private func finishAddDeviceFlow(device: FleetDevice, automationReady: Bool) {
        clearError()
        let message =
            automationReady
            ? "Everything works on \(device.name), including tapping and typing."
            : "You can open apps and links on \(device.name) and take screenshots now."
        activeFlow = .addDone(message)
        scheduleFlowDismissal()
    }

    private func scheduleFlowDismissal() {
        flowDismissTask?.cancel()
        flowDismissTask = Task { [weak self] in
            do {
                try await Task.sleep(for: MenuTheme.Motion.confirmationDwell)
            } catch {
                return
            }
            guard let self else { return }
            self.activeFlow = nil
            self.addSelectedDeviceType = nil
            self.addSelectedDeviceID = nil
            self.flowDismissTask = nil
        }
    }

    private func recordURLInHistory(_ url: String) {
        urlHistory.removeAll { $0 == url }
        urlHistory.insert(url, at: 0)
        urlHistory = Array(urlHistory.prefix(5))
        guard
            let data = try? JSONEncoder().encode(urlHistory),
            let encoded = String(data: data, encoding: .utf8)
        else { return }
        preferences.set(encoded, for: DeviceFleetKey.urlHistory)
    }

    private static func defaultCurrentDevicePriority(_ device: FleetDevice) -> Int {
        guard device.isReachable else { return device.isEnrolled ? 5 : 6 }
        guard device.isEnrolled else { return 4 }
        return switch device.readiness {
        case .ready, .online: 0
        case .reserved: 1
        case .needsAttention: 2
        case .interacting: 3
        case .offline: 5
        }
    }

    private static func devicePresentationPriority(_ device: FleetDevice) -> Int {
        switch device.readiness {
        case .interacting:
            0
        case .reserved:
            1
        case .needsAttention where device.isReachable:
            2
        case .ready where device.isReachable,
            .online where device.isReachable:
            3
        case .needsAttention, .ready, .online, .offline:
            4
        }
    }
}

private extension FleetJobStatus {
    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled: true
        case .queued, .running: false
        }
    }
}

private let previewDate = Date(timeIntervalSince1970: 1_789_120_800)

private let previewAutomationFailure = "The example automation session could not start."

private let previewAndroidConnectionFailure = "The example Android connection timed out."

private let previewAndroidWirelessCandidates = [
    AndroidWirelessCandidate(
        serviceName: "adb-preview-galaxy-a1b2c3",
        displayName: "Android phone",
        serialHint: "preview-galaxy"
    ),
    AndroidWirelessCandidate(
        serviceName: "adb-SAMPLE0004-demo01",
        displayName: "Android phone",
        serialHint: "SAMPLE0004"
    ),
]

private let previewDevices: [FleetDevice] = [
    FleetDevice(
        id: DeviceID(platform: .apple, nativeIdentifier: "preview-iphone-14"),
        nativeIdentifier: "preview-iphone-14",
        name: "iPhone 14 Pro",
        model: "iPhone 14 Pro",
        platform: .apple,
        formFactor: .phone,
        osVersion: "26.0",
        connections: [.wifi],
        readiness: .ready,
        capabilities: Set(DeviceCapability.allCases).subtracting([.shutdown, .adjustBrightness]),
        lastSeen: previewDate,
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: true,
        isEnrolled: true
    ),
    FleetDevice(
        id: DeviceID(platform: .apple, nativeIdentifier: "preview-ipad-mini"),
        nativeIdentifier: "preview-ipad-mini",
        name: "iPad mini",
        model: "iPad mini (6th generation)",
        platform: .apple,
        formFactor: .tablet,
        osVersion: "18.7",
        connections: [.usb],
        readiness: .online,
        statusDetail: "Online; automation is off",
        capabilities: FleetDevice.baselineCapabilities(for: .apple),
        lastSeen: previewDate,
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: false,
        isEnrolled: true
    ),
    FleetDevice(
        id: DeviceID(platform: .android, nativeIdentifier: "192.0.2.16:5555"),
        nativeIdentifier: "192.0.2.16:5555",
        name: "Pixel 8",
        model: "Pixel 8",
        platform: .android,
        formFactor: .phone,
        osVersion: "16",
        connections: [.wifi],
        readiness: .reserved,
        statusDetail: "Reserved by codex/web-test",
        capabilities: Set(DeviceCapability.allCases),
        lastSeen: previewDate,
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: true,
        isEnrolled: true
    ),
    FleetDevice(
        id: DeviceID(platform: .android, nativeIdentifier: "preview-galaxy"),
        nativeIdentifier: "preview-galaxy",
        name: "Galaxy S22",
        model: "SM-S901B",
        platform: .android,
        formFactor: .phone,
        connections: [.usb],
        readiness: .needsAttention,
        statusDetail: "Complete device setup",
        capabilities: FleetDevice.baselineCapabilities(for: .android),
        lastSeen: previewDate,
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: false,
        isEnrolled: false
    ),
    FleetDevice(
        id: DeviceID(platform: .apple, nativeIdentifier: "preview-iphone-xs"),
        nativeIdentifier: "preview-iphone-xs",
        name: "iPhone XS",
        model: "iPhone XS",
        platform: .apple,
        formFactor: .phone,
        osVersion: "18.7",
        connections: [],
        readiness: .offline,
        statusDetail: "Last seen previously",
        capabilities: FleetDevice.baselineCapabilities(for: .apple),
        lastSeen: previewDate,
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: false,
        isEnrolled: true
    ),
    FleetDevice(
        id: DeviceID(platform: .apple, nativeIdentifier: "preview-iphone-se"),
        nativeIdentifier: "preview-iphone-se",
        name: "iPhone SE",
        model: "iPhone SE (3rd generation)",
        platform: .apple,
        formFactor: .phone,
        osVersion: "18.7",
        connections: [.wifi],
        readiness: .ready,
        capabilities: FleetDevice.baselineCapabilities(for: .apple),
        lastSeen: previewDate,
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: true,
        isEnrolled: true
    ),
    FleetDevice(
        id: DeviceID(platform: .apple, nativeIdentifier: "preview-ipad-pro"),
        nativeIdentifier: "preview-ipad-pro",
        name: "iPad Pro",
        model: "iPad Pro 11-inch",
        platform: .apple,
        formFactor: .tablet,
        osVersion: "26.0",
        connections: [.wifi],
        readiness: .ready,
        capabilities: FleetDevice.baselineCapabilities(for: .apple),
        lastSeen: previewDate,
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: true,
        isEnrolled: true
    ),
]

private let previewApps = [
    InstalledApp(identifier: "org.example.review.storagebattery", name: "Storage battery", isOwnBuild: true),
    InstalledApp(identifier: "com.google.android.calculator", name: "Calculator"),
    InstalledApp(identifier: "com.android.chrome", name: "Chrome"),
    InstalledApp(identifier: "com.google.android.apps.maps", name: "Maps"),
]

private func previewFleetDevice(
    _ name: String, platform: DevicePlatform = .apple, formFactor: DeviceFormFactor = .phone, isHere: Bool = true,
    isPaired: Bool = true, isEnrolled: Bool = true, lastConnection: Date? = previewDate,
    liveState: DeviceLiveState? = nil, activeOwner: String? = nil
) -> FleetDevice {
    var device = FleetDevice(
        id: DeviceID(platform: platform, nativeIdentifier: "preview-\(name)"), nativeIdentifier: "preview-\(name)",
        name: name, model: name, platform: platform, formFactor: formFactor, osVersion: "27.3",
        connections: isHere ? [.wifi] : [], capabilities: FleetDevice.baselineCapabilities(for: platform),
        lastSeen: lastConnection, lastConnection: lastConnection, isPaired: isPaired,
        isDeveloperModeEnabled: liveState?.hidesDetailsUntilUnlocked != true, isEnrolled: isEnrolled,
        liveState: liveState, activeOwner: activeOwner)
    device.recomputeReadiness()
    if activeOwner != nil { device.readiness = .interacting }
    return device
}

private let previewOlderPhone = FleetDevice(
    id: DeviceID(rawValue: "apple:preview-5c"), nativeIdentifier: "preview-5c", name: "demophone 5c",
    model: "iPhone 5c", platform: .apple, formFactor: .phone, osVersion: "10.3.3", connections: [.usb],
    capabilities: [.installApp], lastSeen: previewDate, lastConnection: previewDate, isPaired: true,
    isDeveloperModeEnabled: true, isEnrolled: true,
    liveState: DeviceLiveState(
        checkedAt: previewDate, isHere: true, isLocked: false, isDeveloperModeOn: true, batteryLevel: 83))

/// The same mix of devices as in "Fleet audit and suggested changes".
private let previewFleet: [FleetDevice] = [
    previewFleetDevice("demoduo"),
    previewFleetDevice("Google Pixel 3a", platform: .android, activeOwner: "the battery test"),
    previewFleetDevice("Google Pixel 5", platform: .android),
    previewFleetDevice(
        "demophone 14pro", isEnrolled: false,
        liveState: DeviceLiveState(
            checkedAt: previewDate, isHere: true, isLocked: true, hidesDetailsUntilUnlocked: true)),
    previewFleetDevice(
        "demopro", formFactor: .tablet, isHere: false, isEnrolled: false,
        lastConnection: Date(timeIntervalSince1970: 1_792_380_540)),
    previewFleetDevice(
        "demomini", formFactor: .tablet, isHere: false, isPaired: false, isEnrolled: false, lastConnection: nil),
]

private actor PreviewCoordinator: DeviceFleetCoordinating {
    let storedDevices: [FleetDevice]

    init(devices: [FleetDevice]) {
        storedDevices = devices
    }

    func devices() async throws -> [FleetDevice] { storedDevices }
    func snapshotDevices() async throws -> [FleetDevice] { storedDevices }
    func activityUpdates() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func discover() async throws -> [FleetDevice] { storedDevices }
    func browseAndroidWirelessDevices() async throws -> [AndroidWirelessCandidate] {
        previewAndroidWirelessCandidates
    }
    func connectAndroidWirelessDevice(_ candidate: AndroidWirelessCandidate) async throws -> FleetDevice {
        guard let serialHint = candidate.serialHint else {
            throw DeviceFleetError.invalidDevice("Android device identity is unavailable")
        }
        guard
            let device = storedDevices.first(where: {
                $0.id == DeviceID(platform: .android, nativeIdentifier: serialHint)
            })
        else {
            throw DeviceFleetError.invalidDevice("Search again and choose the Android phone once more")
        }
        return device
    }
    func enroll(
        deviceID: DeviceID,
        automationReady: Bool,
        validatedControls: Set<DeviceCapability>
    ) async throws -> FleetDevice {
        guard let device = storedDevices.first(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        return device
    }
    func prepareAutomation(deviceID: DeviceID) async throws -> FleetDevice {
        guard let device = storedDevices.first(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        return device
    }
    func stopAutomation(deviceID: DeviceID) async throws -> FleetDevice {
        guard let device = storedDevices.first(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        return device
    }
    func stopAllAutomation() async {}
    func acquire(deviceID: DeviceID, owner: String, ttl: TimeInterval) async throws -> DeviceLease {
        DeviceLease(
            deviceID: deviceID,
            owner: owner,
            acquiredAt: previewDate,
            expiresAt: previewDate.addingTimeInterval(ttl)
        )
    }
    func release(sessionID: UUID, owner: String) async throws {}
    func setAutomationReady(_ ready: Bool, deviceID: DeviceID) async throws -> FleetDevice {
        guard let device = storedDevices.first(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        return device
    }
    func updateAlias(_ alias: String, deviceID: DeviceID) async throws -> FleetDevice {
        guard var device = storedDevices.first(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        device.customName = alias
        device.name = alias
        return device
    }
    func resetAlias(deviceID: DeviceID) async throws -> FleetDevice {
        guard var device = storedDevices.first(where: { $0.id == deviceID }) else {
            throw DeviceFleetError.invalidDevice("Device not found")
        }
        device.customName = nil
        device.name = device.model
        return device
    }
    func forget(deviceID: DeviceID) async throws {}
    func submit(_ request: FleetJobRequest) async throws -> FleetJob {
        let deviceIDs: [DeviceID] =
            switch request.target {
            case let .devices(deviceIDs): deviceIDs
            case .group: []
            }
        let results = deviceIDs.compactMap { deviceID -> DeviceOperationResult? in
            guard let device = storedDevices.first(where: { $0.id == deviceID }) else { return nil }
            let preferences: DevicePreferences? =
                if request.command == .readPreferences {
                    if device.platform == .android {
                        DevicePreferences(
                            appearance: .dark,
                            textScale: 1,
                            canSetAppearance: true,
                            canSetTextSize: true
                        )
                    } else {
                        DevicePreferences(
                            appearance: .light,
                            textSizeDetail: "Change text size manually on this iPhone.",
                            canSetAppearance: true,
                            textSizeAvailability: .unsupported
                        )
                    }
                } else {
                    nil
                }
            return DeviceOperationResult(
                deviceID: deviceID,
                status: .succeeded,
                output: DeviceCommandOutput(message: "Preview device settings", preferences: preferences),
                finishedAt: previewDate
            )
        }
        return FleetJob(
            request: request,
            status: .completed,
            results: results,
            createdAt: previewDate,
            finishedAt: previewDate
        )
    }
    func job(id: UUID) async throws -> FleetJob { throw DeviceFleetError.jobNotFound(id) }
    func cancelJob(id: UUID) async throws {}
    func cancelAllJobs() async {}
    func shutdown() async {}
}
