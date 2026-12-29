import Foundation

/// A one-click button someone made for a device.
public struct DeviceAction: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var deviceID: DeviceID
    public var appIdentifier: String
    public var appName: String

    public init(id: UUID = UUID(), deviceID: DeviceID, appIdentifier: String, appName: String) {
        self.id = id
        self.deviceID = deviceID
        self.appIdentifier = appIdentifier
        self.appName = appName
    }

    public var title: String { "Open \(appName)" }
    public var command: DeviceCommand { .launchApp(applicationIdentifier: appIdentifier) }
}

/// Kept in its own file so the device inventory's format doesn't change.
public actor DeviceActionStore {
    private struct Envelope: Codable {
        var schemaVersion: Int
        var actions: [DeviceAction]
    }

    public let fileURL: URL
    private var cached: [DeviceAction]?

    public init(fileURL: URL) { self.fileURL = fileURL }

    public func actions() throws -> [DeviceAction] {
        if let cached { return cached }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            cached = []
            return []
        }
        let envelope = try JSONDecoder.fleet.decode(Envelope.self, from: Data(contentsOf: fileURL))
        guard envelope.schemaVersion == 1 else {
            throw DeviceFleetError.invalidDiscoveryData("Unsupported actions schema \(envelope.schemaVersion)")
        }
        cached = envelope.actions
        return envelope.actions
    }

    /// Adding the same app to the same device twice keeps the first button.
    public func add(_ action: DeviceAction) throws -> DeviceAction {
        var current = try actions()
        if let index = current.firstIndex(where: {
            $0.deviceID == action.deviceID && $0.appIdentifier == action.appIdentifier
        }) {
            current[index].appName = action.appName
            try save(current)
            return current[index]
        }
        current.append(action)
        try save(current)
        return action
    }

    public func remove(id: UUID) throws {
        let current = try actions()
        guard current.contains(where: { $0.id == id }) else {
            throw DeviceFleetError.invalidDevice("That action no longer exists")
        }
        try save(current.filter { $0.id != id })
    }

    private func save(_ actions: [DeviceAction]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder.fleet.encode(Envelope(schemaVersion: 1, actions: actions))
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        cached = actions
    }
}

/// Lets people and agents say "duo" instead of a 30-character identifier.
public enum DeviceNameResolver {
    /// The name in lowercase with dashes for spaces: "demophone 14pro" is "demophone-14pro".
    public static func shortName(for device: FleetDevice) -> String {
        slug(device.name)
    }

    /// An exact identifier or name wins; otherwise any part of a name works, as
    /// long as only one device has it.
    public static func resolve(_ value: String, in devices: [FleetDevice]) throws -> DeviceID {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = devices.first(where: { $0.id.rawValue.caseInsensitiveCompare(value) == .orderedSame }) {
            return exact.id
        }
        // Unknown full identifiers go through unchanged so the coordinator reports them.
        if value.hasPrefix("apple:") || value.hasPrefix("android:") { return DeviceID(rawValue: value) }
        let wanted = slug(value)
        guard !wanted.isEmpty else { throw DeviceFleetError.invalidDevice("A device name is required") }
        let exact = devices.filter { shortName(for: $0) == wanted || slug($0.discoveredName ?? "") == wanted }
        let matches = exact.isEmpty ? devices.filter { shortName(for: $0).contains(wanted) } : exact
        if matches.count == 1 { return matches[0].id }
        let names = (matches.isEmpty ? devices : matches).map(shortName).sorted().joined(separator: ", ")
        throw DeviceFleetError.invalidDevice(
            matches.isEmpty
                ? "No device is called “\(value)”. Fleet knows: \(names)"
                : "“\(value)” could be more than one device: \(names)")
    }

    private static func slug(_ value: String) -> String {
        value.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: "-")
    }
}
