import Foundation

public enum DeviceGroup: String, Codable, CaseIterable, Sendable {
    case allPhones
    case allAppleDevices
    case allAndroidDevices
    case allDevices
}

public enum FleetTarget: Codable, Equatable, Sendable {
    case devices([DeviceID])
    case group(DeviceGroup)
}

public struct LeaseReference: Codable, Equatable, Sendable {
    public var deviceID: DeviceID
    public var sessionID: UUID

    public init(deviceID: DeviceID, sessionID: UUID) {
        self.deviceID = deviceID
        self.sessionID = sessionID
    }
}

public struct FleetJobRequest: Codable, Equatable, Sendable {
    public var target: FleetTarget
    public var command: DeviceCommand
    public var owner: String
    public var leases: [LeaseReference]
    public var oneShotLeaseTTL: TimeInterval

    public init(
        target: FleetTarget,
        command: DeviceCommand,
        owner: String,
        leases: [LeaseReference] = [],
        oneShotLeaseTTL: TimeInterval = DeviceLeaseManager.defaultTTL
    ) {
        self.target = target
        self.command = command
        self.owner = owner
        self.leases = leases
        self.oneShotLeaseTTL = oneShotLeaseTTL
    }
}

public enum FleetJobStatus: String, Codable, CaseIterable, Sendable {
    case queued
    case running
    case completed
    case failed
    case cancelled
}

public enum DeviceOperationStatus: String, Codable, CaseIterable, Sendable {
    case queued
    case running
    case succeeded
    case failed
    case cancelled
}

public struct DeviceOperationResult: Codable, Equatable, Identifiable, Sendable {
    public var id: DeviceID { deviceID }
    public let deviceID: DeviceID
    public var status: DeviceOperationStatus
    public var output: DeviceCommandOutput?
    public var errorMessage: String?
    /// Stable name for the kind of failure, such as `device_locked` or `mac_node_missing`.
    public var errorCode: String?
    /// Set while the job is held up by a question on the device's screen.
    public var waitingOn: DevicePrompt?
    public var startedAt: Date?
    public var finishedAt: Date?

    public init(
        deviceID: DeviceID,
        status: DeviceOperationStatus = .queued,
        output: DeviceCommandOutput? = nil,
        errorMessage: String? = nil,
        errorCode: String? = nil,
        waitingOn: DevicePrompt? = nil,
        startedAt: Date? = nil,
        finishedAt: Date? = nil
    ) {
        self.deviceID = deviceID
        self.status = status
        self.output = output
        self.errorMessage = errorMessage
        self.errorCode = errorCode
        self.waitingOn = waitingOn
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

public struct FleetJob: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let request: FleetJobRequest
    public var status: FleetJobStatus
    public var results: [DeviceOperationResult]
    public let createdAt: Date
    public var finishedAt: Date?

    public init(
        id: UUID = UUID(),
        request: FleetJobRequest,
        status: FleetJobStatus = .queued,
        results: [DeviceOperationResult],
        createdAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.id = id
        self.request = request
        self.status = status
        self.results = results
        self.createdAt = createdAt
        self.finishedAt = finishedAt
    }
}

/// The parts of the coordinator that ask devices about themselves.
public struct DeviceFleetServices: Sendable {
    public var stateProbe: (any DeviceStateProbing)?
    public var appListers: [DevicePlatform: any InstalledAppListing]
    public var actionStore: DeviceActionStore?
    /// How often to check a running job for a question on the device's screen.
    public var promptCheckInterval: Duration

    public init(
        stateProbe: (any DeviceStateProbing)? = nil,
        appListers: [DevicePlatform: any InstalledAppListing] = [:],
        actionStore: DeviceActionStore? = nil,
        promptCheckInterval: Duration = .seconds(6)
    ) {
        self.stateProbe = stateProbe
        self.appListers = appListers
        self.actionStore = actionStore
        self.promptCheckInterval = promptCheckInterval
    }
}

public actor DeviceFleetCoordinator {
    private struct ManualAutomationContext {
        var automaticLease: DeviceLease?
        var operationHold: DeviceOperationHold
        var devicePermit: DeviceOperationPermit
    }

    public let inventory: DeviceInventoryStore
    public let leaseManager: DeviceLeaseManager
    public let operationPool: DeviceOperationPool

    private let discovery: any DeviceDiscovering
    private let adapters: [DevicePlatform: any DeviceAdapting]
    private let artifactValidator: ArtifactValidator
    private let automationManager: (any AutomationSessionManaging)?
    private let androidWirelessBrowser: (any AndroidWirelessBrowsing)?
    private let androidWirelessConnector: (any AndroidWirelessConnecting)?
    private let services: DeviceFleetServices
    private let perDeviceOperationGate = PerDeviceOperationGate()
    private var stateChecks: [DeviceID: Date] = [:]
    private var runningStateChecks: Set<DeviceID> = []
    private var jobs: [UUID: FleetJob] = [:]
    private var jobTasks: [UUID: Task<Void, Never>] = [:]
    private var cancelledJobIDs: Set<UUID> = []
    private var interactions: [DeviceID: (owner: String, action: String)] = [:]
    private var automationPreparationGenerations: [DeviceID: UUID] = [:]
    private var isShuttingDown = false
    private var isShutdownComplete = false
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []
    private var activityObservers: [UUID: AsyncStream<Void>.Continuation] = [:]

    public init(
        inventory: DeviceInventoryStore,
        discovery: any DeviceDiscovering,
        adapters: [any DeviceAdapting],
        leaseManager: DeviceLeaseManager = DeviceLeaseManager(),
        operationPool: DeviceOperationPool = DeviceOperationPool(limit: 2),
        artifactValidator: ArtifactValidator = ArtifactValidator(),
        automationManager: (any AutomationSessionManaging)? = nil,
        services: DeviceFleetServices = DeviceFleetServices()
    ) {
        self.inventory = inventory
        self.discovery = discovery
        self.adapters = Dictionary(adapters.map { ($0.platform, $0) }, uniquingKeysWith: { _, newest in newest })
        self.leaseManager = leaseManager
        self.operationPool = operationPool
        self.artifactValidator = artifactValidator
        self.automationManager = automationManager
        self.services = services
        self.androidWirelessBrowser = nil
        self.androidWirelessConnector = nil
    }

    public init(
        inventory: DeviceInventoryStore,
        discovery: any DeviceDiscovering,
        adapters: [any DeviceAdapting],
        leaseManager: DeviceLeaseManager = DeviceLeaseManager(),
        operationPool: DeviceOperationPool = DeviceOperationPool(limit: 2),
        artifactValidator: ArtifactValidator = ArtifactValidator(),
        automationManager: (any AutomationSessionManaging)? = nil,
        androidWirelessBrowser: (any AndroidWirelessBrowsing)?,
        androidWirelessConnector: (any AndroidWirelessConnecting)?,
        services: DeviceFleetServices = DeviceFleetServices()
    ) {
        self.inventory = inventory
        self.discovery = discovery
        self.adapters = Dictionary(adapters.map { ($0.platform, $0) }, uniquingKeysWith: { _, newest in newest })
        self.leaseManager = leaseManager
        self.operationPool = operationPool
        self.artifactValidator = artifactValidator
        self.automationManager = automationManager
        self.services = services
        self.androidWirelessBrowser = androidWirelessBrowser
        self.androidWirelessConnector = androidWirelessConnector
    }

    /// Each observer receives its own bounded stream; updates never poll hardware.
    public func activityUpdates() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !isShuttingDown else { continuation.finish(); return stream }
        let id = UUID()
        activityObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeActivityObserver(id) }
        }
        return stream
    }

    private func removeActivityObserver(_ id: UUID) { activityObservers.removeValue(forKey: id) }

    private func publishActivityChange() {
        for observer in activityObservers.values { observer.yield(()) }
    }

    public func devices() async throws -> [FleetDevice] {
        await applyActivity(to: try await revalidateAutomationReadiness(in: inventory.devices()))
    }

    /// Reads saved inventory and coordinator activity without contacting devices.
    public func snapshotDevices() async throws -> [FleetDevice] {
        await applyActivity(to: try await inventory.devices())
    }

    private func applyActivity(to devices: [FleetDevice]) async -> [FleetDevice] {
        var result = devices
        let leases = Dictionary(uniqueKeysWithValues: await leaseManager.activeLeases().map { ($0.deviceID, $0) })
        for index in result.indices {
            result[index].activeOwner = interactions[result[index].id]?.owner ?? leases[result[index].id]?.owner
            if let interaction = interactions[result[index].id] {
                result[index].readiness = .interacting
                result[index].statusDetail = "\(interaction.owner): \(interaction.action)"
            } else if let lease = leases[result[index].id], result[index].readiness == .ready {
                result[index].readiness = .reserved
                result[index].statusDetail = "Reserved by \(lease.owner)"
            }
        }
        return result
    }

    @discardableResult
    public func discover() async throws -> [FleetDevice] {
        try ensureRunning()
        let discovered = try await discovery.discover()
        let reconciled = try await inventory.reconcile(discovered: discovered)
        let result = try await revalidateAutomationReadiness(in: reconciled)
        publishActivityChange()
        checkStatesInBackground(of: result)
        return result
    }

    /// Asks each paired device that hasn't answered lately, without holding up
    /// the list. Asking is also what makes a quiet iPhone or iPad reconnect.
    private func checkStatesInBackground(of devices: [FleetDevice]) {
        guard services.stateProbe != nil else { return }
        let now = Date()
        for device in devices where device.isPaired && interactions[device.id] == nil {
            guard device.platform == .apple || device.isReachable else { continue }
            let interval: TimeInterval = device.setupStage == .ready ? 60 : 20
            guard now.timeIntervalSince(stateChecks[device.id] ?? .distantPast) >= interval else { continue }
            Task { await self.checkState(of: device.id) }
        }
    }

    /// Agents ask for the list while the menu is closed, when nothing else keeps
    /// lock state, battery and on-screen questions up to date. Reads the devices
    /// that are here, at most every 15 seconds, and never waits long for one.
    func refreshStates(waitingAtMost limit: Duration = .seconds(3)) async {
        guard services.stateProbe != nil, let devices = try? await inventory.devices() else { return }
        let start = Date()
        let due = devices.filter {
            $0.isEnrolled && $0.isReachable && interactions[$0.id] == nil
                && start.timeIntervalSince(stateChecks[$0.id] ?? .distantPast) >= 15
        }.map(\.id)
        for deviceID in due { Task { await self.checkState(of: deviceID) } }
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline,
            due.contains(where: { runningStateChecks.contains($0) || (stateChecks[$0] ?? .distantPast) < start })
        {
            try? await Task.sleep(for: .milliseconds(25))
            if Task.isCancelled { return }
        }
    }

    /// Asks one device about itself and saves what it says.
    private func checkState(of deviceID: DeviceID) async {
        guard !isShuttingDown, let probe = services.stateProbe, !runningStateChecks.contains(deviceID),
            let asked = try? await inventory.device(id: deviceID)
        else { return }
        guard runningStateChecks.insert(deviceID).inserted else { return }
        defer { runningStateChecks.remove(deviceID) }
        stateChecks[deviceID] = Date()
        guard let answer = await probe.probe(asked), var device = try? await inventory.device(id: deviceID) else {
            return
        }
        let before = device
        device.apply(answer)
        guard device != before else { return }
        _ = try? await inventory.update(device)
        publishActivityChange()
    }

    /// Looks at one device again and says what it needs next. Safe to call every
    /// couple of seconds: it only looks at the platform in question.
    public func setupChecklist(deviceID: DeviceID) async throws -> DeviceSetupChecklist {
        try ensureRunning()
        guard let device = try await inventory.device(id: deviceID) else {
            throw DeviceFleetError.invalidDevice("Device \(deviceID.rawValue) was not found")
        }
        if interactions[deviceID] == nil {
            // An empty list is an answer: the last one has gone. A search that
            // failed, or can't look for one platform, says nothing.
            if let found = try? await discovery.discover(only: device.platform) {
                _ = try await inventory.reconcile(discovered: found, only: device.platform)
            }
            await checkState(of: deviceID)
        }
        guard let current = try await inventory.device(id: deviceID) else {
            throw DeviceFleetError.invalidDevice("Device \(deviceID.rawValue) was not found")
        }
        return DeviceSetupChecklist(device: current)
    }

    /// `setupChecklist`, plus the one step Fleet can do for itself: adding a
    /// device whose own steps are finished. Only for someone who asked to set it up.
    public func continueSetup(deviceID: DeviceID) async throws -> DeviceSetupChecklist {
        let checklist = try await setupChecklist(deviceID: deviceID)
        guard let device = try await inventory.device(id: deviceID), device.setupStage == .notAdded else {
            return checklist
        }
        return DeviceSetupChecklist(device: try await enroll(deviceID: deviceID))
    }

    public func installedApps(deviceID: DeviceID, readingNames: Bool = true) async throws -> [InstalledApp] {
        try ensureRunning()
        guard let device = try await inventory.device(id: deviceID), device.isEnrolled else {
            throw DeviceFleetError.invalidDevice("Set up the device before listing its apps")
        }
        guard device.isReachable else { throw DeviceFleetError.invalidDevice("\(device.name) isn’t here right now") }
        guard let lister = services.appListers[device.platform] else {
            throw DeviceFleetError.transport("Listing apps isn’t available")
        }
        do {
            return try await lister.apps(on: device, readingNames: readingNames)
        } catch {
            throw explained(error, on: device)
        }
    }

    public func actions(deviceID: DeviceID? = nil) async throws -> [DeviceAction] {
        let all = try await services.actionStore?.actions() ?? []
        return deviceID.map { id in all.filter { $0.deviceID == id } } ?? all
    }

    public func addAction(deviceID: DeviceID, appIdentifier: String, appName: String) async throws -> DeviceAction {
        try ensureRunning()
        let appIdentifier = appIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let appName = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let store = services.actionStore else {
            throw DeviceFleetError.transport("Saving actions isn’t available")
        }
        guard let device = try await inventory.device(id: deviceID), device.isEnrolled else {
            throw DeviceFleetError.invalidDevice("Set up the device before giving it an action")
        }
        try FleetValidation.validate(.launchApp(applicationIdentifier: appIdentifier), for: device)
        let action = try await store.add(
            DeviceAction(
                deviceID: deviceID, appIdentifier: appIdentifier,
                appName: appName.isEmpty ? appIdentifier : String(appName.prefix(80))))
        publishActivityChange()
        return action
    }

    public func removeAction(id: UUID) async throws {
        guard let store = services.actionStore else {
            throw DeviceFleetError.transport("Saving actions isn’t available")
        }
        try await store.remove(id: id)
        publishActivityChange()
    }

    public func runAction(id: UUID, owner: String, leases: [LeaseReference] = []) async throws -> FleetJob {
        guard let action = try await actions().first(where: { $0.id == id }) else {
            throw DeviceFleetError.invalidDevice("That action no longer exists")
        }
        return try await submit(
            FleetJobRequest(target: .devices([action.deviceID]), command: action.command, owner: owner, leases: leases))
    }

    /// Swaps a tool's wording for the thing a person needs to do, when that's what it means.
    private func explained(_ error: any Error, on device: FleetDevice) -> any Error {
        guard case let .commandFailed(_, _, message)? = error as? DeviceFleetError,
            let need = AutomationFailureClassifier.deviceNeed(in: message)
        else { return error }
        return DeviceFleetError.deviceNeeds(
            need, device: device.name, detail: AutomationFailureClassifier.tail(of: message, limit: 400))
    }

    /// Returns currently advertised Android Wireless debugging services. This
    /// operation is read-only and never resolves or connects a candidate.
    public func browseAndroidWirelessDevices() async throws -> [AndroidWirelessCandidate] {
        try ensureRunning()
        guard let androidWirelessBrowser else {
            throw DeviceFleetError.transport("Android wireless device search is unavailable")
        }
        return try await androidWirelessBrowser.browse()
    }

    /// Connects exactly one user-selected service, then refreshes discovery and
    /// returns the device only when its stable identity matches the advertisement.
    public func connectAndroidWirelessDevice(
        _ candidate: AndroidWirelessCandidate
    ) async throws -> FleetDevice {
        try ensureRunning()
        guard let androidWirelessConnector else {
            throw DeviceFleetError.transport("Android wireless connection is unavailable")
        }
        let expectedID = try await androidWirelessConnector.connect(candidate)
        try ensureRunning()
        let discovered = try await discover()
        guard let device = discovered.first(where: { $0.id == expectedID && $0.isReachable }) else {
            throw DeviceFleetError.invalidDevice(
                "The connected Android device did not match the selected wireless service. Search again and choose the device once more."
            )
        }
        return device
    }

    public func enroll(
        deviceID: DeviceID,
        automationReady: Bool = false,
        validatedControls: Set<DeviceCapability> = []
    ) async throws -> FleetDevice {
        try ensureRunning()
        guard var device = try await inventory.device(id: deviceID) else {
            throw DeviceFleetError.invalidDevice("Device \(deviceID.rawValue) was not found")
        }
        device.isEnrolled = true
        device.isAutomationReady = automationReady
        let allowedControls: Set<DeviceCapability> = [.lock, .unlock, .restart, .shutdown]
        guard validatedControls.isSubset(of: allowedControls) else {
            throw DeviceFleetError.invalidDevice(
                "Only lock, unlock, restart, and shutdown can be marked as validated controls")
        }
        if device.platform == .apple, validatedControls.contains(.shutdown) {
            throw DeviceFleetError.unsupportedCapability(.shutdown, device: device.id)
        }
        device.capabilities.formUnion(validatedControls)
        device.recomputeReadiness()
        _ = try await inventory.update(device)
        publishActivityChange()
        return device
    }

    /// Compatibility entry point for UI clients that expose one power-action
    /// validation toggle. `true` enables restart only; shutdown always requires
    /// granular, device-specific validation through the set-based overload.
    public func enroll(
        deviceID: DeviceID,
        automationReady: Bool,
        validatedPowerActions: Bool
    ) async throws -> FleetDevice {
        try await enroll(
            deviceID: deviceID,
            automationReady: automationReady,
            validatedControls: validatedPowerActions ? [.restart] : []
        )
    }

    public func prepareAutomation(deviceID: DeviceID) async throws -> FleetDevice {
        let context = try await beginManualAutomationLifecycle(
            deviceID: deviceID,
            action: "Starting automation"
        )
        do {
            let device = try await prepareAutomationWithinOperation(deviceID: deviceID)
            await finishOperation(
                deviceID: deviceID,
                owner: "menu",
                automaticLease: context.automaticLease,
                operationHold: context.operationHold,
                devicePermit: context.devicePermit
            )
            return device
        } catch {
            await finishOperation(
                deviceID: deviceID,
                owner: "menu",
                automaticLease: context.automaticLease,
                operationHold: context.operationHold,
                devicePermit: context.devicePermit
            )
            throw error
        }
    }

    private func prepareAutomationWithinOperation(deviceID: DeviceID, jobID: UUID? = nil) async throws -> FleetDevice {
        try ensureRunning()
        guard let automationManager else {
            throw DeviceFleetError.macFault(.helperMissing, detail: "Build WebDriverAgent with Xcode to add it")
        }
        guard let device = try await inventory.device(id: deviceID), device.isEnrolled else {
            throw DeviceFleetError.invalidDevice("Enroll the device before preparing automation")
        }
        guard !device.isOlderApple else { throw DeviceFleetError.tooOld(device.tooOldReason) }
        guard device.isReachable else {
            throw DeviceFleetError.invalidDevice("\(device.name) is offline")
        }
        guard device.isPaired else {
            throw DeviceFleetError.invalidDevice("Pair \(device.name) with this Mac before starting automation")
        }
        guard device.isDeveloperModeEnabled else {
            throw DeviceFleetError.invalidDevice("Enable Developer Mode on \(device.name) before starting automation")
        }
        try ensureRunning()
        let generation = UUID()
        automationPreparationGenerations[deviceID] = generation
        do {
            do {
                let promptWatch = Task { await self.watchPreparation(deviceID: deviceID, jobID: jobID) }
                defer { promptWatch.cancel() }
                _ = try await automationManager.prepare(device: device)
            } catch {
                await setPrompt(nil, jobID: jobID, deviceID: deviceID)
                throw error
            }
            await setPrompt(nil, jobID: jobID, deviceID: deviceID)
            try ensureCurrentAutomationPreparation(generation, deviceID: deviceID)
            guard await automationManager.probe(deviceID: deviceID) else {
                throw DeviceFleetError.transport(
                    "Full control started on \(device.name), but the device then stopped answering"
                )
            }
            try ensureCurrentAutomationPreparation(generation, deviceID: deviceID)
            let ready = try await setAutomationReady(true, deviceID: deviceID)
            try ensureCurrentAutomationPreparation(generation, deviceID: deviceID)
            automationPreparationGenerations.removeValue(forKey: deviceID)
            return ready
        } catch {
            if automationPreparationGenerations[deviceID] == generation {
                await automationManager.stop(deviceID: deviceID)
                if automationPreparationGenerations[deviceID] == generation {
                    await invalidateAutomationReadiness(
                        deviceID: deviceID,
                        issue: isCancellation(error) ? nil : AutomationIssue(error)
                    )
                    if automationPreparationGenerations[deviceID] == generation {
                        automationPreparationGenerations.removeValue(forKey: deviceID)
                    }
                }
            }
            throw error
        }
    }

    public func stopAutomation(deviceID: DeviceID) async throws -> FleetDevice {
        let context = try await beginManualAutomationLifecycle(
            deviceID: deviceID,
            action: "Stopping automation"
        )
        do {
            automationPreparationGenerations.removeValue(forKey: deviceID)
            await automationManager?.stop(deviceID: deviceID)
            let device = try await setAutomationReady(false, deviceID: deviceID)
            await finishOperation(
                deviceID: deviceID,
                owner: "menu",
                automaticLease: context.automaticLease,
                operationHold: context.operationHold,
                devicePermit: context.devicePermit
            )
            return device
        } catch {
            await finishOperation(
                deviceID: deviceID,
                owner: "menu",
                automaticLease: context.automaticLease,
                operationHold: context.operationHold,
                devicePermit: context.devicePermit
            )
            throw error
        }
    }

    public func stopAllAutomation() async {
        automationPreparationGenerations.removeAll()
        await automationManager?.stopAll()
    }

    /// Cancels every active job and returns only after every per-device result
    /// has reached a terminal state.
    public func cancelAllJobs() async {
        let activeIDs = jobs.values
            .filter { !Self.isTerminal($0.status) }
            .map(\.id)
        for id in activeIDs { try? cancelJob(id: id) }
        let tasks = activeIDs.compactMap { jobTasks[$0] }
        for task in tasks { await task.value }
    }

    /// Performs the coordinator-owned quit sequence. Once this returns no job
    /// can still be using an adapter and all owned automation helpers are stopped.
    public func shutdown() async {
        if isShuttingDown {
            guard !isShutdownComplete else { return }
            await withCheckedContinuation { shutdownWaiters.append($0) }
            return
        }
        isShuttingDown = true
        await leaseManager.beginShutdown()
        await cancelAllJobs()
        _ = await leaseManager.revokeAllLeases()
        await stopAllAutomation()
        isShutdownComplete = true
        for observer in activityObservers.values { observer.finish() }
        activityObservers.removeAll()
        let waiters = shutdownWaiters
        shutdownWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    public func setAutomationReady(_ ready: Bool, deviceID: DeviceID) async throws -> FleetDevice {
        try ensureRunning()
        guard var device = try await inventory.device(id: deviceID) else {
            throw DeviceFleetError.invalidDevice("Device \(deviceID.rawValue) was not found")
        }
        device.isAutomationReady = ready
        device.automationIssue = nil
        device.recomputeReadiness()
        _ = try await inventory.update(device)
        publishActivityChange()
        return device
    }

    public func updateAlias(_ alias: String, deviceID: DeviceID) async throws -> FleetDevice {
        try ensureRunning()
        let value = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw DeviceFleetError.invalidDevice("Device name cannot be empty") }
        guard var device = try await inventory.device(id: deviceID) else {
            throw DeviceFleetError.invalidDevice("Device \(deviceID.rawValue) was not found")
        }
        if device.discoveredName == nil, device.customName == nil { device.discoveredName = device.name }
        device.customName = value
        device.name = value
        _ = try await inventory.update(device)
        publishActivityChange()
        return device
    }

    public func resetAlias(deviceID: DeviceID) async throws -> FleetDevice {
        try ensureRunning()
        guard var device = try await inventory.device(id: deviceID) else {
            throw DeviceFleetError.invalidDevice("Device \(deviceID.rawValue) was not found")
        }
        guard let original = device.discoveredName, !original.isEmpty else {
            throw DeviceFleetError.invalidDevice("Reconnect and refresh this device before resetting its name")
        }
        device.customName = nil
        device.name = original
        _ = try await inventory.update(device)
        publishActivityChange()
        return device
    }

    public func forget(deviceID: DeviceID) async throws {
        try ensureRunning()
        if let lease = await leaseManager.activeLeases().first(where: { $0.deviceID == deviceID }) {
            throw DeviceFleetError.leaseConflict(device: deviceID, owner: lease.owner)
        }
        try await inventory.remove(id: deviceID)
        publishActivityChange()
    }

    public func acquire(
        deviceID: DeviceID, owner: String, ttl: TimeInterval = DeviceLeaseManager.defaultTTL
    ) async throws -> DeviceLease {
        try ensureRunning()
        guard let device = try await inventory.device(id: deviceID), device.isEnrolled else {
            throw DeviceFleetError.invalidDevice("Enroll the device before reserving it")
        }
        return try await leaseManager.acquire(deviceID: deviceID, owner: owner, ttl: ttl)
    }

    public func heartbeat(
        sessionID: UUID, owner: String, ttl: TimeInterval = DeviceLeaseManager.defaultTTL
    ) async throws -> DeviceLease {
        try await leaseManager.heartbeat(sessionID: sessionID, owner: owner, ttl: ttl)
    }

    public func release(sessionID: UUID, owner: String) async throws {
        try await leaseManager.release(sessionID: sessionID, owner: owner)
    }

    @discardableResult
    public func submit(_ request: FleetJobRequest) async throws -> FleetJob {
        try ensureRunning()
        var normalizedRequest = request
        if case let .openURL(value) = normalizedRequest.command {
            normalizedRequest.command = .openURL(try FleetValidation.deviceReachableURL(value).absoluteString)
        }
        guard !normalizedRequest.owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeviceFleetError.invalidDevice("A job owner is required")
        }
        let targets = try await resolve(normalizedRequest.target)
        let job = FleetJob(
            request: normalizedRequest,
            results: targets.map { DeviceOperationResult(deviceID: $0) }
        )
        jobs[job.id] = job
        publishActivityChange()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(jobID: job.id, deviceIDs: targets)
        }
        jobTasks[job.id] = task
        return job
    }

    public func job(id: UUID) throws -> FleetJob {
        guard let job = jobs[id] else { throw DeviceFleetError.jobNotFound(id) }
        return job
    }

    public func cancelJob(id: UUID) throws {
        guard let job = jobs[id] else { throw DeviceFleetError.jobNotFound(id) }
        guard !Self.isTerminal(job.status) else { return }
        cancelledJobIDs.insert(id)
        jobTasks[id]?.cancel()
        publishActivityChange()
    }

    private func resolve(_ target: FleetTarget) async throws -> [DeviceID] {
        switch target {
        case let .devices(ids):
            return Array(Set(ids)).sorted()
        case let .group(group):
            let devices = try await inventory.devices().filter(\.isEnrolled)
            switch group {
            case .allPhones: return devices.filter { $0.formFactor == .phone }.map(\.id)
            case .allAppleDevices: return devices.filter { $0.platform == .apple }.map(\.id)
            case .allAndroidDevices: return devices.filter { $0.platform == .android }.map(\.id)
            case .allDevices: return devices.map(\.id)
            }
        }
    }

    private func run(jobID: UUID, deviceIDs: [DeviceID]) async {
        guard var job = jobs[jobID] else { return }
        job.status = .running
        jobs[jobID] = job
        publishActivityChange()

        await withTaskGroup(of: DeviceOperationResult.self) { group in
            for deviceID in deviceIDs {
                group.addTask { [weak self] in
                    guard let self else {
                        return DeviceOperationResult(
                            deviceID: deviceID, status: .failed, errorMessage: "Coordinator stopped")
                    }
                    return await self.runOperation(jobID: jobID, deviceID: deviceID)
                }
            }
            for await result in group {
                guard var current = jobs[jobID] else { continue }
                if let index = current.results.firstIndex(where: { $0.deviceID == result.deviceID }) {
                    current.results[index] = result
                    jobs[jobID] = current
                    publishActivityChange()
                }
            }
        }

        guard var finished = jobs[jobID] else { return }
        if cancelledJobIDs.contains(jobID) || Task.isCancelled {
            finished.status = .cancelled
        } else {
            let succeeded = finished.results.filter { $0.status == .succeeded }.count
            finished.status = succeeded > 0 || finished.results.isEmpty ? .completed : .failed
        }
        finished.finishedAt = Date()
        jobs[jobID] = finished
        publishActivityChange()
        cancelledJobIDs.remove(jobID)
        jobTasks.removeValue(forKey: jobID)
    }

    private func runOperation(jobID: UUID, deviceID: DeviceID) async -> DeviceOperationResult {
        let started = Date()
        let devicePermit: DeviceOperationPermit
        do {
            devicePermit = try await perDeviceOperationGate.acquire(deviceID: deviceID)
        } catch {
            return cancelledResult(deviceID: deviceID, startedAt: started)
        }

        do {
            try await operationPool.acquire()
        } catch {
            await perDeviceOperationGate.release(devicePermit)
            return cancelledResult(deviceID: deviceID, startedAt: started)
        }
        if Task.isCancelled {
            await operationPool.release()
            await perDeviceOperationGate.release(devicePermit)
            return cancelledResult(deviceID: deviceID, startedAt: started)
        }

        guard let request = jobs[jobID]?.request else {
            await operationPool.release()
            await perDeviceOperationGate.release(devicePermit)
            return DeviceOperationResult(
                deviceID: deviceID, status: .failed, errorMessage: "Job disappeared", startedAt: started,
                finishedAt: Date())
        }

        var automaticLease: DeviceLease?
        var operationHold: DeviceOperationHold?
        do {
            guard var device = try await inventory.device(id: deviceID) else {
                throw DeviceFleetError.invalidDevice("Device \(deviceID.rawValue) was not found")
            }
            guard device.isEnrolled else { throw DeviceFleetError.invalidDevice("\(device.name) is not enrolled") }
            let command = FleetValidation.commandForTarget(
                request.command, device: device, multipleTargets: (jobs[jobID]?.results.count ?? 0) > 1)
            try FleetValidation.validate(command, for: device)
            if case let .installApp(artifact) = request.command {
                try await artifactValidator.validate(artifact, for: device)
            }
            guard let adapter = adapters[device.platform] else {
                throw DeviceFleetError.invalidDevice("No adapter is configured for \(device.platform.rawValue)")
            }

            try Task.checkCancellation()
            let sessionID: UUID
            if let reference = request.leases.first(where: { $0.deviceID == deviceID }) {
                let lease = try await leaseManager.validate(
                    sessionID: reference.sessionID, deviceID: deviceID, owner: request.owner)
                sessionID = lease.id
            } else {
                automaticLease = try await leaseManager.acquire(
                    deviceID: deviceID, owner: request.owner, ttl: request.oneShotLeaseTTL)
                sessionID = automaticLease!.id
            }
            operationHold = try await leaseManager.beginOperation(
                deviceID: deviceID,
                owner: request.owner,
                sessionID: sessionID
            )
            try Task.checkCancellation()
            let needsAutomation =
                request.command.requiresAutomation(on: device.platform)
                && !device.isAutomationReady
            interactions[deviceID] = (
                request.owner,
                needsAutomation
                    ? "Starting automation for \(request.command.activityDescription.lowercased()); this takes a minute or two"
                    : request.command.activityDescription
            )
            setResultStatus(jobID: jobID, deviceID: deviceID, status: .running, at: started)

            if needsAutomation {
                do {
                    device = try await prepareAutomationWithinOperation(deviceID: deviceID, jobID: jobID)
                } catch is CancellationError {
                    throw CancellationError()
                } catch DeviceFleetError.cancelled {
                    throw CancellationError()
                } catch {
                    // A named cause already says whose fault it is. Anything
                    // else goes through as it came, with no advice attached.
                    switch error as? DeviceFleetError {
                    case .macFault, .deviceNeeds, .invalidDevice: throw error
                    default:
                        throw DeviceFleetError.transport(
                            "Full control didn’t start on \(device.name). The error was: \(error.localizedDescription)")
                    }
                }
                try Task.checkCancellation()
                interactions[deviceID] = (request.owner, request.command.activityDescription)
                publishActivityChange()
            }

            let output: DeviceCommandOutput
            do {
                let promptWatch = Task { await self.watchForPrompt(jobID: jobID, device: device, command: command) }
                defer { promptWatch.cancel() }
                output = try await adapter.execute(command, on: device)
                try Task.checkCancellation()
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                await noteCommandFailure(deviceID: deviceID, command: request.command)
                throw explained(error, on: device)
            }
            await finishOperation(
                deviceID: deviceID,
                owner: request.owner,
                automaticLease: automaticLease,
                operationHold: operationHold,
                devicePermit: devicePermit
            )
            return DeviceOperationResult(
                deviceID: deviceID, status: .succeeded, output: output, startedAt: started, finishedAt: Date())
        } catch is CancellationError {
            await finishOperation(
                deviceID: deviceID,
                owner: request.owner,
                automaticLease: automaticLease,
                operationHold: operationHold,
                devicePermit: devicePermit
            )
            return cancelledResult(deviceID: deviceID, startedAt: started)
        } catch {
            await finishOperation(
                deviceID: deviceID,
                owner: request.owner,
                automaticLease: automaticLease,
                operationHold: operationHold,
                devicePermit: devicePermit
            )
            return DeviceOperationResult(
                deviceID: deviceID, status: .failed, errorMessage: error.localizedDescription,
                errorCode: (error as? DeviceFleetError)?.code, startedAt: started, finishedAt: Date())
        }
    }

    private func finishOperation(
        deviceID: DeviceID,
        owner: String,
        automaticLease: DeviceLease?,
        operationHold: DeviceOperationHold?,
        devicePermit: DeviceOperationPermit
    ) async {
        interactions.removeValue(forKey: deviceID)
        await setPrompt(nil, jobID: nil, deviceID: deviceID)
        if let lease = automaticLease {
            try? await leaseManager.release(sessionID: lease.id, owner: owner)
        }
        if let operationHold { await leaseManager.endOperation(operationHold) }
        await operationPool.release()
        await perDeviceOperationGate.release(devicePermit)
        publishActivityChange()
    }

    private func beginManualAutomationLifecycle(
        deviceID: DeviceID,
        action: String
    ) async throws -> ManualAutomationContext {
        try ensureRunning()
        guard let device = try await inventory.device(id: deviceID), device.isEnrolled else {
            throw DeviceFleetError.invalidDevice("Enroll the device before changing automation")
        }

        let devicePermit = try await perDeviceOperationGate.acquire(deviceID: deviceID)
        do {
            try await operationPool.acquire()
        } catch {
            await perDeviceOperationGate.release(devicePermit)
            throw error
        }

        var automaticLease: DeviceLease?
        do {
            try Task.checkCancellation()
            let sessionID: UUID
            if let menuLease = await leaseManager.activeLeases().first(where: {
                $0.deviceID == deviceID && $0.owner == "menu"
            }) {
                let lease = try await leaseManager.validate(
                    sessionID: menuLease.id,
                    deviceID: deviceID,
                    owner: "menu"
                )
                sessionID = lease.id
            } else {
                automaticLease = try await leaseManager.acquire(
                    deviceID: deviceID,
                    owner: "menu",
                    ttl: DeviceLeaseManager.defaultTTL
                )
                sessionID = automaticLease!.id
            }
            let operationHold = try await leaseManager.beginOperation(
                deviceID: deviceID,
                owner: "menu",
                sessionID: sessionID
            )
            interactions[deviceID] = ("menu", action)
            publishActivityChange()
            return ManualAutomationContext(
                automaticLease: automaticLease,
                operationHold: operationHold,
                devicePermit: devicePermit
            )
        } catch {
            if let automaticLease {
                try? await leaseManager.release(sessionID: automaticLease.id, owner: "menu")
            }
            await operationPool.release()
            await perDeviceOperationGate.release(devicePermit)
            throw error
        }
    }

    /// One failed command says nothing about the whole device. The only thing
    /// worth checking is whether full control itself went away.
    private func noteCommandFailure(deviceID: DeviceID, command: DeviceCommand) async {
        guard let device = try? await inventory.device(id: deviceID), device.isAutomationReady,
            command.requiresAutomation(on: device.platform),
            await automationManager?.probe(deviceID: deviceID) != true
        else { return }
        automationPreparationGenerations.removeValue(forKey: deviceID)
        await automationManager?.stop(deviceID: deviceID)
        await invalidateAutomationReadiness(deviceID: deviceID, issue: .stopped)
    }

    /// Reports a question on the device's screen while a job waits behind it.
    private func watchForPrompt(jobID: UUID, device: FleetDevice, command: DeviceCommand) async {
        let started = ContinuousClock.now
        // Without full control Fleet can't see an iPhone's screen, so the best
        // it can do is say that something which is normally quick isn't.
        let canSeeScreen = device.platform == .android || device.isAutomationReady
        while !Task.isCancelled {
            guard (try? await Task.sleep(for: services.promptCheckInterval)) != nil else { break }
            var prompt: DevicePrompt?
            if canSeeScreen {
                prompt = await services.stateProbe?.probe(device)?.prompt
            } else if started.duration(to: .now) > services.promptCheckInterval * 10 {
                prompt = DevicePrompt(
                    message: "Taking longer than usual. Check \(device.name) for a question", isConfirmed: false)
            }
            guard !Task.isCancelled else { break }
            await setPrompt(prompt, jobID: jobID, deviceID: device.id)
        }
    }

    /// Says so while full control is held up by a question on the device.
    private func watchPreparation(deviceID: DeviceID, jobID: UUID?) async {
        while !Task.isCancelled {
            guard (try? await Task.sleep(for: .milliseconds(500))) != nil else { return }
            guard let prompt = await automationManager?.waitingOn(deviceID: deviceID), !Task.isCancelled else {
                continue
            }
            await setPrompt(prompt, jobID: jobID, deviceID: deviceID)
        }
    }

    private func setPrompt(_ prompt: DevicePrompt?, jobID: UUID?, deviceID: DeviceID) async {
        if let jobID, var job = jobs[jobID],
            let index = job.results.firstIndex(where: { $0.deviceID == deviceID && $0.status == .running }),
            job.results[index].waitingOn != prompt
        {
            job.results[index].waitingOn = prompt
            jobs[jobID] = job
        }
        guard var device = try? await inventory.device(id: deviceID), device.liveState?.prompt != prompt else { return }
        var state = device.liveState ?? DeviceLiveState(isHere: true)
        state.prompt = prompt
        device.liveState = state
        _ = try? await inventory.update(device)
        publishActivityChange()
    }

    private func invalidateAutomationReadiness(
        deviceID: DeviceID,
        issue: AutomationIssue? = nil
    ) async {
        guard var device = try? await inventory.device(id: deviceID) else { return }
        device.isAutomationReady = false
        device.automationIssue = issue
        device.recomputeReadiness()
        _ = try? await inventory.update(device)
    }

    private func revalidateAutomationReadiness(in devices: [FleetDevice]) async throws -> [FleetDevice] {
        var result = devices
        for index in result.indices where result[index].isAutomationReady {
            let deviceID = result[index].id
            guard interactions[deviceID] == nil,
                let probePermit = await perDeviceOperationGate.tryAcquire(deviceID: deviceID)
            else { continue }
            let healthy = await automationManager?.probe(deviceID: deviceID) ?? false
            await perDeviceOperationGate.release(probePermit)
            guard !healthy else { continue }
            result[index].isAutomationReady = false
            result[index].automationIssue = result[index].isReachable ? .stopped : nil
            result[index].recomputeReadiness()
            _ = try await inventory.update(result[index])
        }
        return result
    }

    private func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        guard let fleetError = error as? DeviceFleetError else { return false }
        if case .cancelled = fleetError { return true }
        return false
    }

    private func cancelledResult(deviceID: DeviceID, startedAt: Date) -> DeviceOperationResult {
        DeviceOperationResult(
            deviceID: deviceID,
            status: .cancelled,
            errorMessage: DeviceFleetError.cancelled.localizedDescription,
            startedAt: startedAt,
            finishedAt: Date()
        )
    }

    private static func isTerminal(_ status: FleetJobStatus) -> Bool {
        [.completed, .failed, .cancelled].contains(status)
    }

    private func ensureCurrentAutomationPreparation(_ generation: UUID, deviceID: DeviceID) throws {
        try Task.checkCancellation()
        try ensureRunning()
        guard automationPreparationGenerations[deviceID] == generation else {
            throw DeviceFleetError.cancelled
        }
    }

    private func ensureRunning() throws {
        guard !isShuttingDown else {
            throw DeviceFleetError.transport("The device coordinator is shutting down")
        }
    }

    private func setResultStatus(jobID: UUID, deviceID: DeviceID, status: DeviceOperationStatus, at date: Date) {
        guard var job = jobs[jobID], let index = job.results.firstIndex(where: { $0.deviceID == deviceID }) else {
            return
        }
        job.results[index].status = status
        job.results[index].startedAt = date
        jobs[jobID] = job
        publishActivityChange()
    }
}
