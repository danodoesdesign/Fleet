import Foundation

/// Where a device is on the way to being usable, and the one next thing to do.
/// Opening apps, links, and screenshots is ready well before full control, so
/// the two are reported separately.
public struct DeviceSetupChecklist: Codable, Equatable, Sendable {
    public enum StepID: String, Codable, Sendable {
        case reachable
        case paired
        case unlocked
        case developerMode
        case basics
        case fullControl
        case developerFiles
    }

    public enum StepState: String, Codable, Sendable {
        case done
        case current
        case later
    }

    public struct Step: Codable, Equatable, Identifiable, Sendable {
        public var id: StepID
        public var title: String
        public var state: StepState
        public var note: String?

        public init(id: StepID, title: String, state: StepState, note: String? = nil) {
            self.id = id
            self.title = title
            self.state = state
            self.note = note
        }
    }

    /// What pressing the main button would do, when Fleet can do the next thing itself.
    public enum FleetAction: String, Codable, Sendable {
        case startFullControl
        case retryFullControl
        case fixMac
    }

    public var deviceID: DeviceID
    public var title: String
    /// Short paragraphs. `**Bold**` marks words that appear on the device's own screen.
    public var instructions: [String]
    public var steps: [Step]
    public var hint: String?
    public var canOpenAndCapture: Bool
    public var hasFullControl: Bool
    public var action: FleetAction?
    public var issue: AutomationIssue?

    /// Nothing is left for a person to do, even if some things can't work.
    public var isSetUp: Bool { steps.first?.id == .basics }

    /// The same directions without the emphasis marks, for logs and agents.
    public var plainInstructions: [String] {
        instructions.map { $0.replacingOccurrences(of: "**", with: "") }
    }

    public init(device: FleetDevice) {
        let name = device.name
        let isApple = device.platform == .apple
        let stage = device.setupStage
        deviceID = device.id
        canOpenAndCapture = stage == .ready && !device.lacksDeveloperFiles
        hasFullControl = stage == .ready && device.isAutomationReady
        issue = stage == .ready && !device.isAutomationReady ? device.automationIssue : nil
        hint = nil
        action = nil

        var controlNote: String?
        switch stage {
        case .away:
            title = "Bring \(name) back"
            instructions =
                isApple
                ? [
                    "It’s paired with this Mac, but this Mac can’t reach it.",
                    "Unlock it and check it’s on the same Wi-Fi as this Mac, or plug it in.",
                ]
                : [
                    "Unlock it and check it’s on the same Wi-Fi as this Mac.",
                    "Open **Settings**, then **System**, **Developer options** and **Wireless debugging**. "
                        + "If it’s on, turn it off and on again.",
                ]
        case .unpaired:
            title = "Pair \(name)"
            instructions =
                isApple
                ? [
                    "Connect it to this Mac with a cable and unlock it.",
                    "Tap **Trust** when it asks, then enter its passcode.",
                ]
                : ["Unlock it, then tap **Allow** when it asks about debugging from this Mac."]
            hint = isApple ? "Not asking? Unplug it and plug it in again." : nil
        case .locked:
            title = "Unlock \(name)"
            let route = device.connections.contains(.usb) ? "It’s plugged in" : "It’s on your Wi-Fi"
            instructions = [
                "\(route) and paired with this Mac, but it’s locked. Enter its passcode and leave the screen on."
            ]
        case .developerModeOff:
            title = "Turn on Developer Mode"
            instructions = [
                "On the \(device.kindName), open **Settings**, then **Privacy & Security**. "
                    + "Scroll to the bottom and turn on **Developer Mode**.",
                "It restarts. Unlock it, tap **Enable** and enter the passcode.",
            ]
            hint = "Can’t see the row? Plug it in once."
        case .notAdded:
            title = "Finish setting up \(name)"
            instructions = ["Everything on the \(device.kindName) is ready. Fleet is adding it now."]
        case .ready:
            if device.isOlderApple {
                title = "\(name) is set up"
                instructions = Self.olderInstructions(for: device)
            } else if device.isAutomationReady {
                title = "\(name) is ready"
                instructions = ["Everything works, including tapping and typing."]
            } else if let issue = device.automationIssue {
                switch issue.cause {
                case .mac:
                    title = "This one is your Mac, not the \(device.kindName)"
                    instructions = [issue.summary]
                    action = .fixMac
                case .device:
                    (title, instructions) = Self.directions(for: issue, device: device)
                    action = .retryFullControl
                case .unknown:
                    title =
                        issue.code == AutomationIssue.stoppedCode ? "Full control stopped" : "Full control didn’t start"
                    instructions = [
                        issue.code == AutomationIssue.stoppedCode
                            ? issue.summary
                            : "Fleet doesn’t recognise the error, so it can’t say which side it came from. "
                                + "The exact words are in Details."
                    ]
                    action = .retryFullControl
                }
                controlNote = "Not working yet"
            } else {
                title = "\(name) is ready to open things"
                instructions = [
                    "You can open apps and links and take screenshots now. "
                        + "Full control adds tapping, typing and changing settings, and takes a minute or two to start."
                ]
                action = .startFullControl
                controlNote = "Off"
            }
        }

        if stage == .ready, device.isOlderApple {
            steps = [
                Step(id: .basics, title: "See battery and apps, install apps", state: .done, note: "Works now"),
                Step(
                    id: .developerFiles, title: "Open apps, take screenshots",
                    state: device.lacksDeveloperFiles ? .later : .done,
                    note: device.lacksDeveloperFiles ? "Needs files from Apple" : "Works now"),
            ]
        } else if stage == .ready {
            steps = [
                Step(
                    id: .basics, title: "Open apps and links, take screenshots", state: .done, note: "Works now"),
                Step(
                    id: .fullControl, title: "Tap, type and change settings",
                    state: device.isAutomationReady ? .done : .current,
                    note: device.isAutomationReady ? "Works now" : controlNote),
            ]
        } else {
            steps = Self.setupSteps(for: device, stage: stage)
        }
    }

    private static func olderInstructions(for device: FleetDevice) -> [String] {
        let system = device.shortSystemName
        var words: [String] = []
        if device.lacksDeveloperFiles {
            words.append(
                "Opening apps and screenshots need Apple’s developer files for \(system), "
                    + "which came with older versions of Xcode. This Mac doesn’t have them.")
        }
        words.append("Tapping, typing, opening links and Light or Dark can’t work on \(system).")
        if !device.connections.contains(.wifi) {
            words.append(
                "To use it without the cable, select it in **Finder** and turn on "
                    + "**Show this \(device.formFactor == .tablet ? "iPad" : "iPhone") when on Wi-Fi**.")
        }
        return words
    }

    private static func setupSteps(for device: FleetDevice, stage: DeviceSetupStage) -> [Step] {
        var ids: [(StepID, String)] = [
            (.reachable, device.connections.contains(.usb) ? "Plugged in to this Mac" : "On your Wi-Fi"),
            (.paired, "Paired with this Mac"),
            (.unlocked, "Unlocked"),
        ]
        // Android can't be connected at all until its developer options are on.
        if device.platform == .apple, !device.isOlderApple { ids.append((.developerMode, "Developer Mode")) }
        ids.append((.basics, device.isOlderApple ? "Added to Fleet" : "Ready to open apps and links"))
        // An unpaired device's cable comes first, so there's no Wi-Fi step to claim.
        if stage == .unpaired { ids.removeFirst() }

        let current: StepID =
            switch stage {
            case .away: .reachable
            case .unpaired: .paired
            case .locked: .unlocked
            case .developerModeOff: .developerMode
            case .notAdded, .ready: .basics
            }
        let currentIndex = ids.firstIndex { $0.0 == current } ?? 0
        return ids.enumerated().map { index, entry in
            var note: String?
            if entry.0 == .unlocked, index == currentIndex { note = "Fleet carries on by itself once it is" }
            if entry.0 == .developerMode, index == currentIndex { note = "Off" }
            // Pairing is known even while a device is away.
            let isKnownPaired = entry.0 == .paired && stage == .away
            return Step(
                id: entry.0, title: entry.1,
                state: index < currentIndex || isKnownPaired ? .done : index == currentIndex ? .current : .later,
                note: note)
        }
    }

    private static func directions(for issue: AutomationIssue, device: FleetDevice) -> (String, [String]) {
        switch issue.deviceNeed {
        case .unlock:
            return ("Unlock \(device.name)", ["Enter its passcode and leave the screen on, then try again."])
        case .enableUIAutomation:
            return (
                "Enter the passcode on \(device.name)",
                [
                    "Press Try again and keep the \(device.kindName) beside you. When it asks to "
                        + "**Enable UI Automation**, enter its passcode. It waits for one minute."
                ]
            )
        case .trustDeveloper:
            return (
                "Trust Fleet’s helper",
                [
                    "On the \(device.kindName), open **Settings**, then **General** and "
                        + "**VPN & Device Management**. Tap the developer’s name, then **Trust**."
                ]
            )
        case .developerMode:
            return (
                "Turn on Developer Mode",
                [
                    "On the \(device.kindName), open **Settings**, then **Privacy & Security**. "
                        + "Scroll to the bottom and turn on **Developer Mode**."
                ]
            )
        case nil:
            return ("Full control didn’t start", [issue.summary])
        }
    }
}

/// The first thing standing between a device and being usable.
public enum DeviceSetupStage: String, Codable, Sendable {
    case away
    case unpaired
    case locked
    case developerModeOff
    case notAdded
    case ready
}

public extension FleetDevice {
    var kindName: String {
        if formFactor == .tablet { return platform == .apple ? "iPad" : "tablet" }
        return "phone"
    }

    var setupStage: DeviceSetupStage {
        if !isPaired { return .unpaired }
        if !isReachable { return .away }
        if liveState?.hidesDetailsUntilUnlocked == true { return .locked }
        if !isDeveloperModeEnabled {
            // A locked device doesn't say whether Developer Mode is on.
            // Only claim it's off when the device said so.
            return liveState?.isDeveloperModeOn == false && liveState?.isLocked != true
                ? .developerModeOff : .locked
        }
        if !isEnrolled { return liveState?.isLocked == true ? .locked : .notAdded }
        return .ready
    }

    /// The one line a list shows under a device's name.
    var shortStatus: String {
        if isReachable, let prompt = liveState?.prompt { return prompt.message }
        if let activeOwner { return activeOwner == "menu" ? "Working" : "In use by \(activeOwner)" }
        switch setupStage {
        case .unpaired: return platform == .apple ? "Pair it with a cable" : "Allow debugging on it"
        case .away:
            guard let date = [lastConnection, lastSeen].compactMap({ $0 }).max() else { return "Not here" }
            return Calendar.current.isDateInToday(date)
                ? "Last here at \(date.formatted(date: .omitted, time: .shortened))"
                : "Last here \(date.formatted(.dateTime.day().month(.wide)))"
        case .locked: return "Unlock it to connect"
        case .developerModeOff: return "Turn on Developer Mode"
        case .notAdded: return "Finish setting it up"
        case .ready:
            if let issue = automationIssue, !isAutomationReady {
                switch issue.cause {
                case .mac: return "Fleet needs fixing on this Mac"
                case .device:
                    return switch issue.deviceNeed {
                    case .unlock: "Unlock it for full control"
                    case .enableUIAutomation: "Full control needs its passcode"
                    default: "Needs a setting changed"
                    }
                case .unknown:
                    return issue.code == AutomationIssue.stoppedCode
                        ? "Full control stopped" : "Full control didn’t start"
                }
            }
            return liveState?.isLocked == true ? "Locked" : "Ready"
        }
    }

    /// Unpaired devices count as away: this Mac can't reach them either.
    var isAway: Bool { !isReachable }
}
