import Darwin
import Foundation

public enum FleetValidation {
    public static func deviceReachableURL(_ rawValue: String) throws -> URL {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: \.isWhitespace) else {
            throw invalidWebURL()
        }
        let candidate = explicitScheme(in: value) == nil ? "https://\(value)" : value
        guard hasValidPercentEscapes(candidate) else { throw invalidWebURL() }
        try validateAuthority(in: candidate)
        guard
            let url = URL(string: candidate, encodingInvalidCharacters: false),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = url.host(percentEncoded: false),
            !host.isEmpty,
            url.user(percentEncoded: false) == nil,
            url.password(percentEncoded: false) == nil
        else {
            throw invalidWebURL()
        }

        let normalized = normalizedHost(host)
        guard isValidHost(normalized) else { throw invalidWebURL() }
        if isMacLocalHost(normalized) {
            throw DeviceFleetError.invalidURL(
                "\(host) is only reachable from this Mac; use the Mac's LAN address or another device-reachable host")
        }
        return url
    }

    private static func explicitScheme(in value: String) -> Substring? {
        guard let colon = value.firstIndex(of: ":") else { return nil }
        let prefix = value[..<colon]
        guard
            let first = prefix.first,
            first.isASCII && first.isLetter,
            prefix.dropFirst().allSatisfy({ character in
                character.isASCII && (character.isLetter || character.isNumber || "+-.".contains(character))
            })
        else { return nil }

        let remainder = value[value.index(after: colon)...]
        let port = remainder.prefix(while: \.isNumber)
        if (prefix.contains(".") || prefix.lowercased() == "localhost"),
            !port.isEmpty,
            remainder.dropFirst(port.count).first.map({ "/?#".contains($0) }) ?? true
        {
            return nil
        }
        return prefix
    }

    private static func validateAuthority(in value: String) throws {
        guard let separator = value.range(of: "://") else { return }
        let remainder = value[separator.upperBound...]
        let authority = remainder.prefix { !"/?#".contains($0) }
        guard !authority.isEmpty else { throw invalidWebURL() }

        let hostAndPort = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? authority
        let port: Substring?
        if hostAndPort.first == "[" {
            guard let closingBracket = hostAndPort.firstIndex(of: "]") else { throw invalidWebURL() }
            let suffix = hostAndPort[hostAndPort.index(after: closingBracket)...]
            guard suffix.isEmpty || suffix.first == ":" else { throw invalidWebURL() }
            port = suffix.isEmpty ? nil : suffix.dropFirst()
        } else if let colon = hostAndPort.lastIndex(of: ":") {
            port = hostAndPort[hostAndPort.index(after: colon)...]
        } else {
            port = nil
        }

        if let port {
            guard !port.isEmpty, port.allSatisfy(\.isNumber), let number = Int(port), (1...65_535).contains(number)
            else { throw invalidWebURL() }
        }
    }

    private static func hasValidPercentEscapes(_ value: String) -> Bool {
        let scalars = Array(value.unicodeScalars)
        var index = 0
        while index < scalars.count {
            guard scalars[index] == "%" else {
                index += 1
                continue
            }
            guard index + 2 < scalars.count,
                isASCIIHexDigit(scalars[index + 1]),
                isASCIIHexDigit(scalars[index + 2])
            else { return false }
            index += 3
        }
        return true
    }

    private static func isASCIIHexDigit(_ scalar: Unicode.Scalar) -> Bool {
        (48...57).contains(scalar.value)
            || (65...70).contains(scalar.value)
            || (97...102).contains(scalar.value)
    }

    private static func normalizedHost(_ host: String) -> String {
        var value = host.lowercased()
        if value.hasPrefix("["), value.hasSuffix("]") { value = String(value.dropFirst().dropLast()) }
        while value.hasSuffix(".") { value.removeLast() }
        return value
    }

    private static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        if host.contains(":") { return true }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.first != "-" && label.last != "-"
        }
    }

    private static func isMacLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".localhost") { return true }

        var ipv4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            let address = UInt32(bigEndian: ipv4.s_addr)
            return address == 0 || address >> 24 == 127
        }

        var ipv6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
            if bytes.allSatisfy({ $0 == 0 }) { return true }
            if bytes.dropLast().allSatisfy({ $0 == 0 }), bytes.last == 1 { return true }
            let isIPv4Mapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
            if isIPv4Mapped {
                return bytes[12] == 0 || bytes[12] == 127
            }
        }
        return false
    }

    private static func invalidWebURL() -> DeviceFleetError {
        .invalidURL("Enter a complete http:// or https:// URL")
    }

    @discardableResult
    public static func artifact(_ artifact: AppArtifact, fileManager: FileManager = .default) throws -> URL {
        guard !artifact.applicationIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeviceFleetError.invalidArtifact("An application identifier is required")
        }
        let url = URL(fileURLWithPath: artifact.path).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw DeviceFleetError.invalidArtifact("Artifact does not exist at \(url.path)")
        }

        switch artifact.platform {
        case .apple:
            guard url.pathExtension.lowercased() == "app", isDirectory.boolValue else {
                throw DeviceFleetError.invalidArtifact("Apple devices require a signed device .app bundle")
            }
            let infoURL = url.appendingPathComponent("Info.plist")
            guard let info = NSDictionary(contentsOf: infoURL) as? [String: Any] else {
                throw DeviceFleetError.invalidArtifact("The .app bundle has no readable Info.plist")
            }
            let supported = info["CFBundleSupportedPlatforms"] as? [String] ?? []
            if supported.contains("iPhoneSimulator") || !supported.contains("iPhoneOS") {
                throw DeviceFleetError.invalidArtifact(
                    "The .app is a simulator build; build for a physical iOS or iPadOS device")
            }
            if let bundleID = info["CFBundleIdentifier"] as? String, bundleID != artifact.applicationIdentifier {
                throw DeviceFleetError.invalidArtifact(
                    "The supplied application identifier does not match the app bundle")
            }
        case .android:
            guard url.pathExtension.lowercased() == "apk", !isDirectory.boolValue else {
                throw DeviceFleetError.invalidArtifact("Android devices require a single APK")
            }
        }
        return url
    }

    public static func validateMinimumOS(_ artifact: AppArtifact, for device: FleetDevice) throws {
        guard artifact.platform == .apple, let deviceVersion = device.osVersion else { return }
        let infoURL = URL(fileURLWithPath: artifact.path).appendingPathComponent("Info.plist")
        guard
            let info = NSDictionary(contentsOf: infoURL) as? [String: Any],
            let minimum = info["MinimumOSVersion"] as? String
        else { return }
        if deviceVersion.compare(minimum, options: .numeric) == .orderedAscending {
            throw DeviceFleetError.invalidArtifact(
                "\(device.name) runs iOS \(deviceVersion), but the app requires iOS \(minimum)")
        }
    }

    /// Directory requests and multi-device captures receive independent files.
    public static func commandForTarget(
        _ command: DeviceCommand, device: FleetDevice, multipleTargets: Bool
    ) -> DeviceCommand {
        guard case let .screenshot(path) = command else { return command }
        let directoryRequest = path.hasSuffix("/")
        guard directoryRequest || URL(fileURLWithPath: path).pathExtension.lowercased() == "png" else { return command }
        guard directoryRequest || multipleTargets else { return command }
        let target = URL(fileURLWithPath: path)
        let directory = directoryRequest ? target : target.deletingLastPathComponent()
        let rawName = directoryRequest ? device.name : target.deletingPathExtension().lastPathComponent
        let name = String(rawName.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" }.prefix(80))
        let file = "\(name.isEmpty ? "Screenshot" : name)-\(UUID().uuidString).png"
        return .screenshot(destinationPath: directory.appendingPathComponent(file).path)
    }

    static func validateLevelPercent(_ percent: Double) throws {
        guard percent.isFinite, (0...100).contains(percent) else {
            throw DeviceFleetError.invalidDevice("Level must be a finite percentage between 0 and 100")
        }
    }

    public static func validate(_ command: DeviceCommand, for device: FleetDevice) throws {
        guard device.capabilities.contains(command.capability) else {
            if device.isOlderApple {
                switch command {
                case .launchApp, .screenshot: throw DeviceFleetError.macFault(.developerFilesMissing, detail: nil)
                default: throw DeviceFleetError.tooOld(device.tooOldReason)
                }
            }
            throw DeviceFleetError.unsupportedCapability(command.capability, device: device.id)
        }
        guard device.isReachable else {
            throw DeviceFleetError.invalidDevice("\(device.name) is offline")
        }
        switch command {
        case let .openURL(value):
            _ = try deviceReachableURL(value)
        case let .installApp(artifact):
            guard artifact.platform == device.platform else {
                throw DeviceFleetError.invalidArtifact(
                    "A \(artifact.platform.rawValue) artifact cannot be installed on a \(device.platform.rawValue) device"
                )
            }
            _ = try self.artifact(artifact)
            try validateMinimumOS(artifact, for: device)
        case let .launchApp(identifier):
            guard !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DeviceFleetError.invalidArtifact("An application identifier is required")
            }
        case let .screenshot(path):
            guard URL(fileURLWithPath: path).pathExtension.lowercased() == "png" else {
                throw DeviceFleetError.invalidArtifact("Screenshot destination must end in .png")
            }
        case let .scroll(_, distance):
            guard distance > 0, distance <= 1 else {
                throw DeviceFleetError.invalidDevice("Scroll distance must be greater than 0 and no more than 1")
            }
        case .setAndroidNightMode:
            guard device.platform == .android else {
                throw DeviceFleetError.invalidDevice("Android night-mode policy applies only to Android devices")
            }
        case let .setTextScale(scale):
            guard scale.isFinite, (0.5...2.0).contains(scale) else {
                throw DeviceFleetError.invalidDevice("Text scale must be between 0.5 and 2.0")
            }
        case let .setVolume(percent), let .setBrightness(percent):
            guard device.platform == .android else {
                throw DeviceFleetError.unsupportedCapability(command.capability, device: device.id)
            }
            try validateLevelPercent(percent)
        case .adjustBrightness:
            guard device.platform == .android else {
                throw DeviceFleetError.unsupportedCapability(.adjustBrightness, device: device.id)
            }
        case .readPreferences, .setAppearance, .adjustTextSize, .adjustVolume, .inspectUI, .tap, .typeText,
            .lock, .unlock, .restart,
            .shutdown:
            break
        }
    }
}

public struct ArtifactValidator: Sendable {
    public let runner: any CommandRunning
    public let codesignURL: URL
    public let aapt2URL: URL?

    public init(
        runner: any CommandRunning = ProcessCommandRunner(),
        codesignURL: URL = URL(fileURLWithPath: "/usr/bin/codesign"),
        aapt2URL: URL? = AutomationRuntimeLocator.defaultAAPT2URL()
    ) {
        self.runner = runner
        self.codesignURL = codesignURL
        self.aapt2URL = aapt2URL
    }

    public func validate(_ artifact: AppArtifact, for device: FleetDevice) async throws {
        _ = try FleetValidation.artifact(artifact)
        try FleetValidation.validateMinimumOS(artifact, for: device)
        let invocation: CommandInvocation
        switch artifact.platform {
        case .apple:
            invocation = CommandInvocation(
                executableURL: codesignURL,
                arguments: ["--verify", "--deep", "--strict", artifact.path]
            )
        case .android:
            guard let aapt2URL else {
                throw DeviceFleetError.invalidArtifact(
                    "Android build tools are unavailable; install aapt2 to validate this APK")
            }
            invocation = CommandInvocation(executableURL: aapt2URL, arguments: ["dump", "badging", artifact.path])
        }
        let result = try (await runner.run(invocation)).requireSuccess(for: invocation)
        if artifact.platform == .android {
            let metadata = try APKMetadata.parse(result.standardOutputString)
            guard metadata.applicationIdentifier == artifact.applicationIdentifier else {
                throw DeviceFleetError.invalidArtifact(
                    "The APK package \(metadata.applicationIdentifier) does not match \(artifact.applicationIdentifier)"
                )
            }
            if let minimum = metadata.minimumSDK, let target = device.sdkLevel, target < minimum {
                throw DeviceFleetError.invalidArtifact(
                    "\(device.name) uses Android SDK \(target), but the APK requires SDK \(minimum)")
            }
            if !metadata.architectures.isEmpty, !device.architectures.isEmpty,
                metadata.architectures.isDisjoint(with: device.architectures)
            {
                throw DeviceFleetError.invalidArtifact("The APK architectures do not support \(device.name)")
            }
        }
    }
}

public struct APKMetadata: Equatable, Sendable {
    public var applicationIdentifier: String
    public var minimumSDK: Int?
    public var architectures: Set<String>

    public init(applicationIdentifier: String, minimumSDK: Int?, architectures: Set<String>) {
        self.applicationIdentifier = applicationIdentifier
        self.minimumSDK = minimumSDK
        self.architectures = architectures
    }

    public static func parse(_ badging: String) throws -> APKMetadata {
        guard let applicationIdentifier = capture("package: name='([^']+)'", in: badging) else {
            throw DeviceFleetError.invalidArtifact("aapt2 could not read the APK package identifier")
        }
        let minimumSDK = capture("sdkVersion:'([0-9]+)'", in: badging).flatMap(Int.init)
        let nativeLine = badging.split(whereSeparator: \.isNewline).first { $0.hasPrefix("native-code:") }
        let architectures: Set<String>
        if let nativeLine {
            architectures = Set(matches("'([^']+)'", in: String(nativeLine)))
        } else {
            architectures = []
        }
        return APKMetadata(
            applicationIdentifier: applicationIdentifier,
            minimumSDK: minimumSDK,
            architectures: architectures
        )
    }

    private static func capture(_ pattern: String, in value: String) -> String? {
        matches(pattern, in: value).first
    }

    private static func matches(_ pattern: String, in value: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return expression.matches(in: value, range: range).compactMap { match in
            guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: value) else { return nil }
            return String(value[range])
        }
    }
}

public struct AutomationRuntime: Equatable, Sendable {
    public var appiumExecutableURL: URL
    public var appiumHomeURL: URL
    public var androidHomeURL: URL?
    public var javaHomeURL: URL?

    public init(appiumExecutableURL: URL, appiumHomeURL: URL, androidHomeURL: URL? = nil, javaHomeURL: URL? = nil) {
        self.appiumExecutableURL = appiumExecutableURL
        self.appiumHomeURL = appiumHomeURL
        self.androidHomeURL = androidHomeURL
        self.javaHomeURL = javaHomeURL
    }

    public var environment: [String: String] {
        var value = ["APPIUM_HOME": appiumHomeURL.path]
        var paths: [String] = []
        if let androidHomeURL {
            value["ANDROID_HOME"] = androidHomeURL.path
            paths.append(androidHomeURL.appendingPathComponent("platform-tools").path)
        }
        if let javaHomeURL {
            value["JAVA_HOME"] = javaHomeURL.path
            paths.append(javaHomeURL.appendingPathComponent("bin").path)
        }
        if let current = ProcessInfo.processInfo.environment["PATH"] { paths.append(current) }
        value["PATH"] = paths.joined(separator: ":")
        return value
    }
}

public enum AutomationRuntimeLocator {
    public static func locate(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> AutomationRuntime? {
        let root =
            homeDirectory
            .appendingPathComponent("Library/Application Support/Fleet Review/Automation", isDirectory: true)
        let appiumHome = root.appendingPathComponent(
            "appium-home-xcuitest-12.8.2-uiautomator2-8.2.1", isDirectory: true)
        let androidHome = resolvedAndroidHome(
            environment: environment, homeDirectory: homeDirectory, fileManager: fileManager)
        let javaHome = resolvedJavaHome(environment: environment, fileManager: fileManager)
        let managed = root.appendingPathComponent("appium-3.6.0/node_modules/.bin/appium")
        if fileManager.isExecutableFile(atPath: managed.path) {
            return AutomationRuntime(
                appiumExecutableURL: managed, appiumHomeURL: appiumHome, androidHomeURL: androidHome,
                javaHomeURL: javaHome)
        }
        if let override = environment["DEVICE_FLEET_APPIUM_PATH"], fileManager.isExecutableFile(atPath: override) {
            return AutomationRuntime(
                appiumExecutableURL: URL(fileURLWithPath: override), appiumHomeURL: appiumHome,
                androidHomeURL: androidHome, javaHomeURL: javaHome)
        }
        for path in (environment["PATH"] ?? "").split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(path)).appendingPathComponent("appium")
            if fileManager.isExecutableFile(atPath: candidate.path) {
                return AutomationRuntime(
                    appiumExecutableURL: candidate, appiumHomeURL: appiumHome, androidHomeURL: androidHome,
                    javaHomeURL: javaHome)
            }
        }
        return nil
    }

    public static func defaultAAPT2URL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> URL? {
        let buildTools = homeDirectory.appendingPathComponent("Library/Android/sdk/build-tools", isDirectory: true)
        guard let versions = try? fileManager.contentsOfDirectory(at: buildTools, includingPropertiesForKeys: nil)
        else { return nil }
        return versions.sorted {
            $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending
        }
        .map { $0.appendingPathComponent("aapt2") }
        .first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    private static func resolvedAndroidHome(
        environment: [String: String], homeDirectory: URL, fileManager: FileManager
    ) -> URL? {
        let candidate =
            environment["ANDROID_HOME"].map(URL.init(fileURLWithPath:))
            ?? homeDirectory.appendingPathComponent("Library/Android/sdk", isDirectory: true)
        return fileManager.fileExists(atPath: candidate.path) ? candidate : nil
    }

    private static func resolvedJavaHome(environment: [String: String], fileManager: FileManager) -> URL? {
        let candidates = [
            environment["JAVA_HOME"].map(URL.init(fileURLWithPath:)),
            URL(fileURLWithPath: "/Applications/Android Studio.app/Contents/jbr/Contents/Home"),
        ].compactMap { $0 }
        return candidates.first { fileManager.fileExists(atPath: $0.path) }
    }
}
