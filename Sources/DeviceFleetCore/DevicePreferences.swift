import Foundation

public enum DeviceLevelAdjustment: String, Codable, CaseIterable, Sendable {
    case increase
    case decrease
}

public enum DeviceAppearance: String, Codable, CaseIterable, Sendable {
    case light
    case dark
}

public enum AndroidNightMode: String, Codable, CaseIterable, Sendable {
    case automatic = "auto"
    case light = "no"
    case dark = "yes"
    case custom
    case customSchedule = "custom_schedule"
    case customBedtime = "custom_bedtime"
}

public enum TextSizeAdjustment: String, Codable, CaseIterable, Sendable {
    case smaller
    case larger
}

public enum DevicePreferenceAvailability: String, Codable, Sendable {
    case available
    case unknown
    case unsupported
}

/// A fresh device read, never inferred from a requested setting or persisted as current state.
public struct DevicePreferences: Codable, Equatable, Sendable {
    public var appearance: DeviceAppearance?
    /// An iPhone or iPad set to Automatic says so instead of light or dark.
    public var isAppearanceAutomatic: Bool?
    public var androidNightMode: AndroidNightMode?
    public var appearanceDetail: String?
    public var textScale: Double?
    public var textSizeDetail: String?
    public var volumePercent: Double?
    public var brightnessPercent: Double?
    public var volumeDetail: String?
    public var brightnessDetail: String?
    public var canSetVolume: Bool
    public var canSetBrightness: Bool
    public var canSetAppearance: Bool
    public var canSetTextSize: Bool
    public var appearanceAvailability: DevicePreferenceAvailability
    public var textSizeAvailability: DevicePreferenceAvailability

    public init(
        appearance: DeviceAppearance? = nil,
        isAppearanceAutomatic: Bool? = nil,
        androidNightMode: AndroidNightMode? = nil,
        appearanceDetail: String? = nil,
        textScale: Double? = nil,
        textSizeDetail: String? = nil,
        canSetAppearance: Bool = false,
        canSetTextSize: Bool = false,
        appearanceAvailability: DevicePreferenceAvailability? = nil,
        textSizeAvailability: DevicePreferenceAvailability? = nil,
        volumePercent: Double? = nil,
        brightnessPercent: Double? = nil,
        volumeDetail: String? = nil,
        brightnessDetail: String? = nil,
        canSetVolume: Bool = false,
        canSetBrightness: Bool = false
    ) {
        self.appearance = appearance
        self.isAppearanceAutomatic = isAppearanceAutomatic
        self.androidNightMode = androidNightMode
        self.appearanceDetail = appearanceDetail
        self.textScale = textScale
        self.textSizeDetail = textSizeDetail
        self.volumePercent = volumePercent
        self.brightnessPercent = brightnessPercent
        self.volumeDetail = volumeDetail
        self.brightnessDetail = brightnessDetail
        self.canSetVolume = canSetVolume
        self.canSetBrightness = canSetBrightness
        self.canSetAppearance = canSetAppearance
        self.canSetTextSize = canSetTextSize
        self.appearanceAvailability = appearanceAvailability ?? (appearance == nil ? .unknown : .available)
        self.textSizeAvailability = textSizeAvailability ?? (textScale == nil ? .unknown : .available)
    }

    private enum CodingKeys: String, CodingKey {
        case appearance, isAppearanceAutomatic, androidNightMode, appearanceDetail, textScale, textSizeDetail
        case canSetAppearance, canSetTextSize, appearanceAvailability, textSizeAvailability
        case volumePercent, brightnessPercent, volumeDetail, brightnessDetail, canSetVolume, canSetBrightness
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            appearance: try values.decodeIfPresent(DeviceAppearance.self, forKey: .appearance),
            isAppearanceAutomatic: try values.decodeIfPresent(Bool.self, forKey: .isAppearanceAutomatic),
            androidNightMode: try values.decodeIfPresent(AndroidNightMode.self, forKey: .androidNightMode),
            appearanceDetail: try values.decodeIfPresent(String.self, forKey: .appearanceDetail),
            textScale: try values.decodeIfPresent(Double.self, forKey: .textScale),
            textSizeDetail: try values.decodeIfPresent(String.self, forKey: .textSizeDetail),
            canSetAppearance: try values.decodeIfPresent(Bool.self, forKey: .canSetAppearance) ?? false,
            canSetTextSize: try values.decodeIfPresent(Bool.self, forKey: .canSetTextSize) ?? false,
            appearanceAvailability: try values.decodeIfPresent(
                DevicePreferenceAvailability.self, forKey: .appearanceAvailability),
            textSizeAvailability: try values.decodeIfPresent(
                DevicePreferenceAvailability.self, forKey: .textSizeAvailability),
            volumePercent: try values.decodeIfPresent(Double.self, forKey: .volumePercent),
            brightnessPercent: try values.decodeIfPresent(Double.self, forKey: .brightnessPercent),
            volumeDetail: try values.decodeIfPresent(String.self, forKey: .volumeDetail),
            brightnessDetail: try values.decodeIfPresent(String.self, forKey: .brightnessDetail),
            canSetVolume: try values.decodeIfPresent(Bool.self, forKey: .canSetVolume) ?? false,
            canSetBrightness: try values.decodeIfPresent(Bool.self, forKey: .canSetBrightness) ?? false
        )
    }
}

extension DeviceCommand {
    var isPreferencesCommand: Bool {
        switch self {
        case .readPreferences, .setAppearance, .setAndroidNightMode, .adjustTextSize, .setTextScale, .adjustVolume,
            .adjustBrightness, .setVolume, .setBrightness:
            true
        default: false
        }
    }
}

extension AppiumClient {
    func executePreferences(
        _ command: DeviceCommand, on device: FleetDevice, root: URL
    ) async throws
        -> DeviceCommandOutput
    {
        guard device.platform == .apple else {
            throw DeviceFleetError.unsupportedCapability(command.capability, device: device.id)
        }
        switch command {
        case let .adjustVolume(direction):
            _ = try await requestValue(
                method: "POST", url: root.appendingPathComponent("execute/sync"),
                body: [
                    "script": "mobile: pressButton",
                    "args": [["name": direction == .increase ? "volumeup" : "volumedown"]],
                ])
            return DeviceCommandOutput(message: "Volume button pressed; the device does not report its volume level")
        case .readPreferences:
            return DeviceCommandOutput(
                message: "Display settings read", preferences: try await readApplePreferences(root: root))
        case let .setAppearance(appearance):
            let before = try await readApplePreferences(root: root)
            guard before.appearanceAvailability != .unsupported else {
                throw DeviceFleetError.invalidDevice(
                    before.appearanceDetail ?? "Appearance cannot be changed on this device")
            }
            _ = try await requestValue(
                method: "POST", url: root.appendingPathComponent("execute/sync"),
                body: ["script": "mobile: setAppearance", "args": [["style": appearance.rawValue]]])
            let observed = try await readApplePreferences(root: root)
            guard observed.appearance == appearance else {
                throw DeviceFleetError.transport(
                    "The device did not confirm the requested appearance. Refresh its display settings and try again.")
            }
            return DeviceCommandOutput(message: "Appearance changed", preferences: observed)
        default:
            throw DeviceFleetError.unsupportedCapability(command.capability, device: device.id)
        }
    }

    private func readApplePreferences(root: URL) async throws -> DevicePreferences {
        let value = try await requestValue(
            method: "POST", url: root.appendingPathComponent("execute/sync"),
            body: ["script": "mobile: getAppearance", "args": []])
        return Self.applePreferences(style: (value as? [String: Any])?["style"] as? String)
    }

    static func applePreferences(style: String?) -> DevicePreferences {
        let isAutomatic = style == "automatic"
        let appearance = style.flatMap(DeviceAppearance.init(rawValue:))
        return DevicePreferences(
            appearance: appearance,
            isAppearanceAutomatic: isAutomatic ? true : nil,
            appearanceDetail: isAutomatic
                ? "Set to Automatic. Choosing light or dark turns that off; turn it back on in Settings → Appearance."
                : (appearance == nil ? "This device could not report its appearance" : nil),
            textSizeDetail:
                "Change text size on this iPhone or iPad in Settings → Accessibility → Display & Text Size → Larger Text.",
            canSetAppearance: appearance != nil || isAutomatic,
            canSetTextSize: false,
            appearanceAvailability: style == "unsupported"
                ? .unsupported : (appearance == nil && !isAutomatic ? .unknown : .available),
            textSizeAvailability: .unsupported,
            volumeDetail: "Absolute volume is not available for this iPhone or iPad",
            brightnessDetail: "Absolute brightness is not available for this iPhone or iPad")
    }
}

extension AndroidDeviceAdapter {
    func executePreferences(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        switch command {
        case let .setVolume(percent):
            return try await setMediaVolume(percent: percent, on: device)
        case let .setBrightness(percent):
            return try await setManualBrightness(percent: percent, on: device)
        case let .adjustVolume(direction):
            return try await adjustMediaVolume(direction, on: device)
        case let .adjustBrightness(direction):
            return try await adjustManualBrightness(direction, on: device)
        case .readPreferences:
            return DeviceCommandOutput(
                message: "Display settings read", preferences: await readAndroidPreferences(device, includeLevels: true)
            )
        case let .setAppearance(appearance):
            _ = try await settingsShell(["cmd", "uimode", "night", appearance == .dark ? "yes" : "no"], on: device)
            let observed = await readAndroidPreferences(device)
            guard observed.appearance == appearance else {
                throw DeviceFleetError.transport(
                    "The device did not confirm the requested appearance. Refresh its display settings and try again.")
            }
            return DeviceCommandOutput(message: "Appearance changed", preferences: observed)
        case let .setAndroidNightMode(mode):
            _ = try await settingsShell(["cmd", "uimode", "night", mode.rawValue], on: device)
            let observed = await readAndroidPreferences(device)
            guard observed.androidNightMode == mode else {
                throw DeviceFleetError.transport(
                    "The device did not confirm the requested automatic appearance setting")
            }
            return DeviceCommandOutput(message: "Appearance setting restored", preferences: observed)
        case let .adjustTextSize(adjustment):
            let before = await readAndroidPreferences(device)
            guard let scale = before.textScale, before.canSetTextSize else {
                throw DeviceFleetError.invalidDevice(before.textSizeDetail ?? "Text size could not be read")
            }
            let delta = adjustment == .larger ? 0.1 : -0.1
            return try await writeTextScale(min(2, max(0.5, ((scale + delta) * 100).rounded() / 100)), on: device)
        case let .setTextScale(scale):
            return try await writeTextScale(scale, on: device)
        default:
            throw DeviceFleetError.unsupportedCapability(command.capability, device: device.id)
        }
    }

    private func setMediaVolume(percent: Double, on device: FleetDevice) async throws -> DeviceCommandOutput {
        try FleetValidation.validateLevelPercent(percent)
        let prefix = ["cmd", "media_session", "volume", "--stream", "3"]
        guard let before = Self.parseMediaVolume(try await settingsShell(prefix + ["--get"], on: device)) else {
            throw DeviceFleetError.invalidDevice("This device could not report its media volume")
        }
        let requested = before.minimum + Int((Double(before.maximum - before.minimum) * percent / 100).rounded())
        if requested != before.current {
            _ = try await settingsShell(prefix + ["--set", String(requested)], on: device)
        }
        guard let after = Self.parseMediaVolume(try await settingsShell(prefix + ["--get"], on: device)),
            after.minimum == before.minimum, after.maximum == before.maximum, after.current == requested
        else {
            throw DeviceFleetError.invalidDevice(
                "The device did not confirm the requested media volume. Check its volume limit and try again.")
        }
        let observedPercent = Self.mediaVolumePercent(after)
        let preferences = await readAndroidPreferences(device, includeLevels: true)
        return DeviceCommandOutput(
            message: "Media volume set to \(Int(observedPercent.rounded()))%", preferences: preferences)
    }

    private func setManualBrightness(percent: Double, on device: FleetDevice) async throws -> DeviceCommandOutput {
        try FleetValidation.validateLevelPercent(percent)
        let prefix = ["settings", "--user", "current"]
        let mode = try await settingsShell(prefix + ["get", "system", "screen_brightness_mode"], on: device)
        guard mode == "0" else {
            throw DeviceFleetError.invalidDevice(
                "Turn off adaptive brightness on this Android device before changing brightness from Fleet")
        }
        guard let before = Int(try await settingsShell(prefix + ["get", "system", "screen_brightness"], on: device)),
            (1...255).contains(before)
        else {
            throw DeviceFleetError.invalidDevice("This device does not report a supported manual brightness range")
        }
        let requested = 1 + Int((percent / 100 * 254).rounded())
        if before != requested {
            _ = try await settingsShell(prefix + ["put", "system", "screen_brightness", String(requested)], on: device)
        }
        let observed = try await settingsShell(prefix + ["get", "system", "screen_brightness"], on: device)
        let observedMode = try await settingsShell(prefix + ["get", "system", "screen_brightness_mode"], on: device)
        guard Int(observed) == requested, observedMode == "0" else {
            throw DeviceFleetError.invalidDevice(
                "The device did not confirm the requested manual brightness. Refresh and try again.")
        }
        let preferences = await readAndroidPreferences(device, includeLevels: true)
        return DeviceCommandOutput(
            message: "Manual brightness set to \(Int((Double(requested - 1) / 254 * 100).rounded()))%",
            preferences: preferences)
    }

    private static func mediaVolumePercent(_ volume: (current: Int, minimum: Int, maximum: Int)) -> Double {
        Double(volume.current - volume.minimum) / Double(volume.maximum - volume.minimum) * 100
    }

    private func readAndroidLevels(_ device: FleetDevice, into result: inout DevicePreferences) async {
        do {
            let output = try await settingsShell(
                ["cmd", "media_session", "volume", "--stream", "3", "--get"], on: device)
            if let volume = Self.parseMediaVolume(output) {
                result.volumePercent = Self.mediaVolumePercent(volume)
                result.canSetVolume = true
            } else {
                result.volumeDetail = "This device could not report its media volume"
            }
        } catch {
            result.volumeDetail = "Media volume could not be read. Check the connection and try again."
        }
        do {
            let prefix = ["settings", "--user", "current"]
            let mode = try await settingsShell(prefix + ["get", "system", "screen_brightness_mode"], on: device)
            if mode == "0" {
                let raw = try await settingsShell(prefix + ["get", "system", "screen_brightness"], on: device)
                if let value = Int(raw), (1...255).contains(value) {
                    result.brightnessPercent = Double(value - 1) / 254 * 100
                    result.canSetBrightness = true
                } else {
                    result.brightnessDetail = "This device does not report a supported manual brightness range"
                }
            } else if mode == "1" {
                result.brightnessDetail = "Turn off adaptive brightness on the device to use this slider"
            } else {
                result.brightnessDetail = "This device could not report its brightness mode"
            }
        } catch {
            result.brightnessDetail = "Brightness could not be read. Check the connection and try again."
        }
    }

    private func adjustMediaVolume(
        _ direction: DeviceLevelAdjustment, on device: FleetDevice
    ) async throws -> DeviceCommandOutput {
        let prefix = ["cmd", "media_session", "volume", "--stream", "3"]
        guard let before = Self.parseMediaVolume(try await settingsShell(prefix + ["--get"], on: device)) else {
            throw DeviceFleetError.invalidDevice("This device could not report its media volume")
        }
        let atBoundary = direction == .increase ? before.current == before.maximum : before.current == before.minimum
        if atBoundary {
            return DeviceCommandOutput(
                message: "Media volume is already at its \(direction == .increase ? "maximum" : "minimum")")
        }
        _ = try await settingsShell(prefix + ["--adj", direction == .increase ? "raise" : "lower"], on: device)
        guard let after = Self.parseMediaVolume(try await settingsShell(prefix + ["--get"], on: device)),
            after.minimum == before.minimum, after.maximum == before.maximum,
            direction == .increase ? after.current > before.current : after.current < before.current
        else {
            throw DeviceFleetError.invalidDevice(
                "The device did not confirm the media volume change. Check its volume limit and try again.")
        }
        return DeviceCommandOutput(message: "Media volume: \(after.current) of \(after.maximum)")
    }

    private func adjustManualBrightness(
        _ direction: DeviceLevelAdjustment, on device: FleetDevice
    ) async throws -> DeviceCommandOutput {
        let prefix = ["settings", "--user", "current"]
        let mode = try await settingsShell(prefix + ["get", "system", "screen_brightness_mode"], on: device)
        guard mode == "0" else {
            throw DeviceFleetError.invalidDevice(
                "Turn off adaptive brightness on this Android device before changing brightness from Fleet")
        }
        guard let before = Int(try await settingsShell(prefix + ["get", "system", "screen_brightness"], on: device)),
            (1...255).contains(before)
        else {
            throw DeviceFleetError.invalidDevice("This device does not report a supported manual brightness range")
        }
        let requested = min(255, max(1, before + (direction == .increase ? 25 : -25)))
        if requested == before {
            return DeviceCommandOutput(
                message: "Brightness is already at its \(direction == .increase ? "maximum" : "minimum")")
        }
        _ = try await settingsShell(prefix + ["put", "system", "screen_brightness", String(requested)], on: device)
        let observed = try await settingsShell(prefix + ["get", "system", "screen_brightness"], on: device)
        let observedMode = try await settingsShell(prefix + ["get", "system", "screen_brightness_mode"], on: device)
        guard Int(observed) == requested, observedMode == "0" else {
            throw DeviceFleetError.invalidDevice(
                "The device did not confirm the manual brightness setting. Refresh and try again.")
        }
        return DeviceCommandOutput(
            message: "Manual brightness setting: \(Int((Double(requested) / 255 * 100).rounded()))%")
    }

    static func parseMediaVolume(_ text: String) -> (current: Int, minimum: Int, maximum: Int)? {
        guard let regex = try? NSRegularExpression(pattern: #"\bvolume is (\d+) in range \[(\d+)\.\.(\d+)\]"#),
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let currentRange = Range(match.range(at: 1), in: text),
            let minimumRange = Range(match.range(at: 2), in: text),
            let maximumRange = Range(match.range(at: 3), in: text),
            let current = Int(text[currentRange]), let minimum = Int(text[minimumRange]),
            let maximum = Int(text[maximumRange]),
            minimum < maximum, maximum <= Int32.max, (minimum...maximum).contains(current)
        else { return nil }
        return (current, minimum, maximum)
    }

    private func writeTextScale(_ scale: Double, on device: FleetDevice) async throws -> DeviceCommandOutput {
        guard scale.isFinite, (0.5...2).contains(scale) else {
            throw DeviceFleetError.invalidDevice("Text scale must be between 0.5 and 2.0")
        }
        _ = try await settingsShell(
            ["settings", "--user", "current", "put", "system", "font_scale", String(scale)], on: device)
        let observed = await readAndroidPreferences(device)
        guard let actual = observed.textScale, abs(actual - scale) < 0.001 else {
            throw DeviceFleetError.transport(
                "The device did not confirm the requested text size. Refresh its display settings and try again.")
        }
        return DeviceCommandOutput(message: "Text size changed", preferences: observed)
    }

    private func readAndroidPreferences(_ device: FleetDevice, includeLevels: Bool = false) async -> DevicePreferences {
        var result = DevicePreferences()
        do {
            let output = try await settingsShell(["dumpsys", "uimode"], on: device)
            result.appearance = Self.parseCurrentAppearance(output)
            result.androidNightMode = Self.parseNightMode(output)
            result.canSetAppearance = result.appearance != nil
            result.appearanceAvailability = result.appearance == nil ? .unknown : .available
            if result.appearance == nil {
                result.appearanceDetail = "This device could not report its current appearance"
            }
        } catch {
            result.appearanceDetail = "Appearance could not be read. Check that the device is connected and try again."
        }
        do {
            let output = try await settingsShell(
                ["settings", "--user", "current", "get", "system", "font_scale"], on: device)
            if let scale = Double(output), scale.isFinite, scale > 0 {
                result.textScale = scale
                result.textSizeAvailability = .available
                result.canSetTextSize = (0.5...2).contains(scale)
                if !result.canSetTextSize {
                    result.textSizeDetail = "This device uses a text size outside the adjustable range"
                }
            } else {
                result.textSizeDetail = "This device could not report its system text size"
            }
        } catch {
            result.textSizeDetail = "Text size could not be read. Check that the device is connected and try again."
        }
        if includeLevels {
            await readAndroidLevels(device, into: &result)
        }
        return result
    }

    /// Prefer the applied configuration over a pending scheduled change. Reading the
    /// night-mode policy alone would misreport scheduled and battery-saver states.
    static func parseCurrentAppearance(_ output: String) -> DeviceAppearance? {
        let field = output.contains("mSetUiMode=") ? "mSetUiMode" : "mCurUiMode"
        guard let expression = try? NSRegularExpression(pattern: "\\b\(field)=0x([0-9a-fA-F]+)\\b"),
            let match = expression.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
            let range = Range(match.range(at: 1), in: output),
            let mode = UInt32(output[range], radix: 16)
        else { return nil }
        switch mode & 0x30 {
        case 0x10: return .light
        case 0x20: return .dark
        default: return nil
        }
    }

    static func parseNightMode(_ output: String) -> AndroidNightMode? {
        // Newer Android versions distinguish scheduled and bedtime custom modes.
        // Preserve the advertised spelling; older versions used simply "custom".
        if let expression = try? NSRegularExpression(pattern: #"\bmNightMode=3\s+\((custom(?:_schedule|_bedtime)?)\)"#),
            let match = expression.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
            let range = Range(match.range(at: 1), in: output)
        {
            return AndroidNightMode(rawValue: String(output[range]))
        }

        guard let expression = try? NSRegularExpression(pattern: #"\bmNightMode=(\d)\b"#),
            let match = expression.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
            let range = Range(match.range(at: 1), in: output)
        else { return nil }
        switch output[range] {
        case "0": return .automatic
        case "1": return .light
        case "2": return .dark
        case "3": return nil
        default: return nil
        }
    }

    private func settingsShell(_ arguments: [String], on device: FleetDevice) async throws -> String {
        let invocation = CommandInvocation(
            executableURL: adbURL, arguments: ["-s", device.nativeIdentifier, "shell"] + arguments)
        return try await runner.run(invocation).requireSuccess(for: invocation).standardOutputString
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
