import DeviceFleetCore
import Foundation

/// A short recovery message for the menu plus the original failure for
/// anyone who opens Details. Backend payloads must never become primary UI copy.
public struct DeviceFleetErrorPresentation: Hashable, Sendable {
    public let title: String
    public let message: String
    public let code: String?
    public let technicalDetails: String?

    static let refreshTitle = "Device refresh failed"

    public init(
        title: String,
        message: String,
        code: String? = nil,
        technicalDetails: String? = nil
    ) {
        self.title = title
        self.message = message
        self.code = code
        self.technicalDetails = technicalDetails
    }

    /// The original error and its code, when they say more than the message.
    public var exactWords: String? {
        guard let technicalDetails, technicalDetails != message else { return nil }
        return [technicalDetails, code.map { "Code: \($0)" }].compactMap(\.self).joined(separator: "\n\n")
    }

    public static func make(error: Error, activity: String) -> Self {
        let fleetError = error as? DeviceFleetError
        return make(
            rawMessage: error.localizedDescription,
            code: fleetError?.code,
            activity: activity
        )
    }

    public static func make(
        rawMessage: String,
        code: String? = nil,
        activity: String
    ) -> Self {
        let rawMessage = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = failureTitle(for: activity)
        let lowercasedContext = "\(activity) \(rawMessage)".lowercased()
        let isAutomationFailure =
            lowercasedContext.contains("automation")
            || lowercasedContext.contains("appium")
            || lowercasedContext.contains("webdriveragent")
            || lowercasedContext.contains("xcuitest")
            || lowercasedContext.contains("uiautomator")
        let isAndroidConnectionFailure = lowercasedContext.contains("connecting android")

        // Core has already worked out what these are and whose fault they are.
        if let summary = explainedSummary(of: rawMessage, code: code) {
            return Self(
                title: code?.hasPrefix("mac_") == true ? "This one is your Mac" : title,
                message: summary, code: code, technicalDetails: rawMessage)
        }

        let message: String
        if code == DeviceFleetError.cancelled.code {
            message = "The action was cancelled."
        } else if code == "lease_conflict" {
            message = concise(rawMessage, fallback: "This device is currently in use. Try again when it is ready.")
        } else if isAndroidConnectionFailure {
            message = androidConnectionRecoveryMessage(for: lowercasedContext)
        } else if isAutomationFailure {
            message = automationRecoveryMessage(rawMessage: rawMessage, lowercasedContext: lowercasedContext)
        } else if isTechnicalPayload(rawMessage) {
            message = "That didn’t work. Try again."
        } else {
            message = concise(rawMessage, fallback: "Try again.")
        }

        return Self(
            title: title,
            message: message,
            code: code,
            technicalDetails: rawMessage.isEmpty ? nil : rawMessage
        )
    }

    private static func explainedSummary(of rawMessage: String, code: String?) -> String? {
        if let range = rawMessage.range(of: " The error was: ") {
            return String(rawMessage[..<range.lowerBound])
        }
        guard let code else { return nil }
        if let fault = MacFault(rawValue: code) { return fault.summary }
        return DeviceNeed(rawValue: code) == nil || isTechnicalPayload(rawMessage) ? nil : rawMessage
    }

    public static func safeDetail(_ rawMessage: String, activity: String) -> String {
        guard isTechnicalPayload(rawMessage) else { return rawMessage }
        return make(rawMessage: rawMessage, activity: activity).message
    }

    public static func isTechnicalPayload(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = trimmed.lowercased()
        let containsStructuredPayload =
            containsPairedDelimiters("{", "}", in: trimmed)
            || containsPairedDelimiters("[", "]", in: trimmed)
        let containsHTTPError =
            lowercased.range(
                of: #"http(?:/\d(?:\.\d)?)?\s*(?:status\s*)?[45]\d{2}"#,
                options: .regularExpression
            ) != nil
        return trimmed.count > 240
            || trimmed.contains("\n")
            || containsStructuredPayload
            || containsHTTPError
            || lowercased.contains("<!doctype")
            || containsMarkup(in: lowercased)
            || lowercased.contains("stacktrace")
    }

    private static func containsPairedDelimiters(
        _ openingDelimiter: Character,
        _ closingDelimiter: Character,
        in text: String
    ) -> Bool {
        guard let openingIndex = text.firstIndex(of: openingDelimiter) else { return false }
        return text[openingIndex...].contains(closingDelimiter)
    }

    private static func containsMarkup(in text: String) -> Bool {
        guard let openingIndex = text.firstIndex(of: "<") else { return false }
        return text[openingIndex...].contains(">")
    }

    private static func failureTitle(for activity: String) -> String {
        let lowercased = activity.lowercased()
        if lowercased.contains("automation") { return "Full control didn’t start" }
        if lowercased.contains("discover") || lowercased.contains("refresh") {
            return refreshTitle
        }
        if lowercased.contains("enroll") { return "Enrollment failed" }
        if lowercased.contains("remov") { return "Removal failed" }
        if lowercased.contains("url") { return "Couldn’t open URL" }
        if lowercased.contains("install") { return "Couldn’t install app" }
        if lowercased.contains("launch") { return "Couldn’t launch app" }
        if lowercased.contains("cancel") { return "Couldn’t cancel action" }
        if lowercased.contains("lock") { return "Couldn’t change device lock" }
        if lowercased.contains("restart") { return "Couldn’t restart device" }
        if lowercased.contains("shut") { return "Couldn’t shut down device" }
        if lowercased.contains("agent connection") { return "Agent connection unavailable" }
        if lowercased.contains("connecting android") { return "Couldn’t connect Android phone" }
        return "Action failed"
    }

    private static func automationRecoveryMessage(
        rawMessage: String,
        lowercasedContext: String
    ) -> String {
        if lowercasedContext.contains("webdriveragent")
            && (lowercasedContext.contains("did not finish starting within")
                || lowercasedContext.contains("timed out"))
        {
            return
                "Fleet’s helper took too long to start on the device. Try again. The first start is the slowest."
        }
        if lowercasedContext.contains("ios sdk") || lowercasedContext.contains("xcode version") {
            return concise(
                rawMessage,
                fallback:
                    "Install an Xcode version that supports this device’s iOS version, then try again."
            )
        }
        if lowercasedContext.contains("automation signing")
            || lowercasedContext.contains("development team")
        {
            return
                "Sign Fleet with an Apple Development team, then try again."
        }
        if lowercasedContext.contains("runtime")
            || lowercasedContext.contains("executable")
            || lowercasedContext.contains("driver") && lowercasedContext.contains("not found")
        {
            return "Install or repair Appium and its platform driver on this Mac, then try again."
        }
        return
            "Fleet doesn’t recognise the error, so it can’t say what to fix."
    }

    private static func androidConnectionRecoveryMessage(for lowercasedContext: String) -> String {
        if lowercasedContext.contains("search again")
            || lowercasedContext.contains("identity changed")
            || lowercasedContext.contains("did not match")
        {
            return "Search again, then choose the Android phone once more."
        }
        return
            "On the phone, open Developer options and Wireless debugging, confirm it is paired with this Mac, then refresh and try again."
    }

    private static func concise(_ message: String, fallback: String) -> String {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return fallback }
        return String(message.prefix(240))
    }
}
