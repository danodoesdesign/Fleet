import Foundation

public struct DeviceID: RawRepresentable, Codable, Hashable, Sendable, Comparable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(platform: DevicePlatform, nativeIdentifier: String) {
        self.rawValue = "\(platform.rawValue):\(nativeIdentifier)"
    }

    public var description: String { rawValue }

    public static func < (lhs: DeviceID, rhs: DeviceID) -> Bool {
        lhs.rawValue.localizedStandardCompare(rhs.rawValue) == .orderedAscending
    }
}

public enum DevicePlatform: String, Codable, CaseIterable, Sendable {
    case apple
    case android
}

public enum DeviceFormFactor: String, Codable, CaseIterable, Sendable {
    case phone
    case tablet
    case unknown
}

public enum DeviceConnection: String, Codable, CaseIterable, Sendable {
    case usb
    case wifi
}

public enum DeviceReadiness: String, Codable, CaseIterable, Sendable {
    case ready
    case reserved
    case interacting
    case online
    case needsAttention
    case offline
}

public enum DeviceCapability: String, Codable, CaseIterable, Hashable, Sendable {
    case readPreferences
    case setAppearance
    case setTextSize
    case adjustVolume
    case adjustBrightness
    case setVolume
    case setBrightness
    case openURL
    case installApp
    case launchApp
    case screenshot
    case inspectUI
    case tap
    case typeText
    case scroll
    case lock
    case unlock
    case restart
    case shutdown
}

public struct FleetDevice: Codable, Equatable, Identifiable, Sendable {
    public let id: DeviceID
    public var nativeIdentifier: String
    public var name: String
    public var customName: String?
    /// Latest device-reported name; optional for inventories saved before local naming.
    public var discoveredName: String?
    public var model: String
    public var platform: DevicePlatform
    public var formFactor: DeviceFormFactor
    public var osVersion: String?
    public var sdkLevel: Int?
    public var architectures: Set<String>
    public var connections: Set<DeviceConnection>
    public var readiness: DeviceReadiness
    public var statusDetail: String?
    public var capabilities: Set<DeviceCapability>
    public var lastSeen: Date?
    public var lastConnection: Date?
    public var isPaired: Bool
    public var isDeveloperModeEnabled: Bool
    public var isAutomationReady: Bool
    public var isEnrolled: Bool
    /// Why full control last failed. Optional, like the rest below, so older
    /// inventories and older command-line tools keep working.
    public var automationIssue: AutomationIssue?
    public var liveState: DeviceLiveState?
    /// Who is using or has reserved the device right now. Never saved.
    public var activeOwner: String?

    public init(
        id: DeviceID,
        nativeIdentifier: String,
        name: String,
        customName: String? = nil,
        discoveredName: String? = nil,
        model: String,
        platform: DevicePlatform,
        formFactor: DeviceFormFactor,
        osVersion: String? = nil,
        sdkLevel: Int? = nil,
        architectures: Set<String> = [],
        connections: Set<DeviceConnection> = [],
        readiness: DeviceReadiness = .needsAttention,
        statusDetail: String? = nil,
        capabilities: Set<DeviceCapability> = [],
        lastSeen: Date? = nil,
        lastConnection: Date? = nil,
        isPaired: Bool = false,
        isDeveloperModeEnabled: Bool = false,
        isAutomationReady: Bool = false,
        isEnrolled: Bool = false,
        automationIssue: AutomationIssue? = nil,
        liveState: DeviceLiveState? = nil,
        activeOwner: String? = nil
    ) {
        self.id = id
        self.nativeIdentifier = nativeIdentifier
        self.name = name
        self.customName = customName
        self.discoveredName = discoveredName ?? (customName == nil ? name : nil)
        self.model = model
        self.platform = platform
        self.formFactor = formFactor
        self.osVersion = osVersion
        self.sdkLevel = sdkLevel
        self.architectures = architectures
        self.connections = connections
        self.readiness = readiness
        self.statusDetail = statusDetail
        self.capabilities = capabilities
        self.lastSeen = lastSeen
        self.lastConnection = lastConnection
        self.isPaired = isPaired
        self.isDeveloperModeEnabled = isDeveloperModeEnabled
        self.isAutomationReady = isAutomationReady
        self.isEnrolled = isEnrolled
        self.automationIssue = automationIssue
        self.liveState = liveState
        self.activeOwner = activeOwner
    }

    public var isReachable: Bool { !connections.isEmpty }

    public mutating func recomputeReadiness() {
        if connections.isEmpty {
            readiness = .offline
            statusDetail = lastSeen == nil ? "Not yet connected" : "Last seen previously"
        } else if !isPaired {
            readiness = .needsAttention
            statusDetail = "Pair this device with the Mac"
        } else if platform == .apple, setupStage == .locked {
            readiness = .needsAttention
            statusDetail = "Unlock it to connect"
        } else if !isDeveloperModeEnabled {
            readiness = .needsAttention
            statusDetail = "Enable Developer Mode"
        } else if !isEnrolled {
            readiness = .needsAttention
            statusDetail = "Complete device setup"
        } else if !isAutomationReady {
            // Opening apps, links, and screenshots still works without full
            // control, so a failure there doesn't take the device away.
            readiness = .online
            statusDetail =
                automationIssue.map { "Connected; full control isn’t working: \($0.summary)" }
                ?? "Connected; automation is off"
        } else {
            readiness = .ready
            statusDetail = nil
        }
    }

    public static func baselineCapabilities(for platform: DevicePlatform) -> Set<DeviceCapability> {
        switch platform {
        case .apple:
            return [
                .openURL, .installApp, .launchApp, .screenshot, .inspectUI, .tap, .typeText, .scroll, .readPreferences,
                .setAppearance, .adjustVolume,
            ]
        case .android:
            return [
                .openURL, .installApp, .launchApp, .screenshot, .inspectUI, .tap, .typeText, .scroll, .readPreferences,
                .setAppearance, .setTextSize, .adjustVolume, .adjustBrightness, .setVolume, .setBrightness,
            ]
        }
    }
}

public struct ScreenPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public enum ScrollDirection: String, Codable, CaseIterable, Sendable {
    case up
    case down
    case left
    case right
}

public struct AppArtifact: Codable, Equatable, Sendable {
    public var platform: DevicePlatform
    public var path: String
    public var applicationIdentifier: String

    public init(platform: DevicePlatform, path: String, applicationIdentifier: String) {
        self.platform = platform
        self.path = path
        self.applicationIdentifier = applicationIdentifier
    }
}

public enum DeviceCommand: Codable, Equatable, Sendable {
    case readPreferences
    case setAppearance(DeviceAppearance)
    case setAndroidNightMode(AndroidNightMode)
    case adjustTextSize(TextSizeAdjustment)
    case setTextScale(Double)
    case adjustVolume(DeviceLevelAdjustment)
    case adjustBrightness(DeviceLevelAdjustment)
    case setVolume(percent: Double)
    case setBrightness(percent: Double)
    case openURL(String)
    case installApp(AppArtifact)
    case launchApp(applicationIdentifier: String)
    case screenshot(destinationPath: String)
    case inspectUI
    case tap(ScreenPoint)
    case typeText(String)
    case scroll(direction: ScrollDirection, distance: Double)
    case lock
    case unlock
    case restart
    case shutdown

    public var capability: DeviceCapability {
        switch self {
        case .readPreferences: .readPreferences
        case .setAppearance, .setAndroidNightMode: .setAppearance
        case .adjustTextSize, .setTextScale: .setTextSize
        case .adjustVolume: .adjustVolume
        case .adjustBrightness: .adjustBrightness
        case .setVolume: .setVolume
        case .setBrightness: .setBrightness
        case .openURL: .openURL
        case .installApp: .installApp
        case .launchApp: .launchApp
        case .screenshot: .screenshot
        case .inspectUI: .inspectUI
        case .tap: .tap
        case .typeText: .typeText
        case .scroll: .scroll
        case .lock: .lock
        case .unlock: .unlock
        case .restart: .restart
        case .shutdown: .shutdown
        }
    }

    public var activityDescription: String {
        switch self {
        case .readPreferences: "Reading display settings"
        case .setAppearance, .setAndroidNightMode: "Changing appearance"
        case .adjustTextSize, .setTextScale: "Changing text size"
        case .adjustVolume, .setVolume: "Changing volume"
        case .adjustBrightness, .setBrightness: "Changing brightness"
        case .openURL: "Opening URL"
        case .installApp: "Installing app"
        case .launchApp: "Launching app"
        case .screenshot: "Taking screenshot"
        case .inspectUI: "Inspecting interface"
        case .tap: "Tapping"
        case .typeText: "Typing"
        case .scroll: "Scrolling"
        case .lock: "Locking"
        case .unlock: "Unlocking"
        case .restart: "Restarting"
        case .shutdown: "Shutting down"
        }
    }

    public func requiresAutomation(on platform: DevicePlatform) -> Bool {
        switch self {
        case .inspectUI, .tap, .typeText, .scroll:
            true
        case .lock, .unlock, .readPreferences, .setAppearance, .adjustVolume:
            platform == .apple
        case .adjustTextSize, .setTextScale, .setAndroidNightMode, .adjustBrightness, .setVolume, .setBrightness:
            false
        case .openURL, .installApp, .launchApp, .screenshot, .restart, .shutdown:
            false
        }
    }
}

public struct DeviceCommandOutput: Codable, Equatable, Sendable {
    public var message: String
    public var evidencePath: String?
    public var payload: String?
    public var preferences: DevicePreferences?

    public init(message: String, evidencePath: String? = nil, payload: String? = nil) {
        self.init(message: message, evidencePath: evidencePath, payload: payload, preferences: nil)
    }

    public init(
        message: String, evidencePath: String? = nil, payload: String? = nil, preferences: DevicePreferences?
    ) {
        self.message = message
        self.evidencePath = evidencePath
        self.payload = payload
        self.preferences = preferences
    }
}

public enum DeviceFleetError: Error, Codable, Equatable, LocalizedError, Sendable {
    case commandFailed(executable: String, exitCode: Int32, message: String)
    case invalidDiscoveryData(String)
    case invalidDevice(String)
    case unsupportedCapability(DeviceCapability, device: DeviceID)
    case invalidURL(String)
    case invalidArtifact(String)
    case leaseConflict(device: DeviceID, owner: String)
    case leaseNotFound(String)
    case leaseOwnerMismatch
    case jobNotFound(UUID)
    case appiumSessionUnavailable(DeviceID)
    case transport(String)
    /// Something is wrong on this Mac, not on the device.
    case macFault(MacFault, detail: String?)
    /// Only the person holding the device can do the next thing.
    case deviceNeeds(DeviceNeed, device: String, detail: String?)
    /// This version of iOS can't do it, whatever anyone fixes.
    case tooOld(String)
    case cancelled

    public var code: String {
        switch self {
        case .commandFailed: "command_failed"
        case .invalidDiscoveryData: "invalid_discovery_data"
        case .invalidDevice: "invalid_device"
        case .unsupportedCapability: "unsupported_capability"
        case .invalidURL: "invalid_url"
        case .invalidArtifact: "invalid_artifact"
        case .leaseConflict: "lease_conflict"
        case .leaseNotFound: "lease_not_found"
        case .leaseOwnerMismatch: "lease_owner_mismatch"
        case .jobNotFound: "job_not_found"
        case .appiumSessionUnavailable: "automation_unavailable"
        case .transport: "transport_error"
        case let .macFault(fault, _): fault.rawValue
        case let .deviceNeeds(need, _, _): need.rawValue
        case .tooOld: "too_old"
        case .cancelled: "cancelled"
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .commandFailed(executable, exitCode, message):
            "\(executable) failed (\(exitCode)): \(message)"
        case let .invalidDiscoveryData(message), let .invalidDevice(message), let .invalidURL(message),
            let .invalidArtifact(message), let .transport(message), let .tooOld(message):
            message
        case let .unsupportedCapability(capability, device):
            "\(device.rawValue) does not support \(capability.rawValue)"
        case let .leaseConflict(device, owner):
            "\(device.rawValue) is reserved by \(owner)"
        case let .leaseNotFound(session):
            "Lease \(session) was not found or has expired"
        case .leaseOwnerMismatch:
            "The lease belongs to another owner"
        case let .jobNotFound(id):
            "Job \(id.uuidString) was not found"
        case let .appiumSessionUnavailable(device):
            "No Appium session is registered for \(device.rawValue)"
        case let .macFault(fault, detail):
            Self.joined(fault.summary, detail)
        case let .deviceNeeds(need, device, detail):
            Self.joined(need.summary(deviceName: device), detail)
        case .cancelled:
            "The operation was cancelled"
        }
    }

    private static func joined(_ summary: String, _ detail: String?) -> String {
        guard let detail, !detail.isEmpty else { return summary }
        return "\(summary) The error was: \(detail)"
    }
}
