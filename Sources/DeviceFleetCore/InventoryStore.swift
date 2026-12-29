import Foundation

public actor DeviceInventoryStore {
    private struct Envelope: Codable, Sendable {
        var schemaVersion: Int
        var devices: [FleetDevice]
    }

    public let fileURL: URL
    private var loaded = false
    private var records: [DeviceID: FleetDevice] = [:]

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func devices() throws -> [FleetDevice] {
        try loadIfNeeded()
        return sortedDevices()
    }

    @discardableResult
    public func reconcile(
        discovered: [FleetDevice], only platform: DevicePlatform? = nil, at date: Date = Date()
    ) throws -> [FleetDevice] {
        try loadIfNeeded()

        let observedIDs = Set(discovered.map(\.id))
        // This Mac lists every Apple device it's paired with, near or far, so one
        // that's missing from a list that worked has to be paired again.
        let hasAppleList = discovered.contains { $0.platform == .apple && !$0.isOlderApple }
        for (id, record) in records where !observedIDs.contains(id) && (platform ?? record.platform) == record.platform
        {
            // Older phones are only ever listed while they're here.
            if record.platform == .apple, !record.isOlderApple, hasAppleList { records[id]?.isPaired = false }
            records[id]?.liveState?.isHere = false
            records[id]?.liveState?.prompt = nil
            records[id]?.connections = []
            records[id]?.readiness = .offline
            records[id]?.statusDetail = "Last seen previously"
        }

        for var incoming in discovered {
            incoming.discoveredName = incoming.name
            if let existing = records[incoming.id] {
                incoming.keepWhatItLeftOut(from: existing, at: date)
                incoming.isEnrolled = existing.isEnrolled
                incoming.isAutomationReady = existing.isAutomationReady && incoming.isReachable
                // An older phone's depend on which of Apple's files this Mac has today.
                if !incoming.isOlderApple { incoming.capabilities.formUnion(existing.capabilities) }
                incoming.lastSeen = incoming.isReachable ? date : existing.lastSeen
                incoming.lastConnection = incoming.lastConnection ?? existing.lastConnection
                incoming.customName = existing.customName
                if let customName = existing.customName { incoming.name = customName }
                incoming.automationIssue = incoming.isAutomationReady ? nil : existing.automationIssue
            } else if incoming.isReachable {
                incoming.lastSeen = date
            }
            incoming.recomputeReadiness()
            records[incoming.id] = incoming
        }

        // A truncated record written by an older parser can already be loaded
        // before the corrected discovery supplies its complete mDNS endpoint.
        // Re-run identity reconciliation with the combined live and persisted
        // records so that exact association can remove the stale duplicate.
        records =
            Self.migratePersistedDevices(
                Array(records.values),
                invalidateAutomationReadiness: false
            ).records

        try persist()
        return sortedDevices()
    }

    @discardableResult
    public func update(_ device: FleetDevice) throws -> [FleetDevice] {
        try loadIfNeeded()
        records[device.id] = device
        try persist()
        return sortedDevices()
    }

    public func device(id: DeviceID) throws -> FleetDevice? {
        try loadIfNeeded()
        return records[id]
    }

    public func remove(id: DeviceID) throws {
        try loadIfNeeded()
        records.removeValue(forKey: id)
        try persist()
    }

    private func loadIfNeeded() throws {
        guard !loaded else { return }
        loaded = true
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let data = try Data(contentsOf: fileURL)
        let envelope = try JSONDecoder.fleet.decode(Envelope.self, from: data)
        guard envelope.schemaVersion == 1 else {
            throw DeviceFleetError.invalidDiscoveryData("Unsupported inventory schema \(envelope.schemaVersion)")
        }
        let migration = Self.migratePersistedDevices(
            envelope.devices,
            invalidateAutomationReadiness: true
        )
        records = migration.records
        if migration.changed { try persist() }
    }

    private static func migratePersistedDevices(
        _ devices: [FleetDevice],
        invalidateAutomationReadiness: Bool
    ) -> (records: [DeviceID: FleetDevice], changed: Bool) {
        var result: [DeviceID: (device: FleetDevice, originalIDWasCanonical: Bool)] = [:]
        var changed = false
        let provenAndroidIDs = provenPersistedAndroidIDs(in: devices)
        let fullServiceMatches = persistedFullServiceMatches(in: devices)

        for saved in devices {
            let canonicalID = canonicalPersistedID(
                for: saved,
                provenAndroidIDs: provenAndroidIDs,
                fullServiceMatches: fullServiceMatches
            )
            let originalIDWasCanonical = canonicalID == saved.id
            var device = saved.replacingID(canonicalID)
            // Appium sessions and their helper processes belong to one app
            // process. A persisted readiness bit can never prove that
            // automation survived a coordinator restart.
            if invalidateAutomationReadiness {
                device.isAutomationReady = false
                // Neither a failure nor a lock state says anything about now.
                device.automationIssue = nil
                device.activeOwner = nil
                device.liveState = device.liveState.map {
                    DeviceLiveState(checkedAt: $0.checkedAt, isHere: false, isDeveloperModeOn: $0.isDeveloperModeOn)
                }
            }
            device.recomputeReadiness()

            if let existing = result[canonicalID] {
                let preferred = existing.originalIDWasCanonical ? existing.device : device
                let duplicate = existing.originalIDWasCanonical ? device : existing.device
                result[canonicalID] = (
                    mergePersistedDevice(
                        preferred: preferred,
                        duplicate: duplicate,
                        invalidateAutomationReadiness: invalidateAutomationReadiness
                    ),
                    existing.originalIDWasCanonical || originalIDWasCanonical
                )
                changed = true
            } else {
                result[canonicalID] = (device, originalIDWasCanonical)
            }
            changed = changed || !originalIDWasCanonical
        }

        return (result.mapValues { $0.device }, changed)
    }

    private static func canonicalPersistedID(
        for device: FleetDevice,
        provenAndroidIDs: Set<DeviceID>,
        fullServiceMatches: [String: DeviceID]
    ) -> DeviceID {
        guard device.platform == .android else { return device.id }
        for candidate in [device.nativeIdentifier, device.id.rawValue.removingPrefix("android:")] {
            if let serial = AndroidDeviceIdentity.serial(inADBServiceName: candidate) {
                return DeviceID(platform: .android, nativeIdentifier: serial)
            }
        }
        let rawID = device.id.rawValue.removingPrefix("android:")
        guard rawID == device.nativeIdentifier else { return device.id }
        if let canonicalID = fullServiceMatches[rawID] { return canonicalID }
        if hasLegacySplitStatus(device),
            let serial = AndroidDeviceIdentity.serial(inTruncatedADBServiceName: rawID)
        {
            let candidate = DeviceID(platform: .android, nativeIdentifier: serial)
            if provenAndroidIDs.contains(candidate) { return candidate }
        }
        return device.id
    }

    private static func persistedFullServiceMatches(in devices: [FleetDevice]) -> [String: DeviceID] {
        Dictionary(
            devices.compactMap { device -> (String, DeviceID)? in
                guard device.platform == .android else { return nil }
                for value in [device.nativeIdentifier, device.id.rawValue.removingPrefix("android:")] {
                    guard
                        let truncated = AndroidDeviceIdentity.truncatedRecordIdentifier(
                            inADBServiceName: value),
                        let serial = AndroidDeviceIdentity.serial(inADBServiceName: value)
                    else { continue }
                    return (truncated, DeviceID(platform: .android, nativeIdentifier: serial))
                }
                return nil
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private static func hasLegacySplitStatus(_ device: FleetDevice) -> Bool {
        guard let detail = device.statusDetail?.lowercased() else { return false }
        return detail.hasPrefix("adb reports ") && detail.contains("._adb-tls-connect._tcp")
    }

    private static func provenPersistedAndroidIDs(in devices: [FleetDevice]) -> Set<DeviceID> {
        Set(
            devices.compactMap { device in
                guard device.platform == .android else { return nil }
                if let serial = AndroidDeviceIdentity.serial(inADBServiceName: device.nativeIdentifier)
                    ?? AndroidDeviceIdentity.serial(
                        inADBServiceName: device.id.rawValue.removingPrefix("android:"))
                {
                    return DeviceID(platform: .android, nativeIdentifier: serial)
                }
                let rawID = device.id.rawValue.removingPrefix("android:")
                guard
                    rawID == device.nativeIdentifier,
                    !rawID.lowercased().hasPrefix("adb-"),
                    !rawID.contains(":"),
                    !rawID.contains(where: \.isWhitespace)
                else { return nil }
                return device.id
            })
    }

    private static func mergePersistedDevice(
        preferred: FleetDevice,
        duplicate: FleetDevice,
        invalidateAutomationReadiness: Bool
    ) -> FleetDevice {
        let duplicateIsLatest = isMoreRecent(duplicate, than: preferred)
        let latest = duplicateIsLatest ? duplicate : preferred
        let older = duplicateIsLatest ? preferred : duplicate
        let endpoint = preferredEndpoint(from: [preferred, duplicate])
        let customName = preferred.customName ?? duplicate.customName
        var merged = FleetDevice(
            id: preferred.id,
            nativeIdentifier: endpoint.nativeIdentifier,
            name: customName ?? latest.name,
            customName: customName,
            discoveredName: latest.discoveredName ?? older.discoveredName,
            model: latest.model.isEmpty ? older.model : latest.model,
            platform: preferred.platform,
            formFactor: latest.formFactor == .unknown ? older.formFactor : latest.formFactor,
            osVersion: latest.osVersion ?? older.osVersion,
            sdkLevel: latest.sdkLevel ?? older.sdkLevel,
            architectures: preferred.architectures.union(duplicate.architectures),
            connections: preferred.connections.union(duplicate.connections),
            capabilities: preferred.capabilities.union(duplicate.capabilities),
            lastSeen: [preferred.lastSeen, duplicate.lastSeen].compactMap { $0 }.max(),
            lastConnection: [preferred.lastConnection, duplicate.lastConnection].compactMap { $0 }.max(),
            isPaired: preferred.isPaired || duplicate.isPaired,
            isDeveloperModeEnabled: preferred.isDeveloperModeEnabled || duplicate.isDeveloperModeEnabled,
            isAutomationReady: invalidateAutomationReadiness
                ? false
                : preferred.isAutomationReady || duplicate.isAutomationReady,
            isEnrolled: preferred.isEnrolled || duplicate.isEnrolled,
            automationIssue: latest.automationIssue ?? older.automationIssue,
            liveState: latest.liveState ?? older.liveState
        )
        merged.recomputeReadiness()
        return merged
    }

    private static func preferredEndpoint(from devices: [FleetDevice]) -> FleetDevice {
        devices.dropFirst().reduce(devices[0]) { preferred, candidate in
            if candidate.isReachable != preferred.isReachable {
                return candidate.isReachable ? candidate : preferred
            }
            return isMoreRecent(candidate, than: preferred) ? candidate : preferred
        }
    }

    private static func isMoreRecent(_ candidate: FleetDevice, than reference: FleetDevice) -> Bool {
        activityDate(candidate) > activityDate(reference)
    }

    private static func activityDate(_ device: FleetDevice) -> Date {
        [device.lastConnection, device.lastSeen].compactMap { $0 }.max() ?? .distantPast
    }

    private func persist() throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder.fleet.encode(Envelope(schemaVersion: 1, devices: sortedDevices()))
        let temporaryRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let isTemporaryFixture = fileURL.standardizedFileURL.path.hasPrefix(temporaryRoot)
        let options: Data.WritingOptions =
            isTemporaryFixture
            ? .atomic
            : [.atomic, .completeFileProtectionUnlessOpen]
        try data.write(to: fileURL, options: options)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    private func sortedDevices() -> [FleetDevice] {
        records.values.sorted {
            let platformOrder = $0.platform.rawValue < $1.platform.rawValue
            if $0.platform != $1.platform { return platformOrder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

private extension FleetDevice {
    /// How long an answer from the device itself outranks a list that says it's away.
    static let recentAnswer: TimeInterval = 45

    mutating func keepWhatItLeftOut(from existing: FleetDevice, at date: Date) {
        guard platform == .apple else {
            liveState = existing.liveState
            return
        }
        let reportedMode = liveState?.isDeveloperModeOn
        if reportedMode == nil {
            // A partial record: the name and system version are real, the rest is missing.
            isDeveloperModeEnabled = existing.isDeveloperModeEnabled
            if !existing.model.isEmpty { model = existing.model }
            osVersion = osVersion ?? existing.osVersion
        }
        architectures.formUnion(existing.architectures)
        guard var state = existing.liveState else { return }
        if connections.isEmpty, state.isHere, date.timeIntervalSince(state.checkedAt) < Self.recentAnswer {
            connections = existing.connections
        }
        state.isDeveloperModeOn = reportedMode ?? state.isDeveloperModeOn
        if reportedMode != nil { state.hidesDetailsUntilUnlocked = false }
        if connections.isEmpty {
            state.isHere = false
            state.isLocked = nil
            state.prompt = nil
            state.hidesDetailsUntilUnlocked = false
        }
        liveState = state
    }

    func replacingID(_ id: DeviceID) -> FleetDevice {
        FleetDevice(
            id: id,
            nativeIdentifier: nativeIdentifier,
            name: name,
            customName: customName,
            discoveredName: discoveredName,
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

private extension String {
    func removingPrefix(_ prefix: String) -> String {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : self
    }
}

public extension JSONEncoder {
    static var fleet: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

public extension JSONDecoder {
    static var fleet: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
