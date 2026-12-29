import Foundation

public protocol DeviceDiscovering: Sendable {
    func discover() async throws -> [FleetDevice]
    /// Looks for one platform only, so watching an iPhone never disturbs an
    /// Android phone. `nil` means this source can't narrow its search.
    func discover(only platform: DevicePlatform) async throws -> [FleetDevice]?
}

public extension DeviceDiscovering {
    func discover(only platform: DevicePlatform) async throws -> [FleetDevice]? { nil }
}

public struct AppleDeviceDiscovery: DeviceDiscovering {
    public let runner: any CommandRunning
    public let xcrunURL: URL
    public let temporaryDirectory: URL
    /// Finds the ones too old for devicectl.
    public let older: OlderApplePhones?

    public init(
        runner: any CommandRunning = ProcessCommandRunner(),
        xcrunURL: URL = URL(fileURLWithPath: "/usr/bin/xcrun"),
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        older: OlderApplePhones? = nil
    ) {
        self.older = older
        self.runner = runner
        self.xcrunURL = xcrunURL
        self.temporaryDirectory = temporaryDirectory
    }

    public func discover() async throws -> [FleetDevice] {
        let outputURL = temporaryDirectory.appendingPathComponent("device-fleet-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: outputURL) }

        let invocation = CommandInvocation(
            executableURL: xcrunURL,
            arguments: ["devicectl", "list", "devices", "--timeout", "5", "--json-output", outputURL.path]
        )
        _ = try (await runner.run(invocation)).requireSuccess(for: invocation)
        let data: Data
        do {
            data = try Data(contentsOf: outputURL)
        } catch {
            throw DeviceFleetError.invalidDiscoveryData(
                "devicectl did not produce readable JSON: \(error.localizedDescription)")
        }
        let current = try Self.parse(data, observedAt: Date())
        guard let older else { return current }
        return current + (await older.discover(leavingOut: Set(current.map(\.nativeIdentifier))))
    }

    public func discover(only platform: DevicePlatform) async throws -> [FleetDevice]? {
        platform == .apple ? try await discover() : []
    }

    public static func parse(_ data: Data, observedAt: Date = Date()) throws -> [FleetDevice] {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw DeviceFleetError.invalidDiscoveryData("Invalid devicectl JSON: \(error.localizedDescription)")
        }
        guard
            let dictionary = root as? [String: Any],
            let result = dictionary["result"] as? [String: Any],
            let entries = result["devices"] as? [[String: Any]]
        else {
            throw DeviceFleetError.invalidDiscoveryData("devicectl JSON is missing result.devices")
        }

        return entries.compactMap { entry in
            guard
                let hardware = entry["hardwareProperties"] as? [String: Any],
                // A device that hasn't been unlocked for a while leaves out most
                // of its details, this one included. Simulators always say so.
                hardware["reality"] as? String ?? "physical" == "physical",
                let deviceType = hardware["deviceType"] as? String,
                deviceType == "iPhone" || deviceType == "iPad",
                let udid = hardware["udid"] as? String,
                !udid.isEmpty
            else { return nil }

            let properties = entry["deviceProperties"] as? [String: Any] ?? [:]
            let connection = entry["connectionProperties"] as? [String: Any] ?? [:]
            guard connection["transportType"] as? String != "sameMachine" else { return nil }
            // Some devices only give their name as "iPhone". Its model says more.
            let name =
                (properties["name"] as? String).flatMap { $0 == deviceType ? nil : $0.nonEmpty }
                ?? (hardware["marketingName"] as? String)?.nonEmpty
                ?? deviceType
            let model =
                (hardware["marketingName"] as? String)?.nonEmpty
                ?? (hardware["productType"] as? String)?.nonEmpty
                ?? deviceType
            let transport = connection["transportType"] as? String
            let connections: Set<DeviceConnection>
            switch transport {
            case "localNetwork", "network": connections = [.wifi]
            case "wired", "usb": connections = [.usb]
            default: connections = []
            }
            let paired = connection["pairingState"] as? String == "paired"
            let developerMode = (properties["developerModeStatus"] as? String).map { $0 == "enabled" }
            let lastConnection = (connection["lastConnectionDate"] as? String).flatMap(Self.date)
            let architectures = Set(
                (hardware["supportedCPUTypes"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            )

            var device = FleetDevice(
                id: DeviceID(platform: .apple, nativeIdentifier: udid),
                nativeIdentifier: udid,
                name: name,
                model: model,
                platform: .apple,
                formFactor: deviceType == "iPad" ? .tablet : .phone,
                osVersion: properties["osVersionNumber"] as? String,
                architectures: architectures,
                connections: connections,
                capabilities: FleetDevice.baselineCapabilities(for: .apple),
                lastSeen: connections.isEmpty ? nil : observedAt,
                lastConnection: lastConnection,
                isPaired: paired,
                isDeveloperModeEnabled: developerMode ?? false,
                isAutomationReady: false,
                isEnrolled: false,
                liveState: DeviceLiveState(
                    checkedAt: observedAt, isHere: !connections.isEmpty, isDeveloperModeOn: developerMode)
            )
            device.recomputeReadiness()
            return device
        }
        .sorted { lhs, rhs in lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
    }

    /// devicectl writes fractions of a second, which the plain format refuses.
    private static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }
}

enum AndroidDeviceIdentity {
    static func serial(inADBServiceName value: String) -> String? {
        guard let marker = value.range(of: "._adb-tls-connect._tcp", options: .caseInsensitive) else {
            return nil
        }
        return serial(inServicePrefix: value[..<marker.lowerBound])
    }

    static func serial(inTruncatedADBServiceName value: String) -> String? {
        guard !value.contains(where: \.isWhitespace), !value.contains("."), value.lowercased().hasPrefix("adb-")
        else { return nil }
        guard let serial = serial(inServicePrefix: value[...]) else { return nil }
        guard let separator = value.lastIndex(of: "-") else { return nil }
        let instance = value[value.index(after: separator)...]
        guard instance.count == 6, instance.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return nil
        }
        return serial
    }

    static func truncatedRecordIdentifier(inADBServiceName value: String) -> String? {
        guard let marker = value.range(of: "._adb-tls-connect._tcp", options: .caseInsensitive) else {
            return nil
        }
        var service = String(value[..<marker.lowerBound])
        if service.hasSuffix(")"), let opening = service.lastIndex(of: "(") {
            let number = service[service.index(after: opening)..<service.index(before: service.endIndex)]
            let preceding = service.index(before: opening)
            if service[preceding].isWhitespace, !number.isEmpty, number.allSatisfy(\.isNumber) {
                service.removeSubrange(preceding...)
            }
        }
        return service.nonEmpty
    }

    private static func serial(inServicePrefix service: Substring) -> String? {
        guard service.lowercased().hasPrefix("adb-") else { return nil }
        let identity = service.dropFirst(4)
        guard let separator = identity.lastIndex(of: "-") else { return nil }
        let serial = identity[..<separator]
        let instance = identity[identity.index(after: separator)...]
        guard !serial.isEmpty, !instance.isEmpty, !serial.contains(where: \.isWhitespace) else { return nil }
        return String(serial)
    }
}

public struct AndroidDeviceDiscovery: DeviceDiscovering {
    public let runner: any CommandRunning
    public let adbURL: URL

    public init(runner: any CommandRunning = ProcessCommandRunner(), adbURL: URL) {
        self.runner = runner
        self.adbURL = adbURL
    }

    public func discover(only platform: DevicePlatform) async throws -> [FleetDevice]? {
        platform == .android ? try await discover() : []
    }

    public func discover() async throws -> [FleetDevice] {
        let invocation = CommandInvocation(executableURL: adbURL, arguments: ["devices", "-l"])
        let result = try (await runner.run(invocation)).requireSuccess(for: invocation)
        var devices = Self.parse(result.standardOutputString, observedAt: Date())
        for index in devices.indices where devices[index].isReachable {
            do {
                let propertiesInvocation = CommandInvocation(
                    executableURL: adbURL,
                    arguments: ["-s", devices[index].nativeIdentifier, "shell", "getprop"]
                )
                let propertiesResult = try (await runner.run(propertiesInvocation)).requireSuccess(
                    for: propertiesInvocation)
                let properties = Self.parseProperties(propertiesResult.standardOutputString)
                var stableIdentifier =
                    properties["ro.serialno"]?.nonEmpty
                    ?? properties["ro.boot.serialno"]?.nonEmpty
                if stableIdentifier == nil {
                    let identityInvocation = CommandInvocation(
                        executableURL: adbURL,
                        arguments: [
                            "-s", devices[index].nativeIdentifier, "shell", "settings", "get",
                            "secure", "android_id",
                        ]
                    )
                    let identityResult = try (await runner.run(identityInvocation)).requireSuccess(
                        for: identityInvocation)
                    let candidate = identityResult.standardOutputString.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    if !candidate.isEmpty, candidate.lowercased() != "null" {
                        stableIdentifier = candidate
                    }
                }
                devices[index].osVersion =
                    properties["ro.build.version.release"] ?? devices[index].osVersion
                devices[index].sdkLevel = properties["ro.build.version.sdk"].flatMap(Int.init)
                if let abi =
                    properties["ro.product.cpu.abilist"] ?? properties["ro.product.cpu.abi"]
                {
                    devices[index].architectures = Set(abi.split(separator: ",").map(String.init))
                }
                if properties["ro.build.characteristics"]?.contains("tablet") == true {
                    devices[index].formFactor = .tablet
                }
                let manufacturer = properties["ro.product.manufacturer"]
                let model = properties["ro.product.model"]
                if let model, !model.isEmpty {
                    devices[index].model = [manufacturer, model].compactMap { $0 }.joined(
                        separator: " ")
                    devices[index].name = devices[index].model
                }
                if let stableIdentifier {
                    devices[index] = devices[index].withStableAndroidIdentifier(stableIdentifier)
                } else {
                    devices[index].isEnrolled = false
                    devices[index].isAutomationReady = false
                    devices[index].readiness = .needsAttention
                    devices[index].statusDetail = "A stable Android device identity could not be read"
                }
            } catch {
                devices[index].isEnrolled = false
                devices[index].isAutomationReady = false
                devices[index].readiness = .needsAttention
                devices[index].statusDetail =
                    "Android device details could not be read: \(error.localizedDescription)"
            }
        }
        return Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: Self.mergeAndroidSightings)
            .values
            .sorted { lhs, rhs in
                lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    public static func parse(_ output: String, observedAt: Date = Date()) -> [FleetDevice] {
        output.split(whereSeparator: \.isNewline).dropFirst().compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return nil }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            let knownStates = Set([
                "bootloader", "device", "host", "no", "offline", "recovery", "sideload", "unauthorized",
            ])
            guard
                let stateIndex = parts.indices.dropFirst().first(where: {
                    knownStates.contains(parts[$0].lowercased())
                })
            else { return nil }
            let nativeID = parts[..<stateIndex].joined(separator: " ")
            let state = parts[stateIndex].lowercased()
            guard !nativeID.isEmpty else { return nil }
            guard state != "no" else { return nil }
            let properties = Dictionary(
                uniqueKeysWithValues: parts.dropFirst(stateIndex + 1).compactMap { field -> (String, String)? in
                    guard let colon = field.firstIndex(of: ":") else { return nil }
                    return (String(field[..<colon]), String(field[field.index(after: colon)...]))
                })
            let rawModel = properties["model"] ?? properties["device"] ?? "Android device"
            let model = rawModel.replacingOccurrences(of: "_", with: " ")
            let isAvailable = state == "device"
            let isPaired = state != "unauthorized"
            let isWireless = nativeID.contains(":") || nativeID.contains("._adb-tls-connect._tcp")
            let connection: DeviceConnection = isWireless ? .wifi : .usb
            let characteristics = properties["device"]?.lowercased() ?? ""
            let formFactor: DeviceFormFactor = characteristics.contains("tablet") ? .tablet : .phone
            let stableID =
                AndroidDeviceIdentity.serial(inADBServiceName: nativeID)
                .map { DeviceID(platform: .android, nativeIdentifier: $0) }
                ?? DeviceID(platform: .android, nativeIdentifier: nativeID)

            var device = FleetDevice(
                id: stableID,
                nativeIdentifier: nativeID,
                name: model,
                model: model,
                platform: .android,
                formFactor: formFactor,
                connections: isAvailable ? [connection] : [],
                capabilities: FleetDevice.baselineCapabilities(for: .android),
                lastSeen: isAvailable ? observedAt : nil,
                isPaired: isPaired,
                isDeveloperModeEnabled: isAvailable,
                isAutomationReady: false,
                isEnrolled: false
            )
            device.recomputeReadiness()
            if state == "unauthorized" {
                device.readiness = .needsAttention
                device.statusDetail = "Authorise USB debugging on the device"
            } else if state != "device" {
                device.statusDetail = "ADB reports \(state)"
            }
            return device
        }
        .sorted { lhs, rhs in lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
    }

    public static func parseProperties(_ output: String) -> [String: String] {
        Dictionary(
            uniqueKeysWithValues: output.split(whereSeparator: \.isNewline).compactMap { line in
                let value = String(line)
                guard
                    value.hasPrefix("["),
                    let separator = value.range(of: "]: ["),
                    value.hasSuffix("]")
                else { return nil }
                let key = String(value[value.index(after: value.startIndex)..<separator.lowerBound])
                let contentStart = separator.upperBound
                let contentEnd = value.index(before: value.endIndex)
                return (key, String(value[contentStart..<contentEnd]))
            })
    }

    private static func mergeAndroidSightings(
        _ first: FleetDevice, _ second: FleetDevice
    )
        -> FleetDevice
    {
        var merged = first
        merged.connections.formUnion(second.connections)
        merged.capabilities.formUnion(second.capabilities)
        merged.lastSeen = [first.lastSeen, second.lastSeen].compactMap { $0 }.max()
        merged.lastConnection = [first.lastConnection, second.lastConnection].compactMap { $0 }.max()
        if second.connections.contains(.wifi) || !first.isReachable {
            merged.nativeIdentifier = second.nativeIdentifier
        }
        merged.recomputeReadiness()
        return merged
    }
}

private extension FleetDevice {
    func withStableAndroidIdentifier(_ stableIdentifier: String) -> FleetDevice {
        FleetDevice(
            id: DeviceID(platform: .android, nativeIdentifier: stableIdentifier),
            nativeIdentifier: nativeIdentifier,
            name: name,
            customName: customName,
            model: model,
            platform: platform,
            formFactor: formFactor,
            osVersion: osVersion,
            sdkLevel: sdkLevel,
            architectures: architectures,
            connections: connections,
            readiness: readiness,
            statusDetail: statusDetail,
            capabilities: capabilities,
            lastSeen: lastSeen,
            lastConnection: lastConnection,
            isPaired: isPaired,
            isDeveloperModeEnabled: isDeveloperModeEnabled,
            isAutomationReady: isAutomationReady,
            isEnrolled: isEnrolled,
            automationIssue: automationIssue,
            liveState: liveState,
            activeOwner: activeOwner
        )
    }
}

public struct CompositeDeviceDiscovery: DeviceDiscovering {
    public let sources: [any DeviceDiscovering]

    public init(sources: [any DeviceDiscovering]) {
        self.sources = sources
    }

    public func discover() async throws -> [FleetDevice] {
        var discovered: [FleetDevice] = []
        var firstError: (any Error)?
        var successfulSourceCount = 0
        for source in sources {
            do {
                discovered.append(contentsOf: try await source.discover())
                successfulSourceCount += 1
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        guard successfulSourceCount > 0 else {
            throw firstError ?? DeviceFleetError.invalidDiscoveryData("No discovery sources are configured")
        }
        return Dictionary(discovered.map { ($0.id, $0) }, uniquingKeysWith: Self.merge)
            .values
            .sorted { lhs, rhs in lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
    }

    public func discover(only platform: DevicePlatform) async throws -> [FleetDevice]? {
        var found: [FleetDevice] = []
        for source in sources {
            guard let devices = try await source.discover(only: platform) else { return nil }
            found += devices
        }
        return found
    }

    private static func merge(_ lhs: FleetDevice, _ rhs: FleetDevice) -> FleetDevice {
        var merged = rhs
        merged.connections.formUnion(lhs.connections)
        merged.lastSeen = [lhs.lastSeen, rhs.lastSeen].compactMap { $0 }.max()
        merged.capabilities.formUnion(lhs.capabilities)
        merged.recomputeReadiness()
        return merged
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
