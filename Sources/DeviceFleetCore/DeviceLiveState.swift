import Foundation

/// A question sitting on a device's screen that only a person can answer.
public struct DevicePrompt: Codable, Equatable, Sendable {
    public var message: String
    /// False when Fleet can't see the screen and is going by how long a job has taken.
    public var isConfirmed: Bool

    public init(message: String, isConfirmed: Bool) {
        self.message = message
        self.isConfirmed = isConfirmed
    }
}

/// What a device last said about itself. Every field is optional because a
/// locked device answers some questions and not others.
public struct DeviceLiveState: Codable, Equatable, Sendable {
    public var checkedAt: Date
    /// Whether it answered at all, by any route.
    public var isHere: Bool
    public var isLocked: Bool?
    /// Locked for so long that it won't share its details until it's unlocked.
    public var hidesDetailsUntilUnlocked: Bool
    public var isDeveloperModeOn: Bool?
    public var batteryLevel: Int?
    public var prompt: DevicePrompt?

    public init(
        checkedAt: Date = Date(),
        isHere: Bool,
        isLocked: Bool? = nil,
        hidesDetailsUntilUnlocked: Bool = false,
        isDeveloperModeOn: Bool? = nil,
        batteryLevel: Int? = nil,
        prompt: DevicePrompt? = nil
    ) {
        self.checkedAt = checkedAt
        self.isHere = isHere
        self.isLocked = isLocked
        self.hidesDetailsUntilUnlocked = hidesDetailsUntilUnlocked
        self.isDeveloperModeOn = isDeveloperModeOn
        self.batteryLevel = batteryLevel
        self.prompt = prompt
    }
}

/// Asks one device about itself. Reads only: it never starts automation, opens
/// an app, or changes a setting. `nil` means the question couldn't be asked.
public protocol DeviceStateProbing: Sendable {
    func probe(_ device: FleetDevice) async -> DeviceLiveState?
}

public struct AppleDeviceStateProbe: DeviceStateProbing {
    public let runner: any CommandRunning
    public let xcrunURL: URL
    public let temporaryDirectory: URL
    /// Battery level and on-screen alerts come from full control, when it's on.
    public let appium: AppiumClient?

    public init(
        runner: any CommandRunning = ProcessCommandRunner(),
        xcrunURL: URL = URL(fileURLWithPath: "/usr/bin/xcrun"),
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        appium: AppiumClient? = nil
    ) {
        self.runner = runner
        self.xcrunURL = xcrunURL
        self.temporaryDirectory = temporaryDirectory
        self.appium = appium
    }

    public func probe(_ device: FleetDevice) async -> DeviceLiveState? {
        guard device.platform == .apple, !device.isOlderApple else { return nil }
        let outputURL = temporaryDirectory.appendingPathComponent("device-fleet-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: outputURL) }
        let invocation = CommandInvocation(
            executableURL: xcrunURL,
            arguments: [
                "devicectl", "device", "info", "lockState", "--device", device.nativeIdentifier,
                "--timeout", "8", "--json-output", outputURL.path,
            ]
        )
        // A refusal is an answer too, so the exit code doesn't matter here.
        guard (try? await runner.run(invocation)) != nil,
            let data = try? Data(contentsOf: outputURL),
            var state = Self.parse(data)
        else { return nil }
        if state.isHere, device.isAutomationReady, let appium {
            state.batteryLevel = await appium.batteryLevel(on: device)
            if let text = await appium.alertText(on: device) {
                state.prompt = DevicePrompt(message: text, isConfirmed: true)
            }
        }
        return state
    }

    static func parse(_ data: Data, at date: Date = Date()) -> DeviceLiveState? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let result = root["result"] as? [String: Any], let locked = result["passcodeRequired"] as? Bool {
            return DeviceLiveState(checkedAt: date, isHere: true, isLocked: locked)
        }
        guard let error = root["error"] as? [String: Any] else { return nil }
        let codes = errorCodes(in: error)
        // RemotePairing 1016: "The device has not been unlocked recently".
        if codes.contains(1016) || codes.contains(10003) {
            return DeviceLiveState(
                checkedAt: date, isHere: true, isLocked: true, hidesDetailsUntilUnlocked: true)
        }
        // CoreDevice 4016: nothing answered on any route. 1000: this Mac doesn't know it.
        if codes.contains(4016) || codes.contains(1000) {
            return DeviceLiveState(checkedAt: date, isHere: false)
        }
        return nil
    }

    private static func errorCodes(in error: [String: Any]) -> Set<Int> {
        var codes = Set<Int>()
        if let code = error["code"] as? Int { codes.insert(code) }
        if let userInfo = error["userInfo"] as? [String: Any],
            let wrapper = userInfo["NSUnderlyingError"] as? [String: Any],
            let nested = wrapper["error"] as? [String: Any]
        {
            codes.formUnion(errorCodes(in: nested))
        }
        return codes
    }
}

public struct AndroidDeviceStateProbe: DeviceStateProbing {
    public let runner: any CommandRunning
    public let adbURL: URL

    public init(runner: any CommandRunning = ProcessCommandRunner(), adbURL: URL) {
        self.runner = runner
        self.adbURL = adbURL
    }

    static let script = "dumpsys battery; dumpsys trust; dumpsys window | grep mCurrentFocus"

    public func probe(_ device: FleetDevice) async -> DeviceLiveState? {
        guard device.platform == .android, device.isReachable else { return nil }
        let invocation = CommandInvocation(
            executableURL: adbURL, arguments: ["-s", device.nativeIdentifier, "shell", Self.script])
        guard let result = try? await runner.run(invocation), !result.standardOutput.isEmpty else { return nil }
        return Self.parse(result.standardOutputString)
    }

    static func parse(_ output: String, at date: Date = Date()) -> DeviceLiveState {
        var state = DeviceLiveState(checkedAt: date, isHere: true, isDeveloperModeOn: true)
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("level:"), let level = Int(line.dropFirst(6).trimmingCharacters(in: .whitespaces)) {
                state.batteryLevel = level
            } else if line.contains("(current)"), let range = line.range(of: "deviceLocked=") {
                state.isLocked = line[range.upperBound...].hasPrefix("1")
            } else if line.contains("mCurrentFocus="), let message = promptMessage(focus: line.lowercased()) {
                state.prompt = DevicePrompt(message: message, isConfirmed: true)
            }
        }
        return state
    }

    private static func promptMessage(focus: String) -> String? {
        if focus.contains("packageinstaller") { return "It’s asking whether to install an app" }
        if focus.contains("com.android.vending"), focus.contains("protect") || focus.contains("verif") {
            return "Play Protect is asking about an app"
        }
        if focus.contains("permissioncontroller") || focus.contains("grantpermissions") {
            return "An app is asking for permission"
        }
        if focus.contains("usbdebugging") { return "It’s asking whether to allow debugging from this Mac" }
        return nil
    }
}

public struct CompositeDeviceStateProbe: DeviceStateProbing {
    public let probes: [any DeviceStateProbing]

    public init(_ probes: [any DeviceStateProbing]) { self.probes = probes }

    public func probe(_ device: FleetDevice) async -> DeviceLiveState? {
        for probe in probes {
            if let state = await probe.probe(device) { return state }
        }
        return nil
    }
}

public extension AppiumClient {
    private func sessionURL(for deviceID: DeviceID) async -> URL? {
        guard let session = await sessions.session(for: deviceID) else { return nil }
        return session.serverURL.appendingPathComponent("session").appendingPathComponent(session.id)
    }

    /// `nil` when full control is off or the device doesn't say.
    func batteryLevel(on device: FleetDevice) async -> Int? {
        guard device.platform == .apple, let root = await sessionURL(for: device.id),
            let value = try? await requestValue(
                method: "POST", url: root.appendingPathComponent("execute/sync"),
                body: ["script": "mobile: batteryInfo", "args": [Any]()]) as? [String: Any],
            let level = (value["level"] as? NSNumber)?.doubleValue, level >= 0
        else { return nil }
        return Int((level * 100).rounded())
    }

    func alertText(on device: FleetDevice) async -> String? {
        guard let root = await sessionURL(for: device.id),
            let text = try? await requestValue(
                method: "GET", url: root.appendingPathComponent("alert/text"), body: nil) as? String
        else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(200))
    }
}

extension FleetDevice {
    mutating func apply(_ answer: DeviceLiveState) {
        var state = answer
        state.isDeveloperModeOn = answer.isDeveloperModeOn ?? liveState?.isDeveloperModeOn
        // A level read while full control was on is still about right for a while.
        if state.batteryLevel == nil, let old = liveState, old.batteryLevel != nil, state.isHere,
            answer.checkedAt.timeIntervalSince(old.checkedAt) < 120
        {
            state.batteryLevel = old.batteryLevel
        }
        liveState = state
        if state.isHere {
            lastSeen = answer.checkedAt
            // It answered, so it's here, whatever the last list said.
            if platform == .apple, connections.isEmpty { connections = [.wifi] }
        } else if platform == .apple {
            // Nothing answered on any route, so an earlier connection is out of date.
            connections = []
        }
        // Whatever full control was waiting for has just been done.
        if state.isLocked == false, automationIssue?.deviceNeed == .unlock { automationIssue = nil }
        recomputeReadiness()
    }
}
