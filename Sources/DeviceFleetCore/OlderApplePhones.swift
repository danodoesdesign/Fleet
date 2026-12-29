import Foundation

/// iPhones and iPads from before iOS 17. Apple's current tools don't know them,
/// so Fleet reaches them with libimobiledevice, over Wi-Fi where it can. Only
/// the first trust needs a cable.
public extension FleetDevice {
    private var majorVersion: Int? { osVersion?.split(separator: ".").first.flatMap { Int($0) } }

    var isOlderApple: Bool { platform == .apple && majorVersion.map { $0 < 17 } ?? false }

    /// "iOS 10.3": the version Apple names its developer files after.
    var shortSystemName: String {
        let version = (osVersion ?? "").split(separator: ".").prefix(2).joined(separator: ".")
        return "\(formFactor == .tablet ? "iPadOS" : "iOS") \(version)"
    }

    /// Opening apps and taking screenshots both need Apple's developer files.
    var lacksDeveloperFiles: Bool { isOlderApple && !capabilities.contains(.launchApp) }
}

public struct OlderApplePhones: Sendable {
    public let runner: any CommandRunning
    public let usbmux: any UsbmuxDeviceListing
    /// Where libimobiledevice's tools are. `nil` when they aren't installed.
    public let toolsDirectory: URL?
    public let developerFiles: AppleDeveloperFiles
    public let temporaryDirectory: URL
    public let answerLimit: Duration

    public init(
        runner: any CommandRunning = ProcessCommandRunner(),
        usbmux: any UsbmuxDeviceListing = SystemUsbmuxDeviceList(),
        toolsDirectory: URL? = OlderApplePhones.installedToolsDirectory(),
        developerFiles: AppleDeveloperFiles,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        answerLimit: Duration = .seconds(12)
    ) {
        self.runner = runner
        self.usbmux = usbmux
        self.toolsDirectory = toolsDirectory
        self.developerFiles = developerFiles
        self.temporaryDirectory = temporaryDirectory
        self.answerLimit = answerLimit
    }

    public static func installedToolsDirectory() -> URL? {
        ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: $0) }.first { directory in
            ["ideviceinfo", "ideviceinstaller"].allSatisfy {
                FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent($0).path)
            }
        }
    }

    // MARK: Finding them

    /// Everything on macOS's older device list that Apple's current tools left out.
    public func discover(leavingOut known: Set<String>, at date: Date = Date()) async -> [FleetDevice] {
        guard toolsDirectory != nil, let listed = await usbmux.devices() else { return [] }
        let routes = Dictionary(grouping: listed.filter { !known.contains($0.udid) }, by: \.udid)
        return await withTaskGroup(of: FleetDevice?.self) { group in
            for (udid, entries) in routes {
                group.addTask { await identify(udid, connections: Set(entries.map(\.connection)), at: date) }
            }
            return await group.reduce(into: []) { found, device in if let device { found.append(device) } }
        }
    }

    private func identify(_ udid: String, connections: Set<DeviceConnection>, at date: Date) async -> FleetDevice? {
        // Asking an untrusted phone for its details makes it show the Trust
        // question, so without a trust record Fleet asks only what's public.
        let isTrusted = await usbmux.hasTrustRecord(for: udid) == true
        let arguments = isTrusted ? ["-x"] : ["-s", "-x"]
        guard isTrusted || connections.contains(.usb),
            let text = try? await run(
                "ideviceinfo", arguments, udid: udid, name: "the phone",
                connections: isTrusted ? connections : [.usb]),
            let device = Self.device(
                udid: udid, details: Data(text.utf8), connections: connections, isTrusted: isTrusted, at: date),
            device.isOlderApple
        else { return nil }
        var result = device
        if developerFiles.image(for: device) != nil { result.capabilities.formUnion([.launchApp, .screenshot]) }
        return result
    }

    static func device(
        udid: String, details: Data, connections: Set<DeviceConnection>, isTrusted: Bool, at date: Date
    ) -> FleetDevice? {
        guard let values = plist(details) as? [String: Any], let version = values["ProductVersion"] as? String else {
            return nil
        }
        let type = values["ProductType"] as? String ?? "iPhone"
        let isTablet = type.hasPrefix("iPad")
        guard isTablet || type.hasPrefix("iPhone") else { return nil }
        let model = models[type] ?? type
        var device = FleetDevice(
            id: DeviceID(platform: .apple, nativeIdentifier: udid), nativeIdentifier: udid,
            name: (values["DeviceName"] as? String).flatMap { $0.isEmpty || $0 == "iPhone" ? nil : $0 } ?? model,
            model: model, platform: .apple, formFactor: isTablet ? .tablet : .phone, osVersion: version,
            architectures: Set([values["CPUArchitecture"] as? String].compactMap { $0 }),
            connections: connections, capabilities: [.installApp], lastSeen: date, lastConnection: date,
            isPaired: isTrusted,
            // The setting arrived with iOS 16. Before that there's nothing to turn on.
            isDeveloperModeEnabled: true,
            liveState: DeviceLiveState(checkedAt: date, isHere: true, isDeveloperModeOn: true))
        device.recomputeReadiness()
        return device
    }

    private static let models = [
        "iPhone5,1": "iPhone 5", "iPhone5,2": "iPhone 5", "iPhone5,3": "iPhone 5c", "iPhone5,4": "iPhone 5c",
        "iPhone6,1": "iPhone 5s", "iPhone6,2": "iPhone 5s", "iPhone7,2": "iPhone 6", "iPhone7,1": "iPhone 6 Plus",
        "iPhone8,1": "iPhone 6s", "iPhone8,2": "iPhone 6s Plus", "iPhone8,4": "iPhone SE",
        "iPhone9,1": "iPhone 7", "iPhone9,3": "iPhone 7", "iPhone9,2": "iPhone 7 Plus", "iPhone9,4": "iPhone 7 Plus",
        "iPhone10,1": "iPhone 8", "iPhone10,4": "iPhone 8", "iPhone10,2": "iPhone 8 Plus",
        "iPhone10,5": "iPhone 8 Plus", "iPhone10,3": "iPhone X", "iPhone10,6": "iPhone X",
        "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max",
        "iPhone11,8": "iPhone XR",
    ]

    private static func plist(_ data: Data) -> Any? {
        try? PropertyListSerialization.propertyList(from: data, format: nil)
    }

    // MARK: Doing things

    public func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        switch command {
        case let .installApp(artifact):
            try await checkProcessor(artifact, device: device)
            _ = try await run("ideviceinstaller", ["install", artifact.path], on: device, limit: .seconds(600))
            return DeviceCommandOutput(message: "Installed on \(device.name)")
        case let .launchApp(identifier):
            try await mountDeveloperFiles(on: device)
            _ = try await run("idevicedebug", ["--detach", "run", identifier], on: device, limit: .seconds(40))
            return DeviceCommandOutput(message: "Opened on \(device.name)")
        case let .screenshot(path):
            try await mountDeveloperFiles(on: device)
            let raw = temporaryDirectory.appendingPathComponent("device-fleet-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: raw) }
            _ = try await run("idevicescreenshot", [raw.path], on: device, limit: .seconds(40))
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            // Phones this old may hand over a TIFF whatever the file is called.
            let convert = CommandInvocation(
                executableURL: URL(fileURLWithPath: "/usr/bin/sips"),
                arguments: ["-s", "format", "png", raw.path, "--out", path])
            _ = try (await runner.run(convert)).requireSuccess(for: convert)
            return DeviceCommandOutput(message: "Screenshot saved", evidencePath: path)
        default:
            throw DeviceFleetError.tooOld(device.tooOldReason)
        }
    }

    /// The phone would refuse the wrong kind of app only after a full copy, and in code.
    private func checkProcessor(_ artifact: AppArtifact, device: FleetDevice) async throws {
        let app = URL(fileURLWithPath: artifact.path)
        guard let processor = device.architectures.first,
            let executable = NSDictionary(contentsOf: app.appendingPathComponent("Info.plist"))?["CFBundleExecutable"]
                as? String
        else { return }
        let lipo = CommandInvocation(
            executableURL: URL(fileURLWithPath: "/usr/bin/lipo"),
            arguments: ["-archs", app.appendingPathComponent(executable).path])
        guard let result = try? await runner.run(lipo), result.exitCode == 0 else { return }
        let built = Set(result.standardOutputString.split(whereSeparator: \.isWhitespace).map(String.init))
        let accepted: Set<String> = processor.hasPrefix("arm64") ? ["arm64", processor] : ["armv7", processor]
        guard built.isEmpty || built.isDisjoint(with: accepted) == false else {
            throw DeviceFleetError.invalidArtifact(
                "This app is built for \(built.sorted().joined(separator: " and ")), and \(device.name) "
                    + "needs \(accepted.sorted().joined(separator: " or ")). "
                    + (processor.hasPrefix("arm64") ? "" : "Xcode 13 was the last to build for phones this old."))
        }
    }

    private func mountDeveloperFiles(on device: FleetDevice) async throws {
        guard let image = developerFiles.image(for: device) else {
            throw DeviceFleetError.macFault(.developerFilesMissing, detail: nil)
        }
        let mounted = try await run("ideviceimagemounter", ["list"], on: device)
        guard !mounted.contains("ImageSignature[") else { return }
        _ = try await run(
            "ideviceimagemounter", ["mount", image.path, image.path + ".signature"], on: device, limit: .seconds(120))
    }

    // MARK: Running the tools

    private func run(
        _ tool: String, _ arguments: [String], on device: FleetDevice, limit: Duration? = nil
    ) async throws -> String {
        try await run(
            tool, arguments, udid: device.nativeIdentifier, name: device.name, connections: device.connections,
            limit: limit)
    }

    /// Wi-Fi first. The cable takes over only when the phone couldn't be reached
    /// at all, so nothing is ever done twice.
    private func run(
        _ tool: String, _ arguments: [String], udid: String, name: String, connections: Set<DeviceConnection>,
        limit: Duration? = nil
    ) async throws -> String {
        guard let toolsDirectory else { throw DeviceFleetError.macFault(.olderPhoneToolsMissing, detail: nil) }
        let routes: [DeviceConnection] = [.wifi, .usb].filter { connections.contains($0) }
        for (index, route) in routes.enumerated() {
            let invocation = CommandInvocation(
                executableURL: toolsDirectory.appendingPathComponent(tool),
                arguments: ["-u", udid] + (route == .wifi ? ["-n"] : []) + arguments)
            let result: CommandResult
            do {
                result = try await answer(to: invocation, name: name, within: limit ?? answerLimit)
            } catch let silence as DeviceFleetError where limit == nil && index + 1 < routes.count {
                // Only questions have no limit of their own, and those are safe to ask again.
                if case .cancelled = silence { throw silence }
                continue
            }
            guard let failure = Self.failure(in: result, tool: tool, name: name) else {
                return result.standardOutputString
            }
            if case .transport = failure, index + 1 < routes.count { continue }
            throw failure
        }
        throw DeviceFleetError.invalidDevice("\(name) isn’t here right now")
    }

    private func answer(
        to invocation: CommandInvocation, name: String, within limit: Duration
    ) async throws -> CommandResult {
        try await withThrowingTaskGroup(of: CommandResult.self) { group in
            group.addTask { try await runner.run(invocation) }
            group.addTask {
                try await Task.sleep(for: limit)
                throw DeviceFleetError.invalidDevice("\(name) didn’t answer. Unlock it and try again.")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw DeviceFleetError.cancelled }
            return first
        }
    }

    /// The tools print most failures as ordinary output, some with a success code.
    static func failure(in result: CommandResult, tool: String, name: String) -> DeviceFleetError? {
        let output = [result.standardErrorString, result.standardOutputString].joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isPropertyList = result.standardOutputString.hasPrefix("<?xml")
        let hasFailureLine = output.split(whereSeparator: \.isNewline).contains {
            $0.localizedCaseInsensitiveContains("error:") || $0.lowercased().hasPrefix("could not")
        }
        guard result.exitCode != 0 || !isPropertyList && hasFailureLine else { return nil }
        func says(_ words: String...) -> Bool { words.contains { output.localizedCaseInsensitiveContains($0) } }
        if says("not found!", "no device found", "could not connect to lockdown") {
            return .transport(
                "\(name) couldn’t be reached. If macOS asked whether Fleet can use the local network, that has to be "
                    + "allowed for Wi-Fi to work. A cable works without it. \(output)")
        }
        if says("DeviceLocked", "PasswordProtected", "device is locked", "enter the passcode") {
            return .deviceNeeds(.unlock, device: name, detail: output)
        }
        if says("trust dialog", "InvalidHostID", "not paired", "pairing") {
            return .invalidDevice("Plug \(name) in, unlock it and tap Trust.")
        }
        if tool == "ideviceinstaller", says("ApplicationVerificationFailed", "MismatchedApplicationIdentifier") {
            return .invalidArtifact(
                "\(name) refused the app because it isn’t signed for this phone. "
                    + "The phone has to be on the developer account the app is signed with. \(output)")
        }
        if tool == "idevicedebug", says("failed to get the task", "not allowed", "security") {
            return .invalidArtifact(
                "\(name) only lets a Mac open apps built for development, and this isn’t one. \(output)")
        }
        return .commandFailed(
            executable: tool, exitCode: result.exitCode, message: output.isEmpty ? "No error output" : output)
    }
}

extension OlderApplePhones: DeviceStateProbing {
    /// Neither question changes anything on the phone, and both work while it's locked.
    public func probe(_ device: FleetDevice) async -> DeviceLiveState? {
        guard device.isOlderApple, toolsDirectory != nil, let listed = await usbmux.devices() else { return nil }
        let connections = Set(listed.filter { $0.udid == device.nativeIdentifier }.map(\.connection))
        guard !connections.isEmpty else { return DeviceLiveState(isHere: false, isDeveloperModeOn: true) }
        guard device.isPaired else { return nil }
        var here = device
        here.connections = connections
        let asked = here
        async let battery = try? run("ideviceinfo", ["-q", "com.apple.mobile.battery", "-x"], on: asked)
        async let lock = lockState(of: asked)
        let level = (await battery).flatMap { Self.plist(Data($0.utf8)) as? [String: Any] }?["BatteryCurrentCapacity"]
        guard let level = level as? Int else { return nil }
        return DeviceLiveState(isHere: true, isLocked: await lock, isDeveloperModeOn: true, batteryLevel: level)
    }

    /// The image list is the one harmless question a locked phone refuses.
    private func lockState(of device: FleetDevice) async -> Bool? {
        do {
            _ = try await run("ideviceimagemounter", ["list"], on: device)
            return false
        } catch DeviceFleetError.deviceNeeds(.unlock, _, _) {
            return true
        } catch {
            return nil
        }
    }
}

extension OlderApplePhones: InstalledAppListing {
    public func apps(on device: FleetDevice, readingNames: Bool) async throws -> [InstalledApp] {
        let text = try await run(
            "ideviceinstaller", ["list", "--user", "--xml"], on: device, limit: .seconds(40))
        return try Self.apps(in: Data(text.utf8))
    }

    static func apps(in data: Data) throws -> [InstalledApp] {
        guard let entries = plist(data) as? [[String: Any]] else {
            throw DeviceFleetError.invalidDiscoveryData("The app list couldn’t be read")
        }
        return InstalledApp.inListOrder(
            entries.compactMap { entry in
                guard let identifier = entry["CFBundleIdentifier"] as? String, !identifier.isEmpty else { return nil }
                let names = ["CFBundleDisplayName", "CFBundleName"].compactMap { entry[$0] as? String }
                let entitlements = entry["Entitlements"] as? [String: Any]
                return InstalledApp(
                    identifier: identifier, name: names.first { !$0.isEmpty } ?? identifier,
                    isOwnBuild: entitlements?["get-task-allow"] as? Bool == true)
            })
    }
}

/// Apple's developer disk images, which it shipped inside Xcode for each iOS
/// version up to 16. Fleet uses what's on this Mac and never downloads one.
public struct AppleDeveloperFiles: Sendable {
    public let directories: [URL]

    public init(directories: [URL]) { self.directories = directories }

    /// Every Xcode in Applications, and a "DeviceSupport" folder beside Fleet's own data.
    public static func onThisMac(supportDirectory: URL) -> AppleDeveloperFiles {
        let applications = URL(fileURLWithPath: "/Applications")
        let xcodes = ((try? FileManager.default.contentsOfDirectory(atPath: applications.path)) ?? [])
            .filter { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }.sorted()
        return AppleDeveloperFiles(
            directories: [supportDirectory.appendingPathComponent("DeviceSupport")]
                + xcodes.map {
                    applications.appendingPathComponent(
                        "\($0)/Contents/Developer/Platforms/iPhoneOS.platform/DeviceSupport")
                })
    }

    public func image(for device: FleetDevice) -> URL? {
        guard let version = device.osVersion?.split(separator: ".").prefix(2).joined(separator: "."), !version.isEmpty
        else { return nil }
        for directory in directories {
            let folders = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            // Named "10.3", or "10.3 (14E269)" with a build number.
            for folder in folders.sorted() where folder == version || folder.hasPrefix(version + " ") {
                let image = directory.appendingPathComponent(folder).appendingPathComponent("DeveloperDiskImage.dmg")
                if [image.path, image.path + ".signature"].allSatisfy(FileManager.default.fileExists(atPath:)) {
                    return image
                }
            }
        }
        return nil
    }
}

extension FleetDevice {
    var tooOldReason: String {
        "That can’t work on \(name): \(shortSystemName) is too old for the Apple tools it needs. "
            + "Nothing is wrong with the \(kindName)."
    }
}
