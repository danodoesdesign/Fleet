import Foundation

public protocol FleetClock: Sendable {
    func now() async -> Date
}

public struct SystemFleetClock: FleetClock {
    public init() {}
    public func now() async -> Date { Date() }
}

public struct DeviceLease: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let deviceID: DeviceID
    public let owner: String
    public let acquiredAt: Date
    public var lastHeartbeatAt: Date
    public var expiresAt: Date

    public init(id: UUID = UUID(), deviceID: DeviceID, owner: String, acquiredAt: Date, expiresAt: Date) {
        self.id = id
        self.deviceID = deviceID
        self.owner = owner
        self.acquiredAt = acquiredAt
        self.lastHeartbeatAt = acquiredAt
        self.expiresAt = expiresAt
    }
}

public struct DeviceOperationHold: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let deviceID: DeviceID
    public let owner: String
    public let sessionID: UUID

    public init(id: UUID = UUID(), deviceID: DeviceID, owner: String, sessionID: UUID) {
        self.id = id
        self.deviceID = deviceID
        self.owner = owner
        self.sessionID = sessionID
    }
}

public actor DeviceLeaseManager {
    public static let defaultTTL: TimeInterval = 60

    private let clock: any FleetClock
    private var leasesByDevice: [DeviceID: DeviceLease] = [:]
    private var deviceBySession: [UUID: DeviceID] = [:]
    private var operationHolds: [DeviceID: DeviceOperationHold] = [:]
    private var acceptsAcquisitions = true

    public init(clock: any FleetClock = SystemFleetClock()) {
        self.clock = clock
    }

    public func acquire(deviceID: DeviceID, owner: String, ttl: TimeInterval = defaultTTL) async throws -> DeviceLease {
        guard acceptsAcquisitions else {
            throw DeviceFleetError.transport("The device coordinator is shutting down")
        }
        guard !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeviceFleetError.invalidDevice("A lease owner is required")
        }
        guard ttl > 0 else { throw DeviceFleetError.invalidDevice("Lease TTL must be greater than zero") }
        let now = await clock.now()
        _ = purgeExpired(at: now)
        if let hold = operationHolds[deviceID] {
            throw DeviceFleetError.leaseConflict(device: deviceID, owner: hold.owner)
        }
        if let existing = leasesByDevice[deviceID] {
            throw DeviceFleetError.leaseConflict(device: deviceID, owner: existing.owner)
        }
        let lease = DeviceLease(
            deviceID: deviceID, owner: owner, acquiredAt: now, expiresAt: now.addingTimeInterval(ttl))
        leasesByDevice[deviceID] = lease
        deviceBySession[lease.id] = deviceID
        return lease
    }

    public func heartbeat(sessionID: UUID, owner: String, ttl: TimeInterval = defaultTTL) async throws -> DeviceLease {
        guard ttl > 0 else { throw DeviceFleetError.invalidDevice("Lease TTL must be greater than zero") }
        let now = await clock.now()
        _ = purgeExpired(at: now)
        guard let deviceID = deviceBySession[sessionID], var lease = leasesByDevice[deviceID] else {
            throw DeviceFleetError.leaseNotFound(sessionID.uuidString)
        }
        guard lease.owner == owner else { throw DeviceFleetError.leaseOwnerMismatch }
        lease.lastHeartbeatAt = now
        lease.expiresAt = now.addingTimeInterval(ttl)
        leasesByDevice[deviceID] = lease
        return lease
    }

    public func release(sessionID: UUID, owner: String) async throws {
        let now = await clock.now()
        _ = purgeExpired(at: now)
        guard let deviceID = deviceBySession[sessionID], let lease = leasesByDevice[deviceID] else {
            throw DeviceFleetError.leaseNotFound(sessionID.uuidString)
        }
        guard lease.owner == owner else { throw DeviceFleetError.leaseOwnerMismatch }
        leasesByDevice.removeValue(forKey: deviceID)
        deviceBySession.removeValue(forKey: sessionID)
    }

    public func validate(sessionID: UUID, deviceID: DeviceID, owner: String) async throws -> DeviceLease {
        let now = await clock.now()
        _ = purgeExpired(at: now)
        guard let lease = leasesByDevice[deviceID], lease.id == sessionID else {
            throw DeviceFleetError.leaseNotFound(sessionID.uuidString)
        }
        guard lease.owner == owner else { throw DeviceFleetError.leaseOwnerMismatch }
        return lease
    }

    public func beginOperation(
        deviceID: DeviceID,
        owner: String,
        sessionID: UUID
    ) async throws -> DeviceOperationHold {
        let now = await clock.now()
        _ = purgeExpired(at: now)
        guard let lease = leasesByDevice[deviceID], lease.id == sessionID else {
            throw DeviceFleetError.leaseNotFound(sessionID.uuidString)
        }
        guard lease.owner == owner else { throw DeviceFleetError.leaseOwnerMismatch }
        if let existing = operationHolds[deviceID] {
            throw DeviceFleetError.leaseConflict(device: deviceID, owner: existing.owner)
        }
        let hold = DeviceOperationHold(
            deviceID: deviceID,
            owner: owner,
            sessionID: sessionID
        )
        operationHolds[deviceID] = hold
        return hold
    }

    public func endOperation(_ hold: DeviceOperationHold) {
        guard operationHolds[hold.deviceID]?.id == hold.id else { return }
        operationHolds.removeValue(forKey: hold.deviceID)
    }

    public func beginShutdown() {
        acceptsAcquisitions = false
    }

    @discardableResult
    public func revokeAllLeases() -> [DeviceLease] {
        let revoked = Array(leasesByDevice.values)
        leasesByDevice.removeAll()
        deviceBySession.removeAll()
        return revoked
    }

    public func activeLeases() async -> [DeviceLease] {
        let now = await clock.now()
        _ = purgeExpired(at: now)
        return leasesByDevice.values.sorted { $0.acquiredAt < $1.acquiredAt }
    }

    @discardableResult
    public func expireLeases() async -> [DeviceLease] {
        purgeExpired(at: await clock.now())
    }

    private func purgeExpired(at date: Date) -> [DeviceLease] {
        let expired = leasesByDevice.values.filter { $0.expiresAt <= date }
        for lease in expired {
            leasesByDevice.removeValue(forKey: lease.deviceID)
            deviceBySession.removeValue(forKey: lease.id)
        }
        return expired
    }
}

struct DeviceOperationPermit: Sendable {
    let id: UUID
    let deviceID: DeviceID
}

actor PerDeviceOperationGate {
    private struct Waiter {
        var permit: DeviceOperationPermit
        var continuation: CheckedContinuation<Bool, Never>
    }

    private var active: [DeviceID: DeviceOperationPermit] = [:]
    private var waiters: [DeviceID: [Waiter]] = [:]

    func acquire(deviceID: DeviceID) async throws -> DeviceOperationPermit {
        let permit = DeviceOperationPermit(id: UUID(), deviceID: deviceID)
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enqueue(permit: permit, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(permit: permit) }
        }
        guard acquired else { throw CancellationError() }
        if Task.isCancelled {
            release(permit)
            throw CancellationError()
        }
        return permit
    }

    /// Takes the device only when no operation or status probe currently owns
    /// it. Routine health checks use this to skip busy devices without queuing
    /// behind a potentially long adapter command.
    func tryAcquire(deviceID: DeviceID) -> DeviceOperationPermit? {
        guard active[deviceID] == nil else { return nil }
        let permit = DeviceOperationPermit(id: UUID(), deviceID: deviceID)
        active[deviceID] = permit
        return permit
    }

    func release(_ permit: DeviceOperationPermit) {
        guard active[permit.deviceID]?.id == permit.id else { return }
        if var queue = waiters[permit.deviceID], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[permit.deviceID] = queue.isEmpty ? nil : queue
            active[permit.deviceID] = next.permit
            next.continuation.resume(returning: true)
        } else {
            active.removeValue(forKey: permit.deviceID)
        }
    }

    private func enqueue(
        permit: DeviceOperationPermit,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        if active[permit.deviceID] == nil {
            active[permit.deviceID] = permit
            continuation.resume(returning: true)
        } else {
            waiters[permit.deviceID, default: []].append(
                Waiter(permit: permit, continuation: continuation)
            )
        }
    }

    private func cancelWaiter(permit: DeviceOperationPermit) {
        guard var queue = waiters[permit.deviceID],
            let index = queue.firstIndex(where: { $0.permit.id == permit.id })
        else { return }
        let waiter = queue.remove(at: index)
        waiters[permit.deviceID] = queue.isEmpty ? nil : queue
        waiter.continuation.resume(returning: false)
    }
}

public actor DeviceOperationPool {
    public let limit: Int
    private var available: Int
    private struct Waiter {
        var id: UUID
        var continuation: CheckedContinuation<Bool, Never>
    }
    private var waiters: [Waiter] = []

    public init(limit: Int = 2) {
        precondition(limit > 0)
        self.limit = limit
        self.available = limit
    }

    public func acquire() async throws {
        let id = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enqueue(id: id, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
        guard acquired else { throw CancellationError() }
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    private func enqueue(id: UUID, continuation: CheckedContinuation<Bool, Never>) {
        if available > 0 {
            available -= 1
            continuation.resume(returning: true)
            return
        }
        waiters.append(Waiter(id: id, continuation: continuation))
    }

    public func release() {
        if waiters.isEmpty {
            available = min(limit, available + 1)
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            waiters.remove(at: index).continuation.resume(returning: false)
        }
    }
}
