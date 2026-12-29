import Foundation

/// Starts the helper that taps and types on an iPhone or iPad that only Apple's
/// newer Wi-Fi connection can reach.
///
/// Appium finds devices, lists their apps, and carries its own traffic over
/// macOS's older device list. A device that isn't on that list is "unknown" to
/// it, however well it's connected. Xcode uses the newer connection, so Fleet
/// has Xcode start the helper and then gives Appium the helper's address.
struct AppleHelperPlan: Sendable {
    var device: FleetDevice
    var projectURL: URL
    var buildDirectory: URL
    var signing: AppleAutomationSigningConfiguration
    /// The oldest iOS version the helper is built for.
    var minimumVersion: String
    var port: UInt16

    static func projectURL(in appiumHome: URL) -> URL {
        appiumHome.appendingPathComponent(
            "node_modules/appium-xcuitest-driver/node_modules/appium-webdriveragent/WebDriverAgent.xcodeproj")
    }

    /// Each device gets its own folder, because Xcode won't run two builds in one.
    static func buildDirectory(for device: FleetDevice, appIdentifier: String) -> URL {
        let caches =
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent(appIdentifier).appendingPathComponent("Helper")
            .appendingPathComponent(device.nativeIdentifier)
    }

    var arguments: [String] {
        var arguments = ["xcodebuild", "build-for-testing", "test-without-building"]
        if signing.allowProvisioningDeviceRegistration {
            arguments += ["-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration"]
        }
        return arguments + [
            "-project", projectURL.path, "-scheme", "WebDriverAgentRunner",
            "-derivedDataPath", buildDirectory.path,
            "-destination", "id=\(device.nativeIdentifier)",
            "IPHONEOS_DEPLOYMENT_TARGET=\(minimumVersion)",
            "DEVELOPMENT_TEAM=\(signing.teamIdentifier)",
            "CODE_SIGN_IDENTITY=\(signing.signingIdentity)",
            "PRODUCT_BUNDLE_IDENTIFIER=\(signing.updatedWDABundleIdentifier)",
            "GCC_TREAT_WARNINGS_AS_ERRORS=0", "COMPILER_INDEX_STORE_ENABLE=NO",
        ]
    }

    var environment: [String: String] {
        ["USE_PORT": String(port), "WDA_PRODUCT_BUNDLE_IDENTIFIER": signing.updatedWDABundleIdentifier]
    }
}

/// Reads what Xcode prints while it builds and starts the helper.
enum AppleHelperOutput {
    enum Stage: Equatable {
        case building
        /// The helper is open on the device but iOS hasn't let it in yet.
        case waitingForDevice
        case ready
    }

    static func stage(of output: String) -> Stage {
        if output.contains("ServerURLHere->") { return .ready }
        // xcodebuild prints this line once the helper app itself is running.
        return output.contains("Running tests...") ? .waitingForDevice : .building
    }

    static func failure(_ output: String, deviceName: String) -> DeviceFleetError {
        let detail = reason(in: output)
        if let detail, let need = AutomationFailureClassifier.deviceNeed(in: detail) {
            return .deviceNeeds(need, device: deviceName, detail: detail)
        }
        if stage(of: output) == .building { return .macFault(.buildFailed, detail: detail) }
        return .transport(detail ?? "Fleet’s helper closed on \(deviceName) without saying why")
    }

    /// The lines that say what went wrong, without the pages of build log around them.
    static func reason(in output: String) -> String? {
        var seen = Set<String>()
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in
                let line = line.lowercased()
                return line.contains("error:") || line.contains("encountered an error") || line.contains("unlock ")
            }
            .filter { seen.insert($0).inserted }
        return AutomationFailureClassifier.tail(of: lines.isEmpty ? output : lines.joined(separator: "\n"))
    }
}

extension DevicePrompt {
    /// iOS hides this screen from the Mac, so Fleet infers it from the wait.
    static let passcodeForFullControl = DevicePrompt(
        message: "Enter its passcode to allow full control", isConfirmed: false)
}

enum AppleTunnel {
    static func arguments(udid: String, outputPath: String) -> [String] {
        ["devicectl", "device", "info", "details", "--device", udid, "--timeout", "10", "--json-output", outputPath]
    }

    /// The device's address on the private, encrypted link that Xcode keeps open to it.
    static func address(in data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let result = root["result"] as? [String: Any],
            let connection = result["connectionProperties"] as? [String: Any],
            connection["tunnelState"] as? String == "connected"
        else { return nil }
        guard let address = connection["tunnelIPAddress"] as? String, !address.isEmpty else { return nil }
        return address
    }

    static func helperURL(address: String, port: UInt16) -> URL? {
        URL(string: address.contains(":") ? "http://[\(address)]:\(port)" : "http://\(address):\(port)")
    }
}
