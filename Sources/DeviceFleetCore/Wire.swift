import Darwin
import Dispatch
import Foundation

public enum FleetWireRequest: Codable, Equatable, Sendable {
    case listDevices
    case discover
    case enroll(deviceID: DeviceID, automationReady: Bool, validatedControls: Set<DeviceCapability>)
    case prepareAutomation(deviceID: DeviceID)
    case stopAutomation(deviceID: DeviceID)
    case setAutomationReady(deviceID: DeviceID, ready: Bool)
    case updateAlias(deviceID: DeviceID, alias: String)
    case resetAlias(deviceID: DeviceID)
    case forget(deviceID: DeviceID)
    case acquire(deviceID: DeviceID, owner: String, ttl: TimeInterval)
    case heartbeat(sessionID: UUID, owner: String, ttl: TimeInterval)
    case release(sessionID: UUID, owner: String)
    case submitJob(FleetJobRequest)
    case jobStatus(UUID)
    case cancelJob(UUID)
    case setupChecklist(deviceID: DeviceID)
    case installedApps(deviceID: DeviceID, readingNames: Bool)
    case listActions(deviceID: DeviceID?)
    case addAction(deviceID: DeviceID, appIdentifier: String, appName: String)
    case removeAction(UUID)
    case runAction(id: UUID, owner: String, leases: [LeaseReference])
}

public struct FleetWireError: Codable, Equatable, Error, Sendable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public init(_ error: any Error) {
        self.code = (error as? DeviceFleetError)?.code ?? String(describing: type(of: error))
        self.message = error.localizedDescription
    }
}

public enum FleetWireResponse: Codable, Equatable, Sendable {
    case devices([FleetDevice])
    case device(FleetDevice)
    case lease(DeviceLease)
    case job(FleetJob)
    case accepted
    case error(FleetWireError)
    case checklist(DeviceSetupChecklist)
    case apps([InstalledApp])
    case actions([DeviceAction])
    case action(DeviceAction)
}

public extension DeviceFleetCoordinator {
    func handle(_ request: FleetWireRequest) async -> FleetWireResponse {
        do {
            switch request {
            case .listDevices:
                await refreshStates()
                return .devices(try await devices())
            case .discover:
                return .devices(try await discover())
            case let .enroll(deviceID, automationReady, validatedControls):
                return .device(
                    try await enroll(
                        deviceID: deviceID,
                        automationReady: automationReady,
                        validatedControls: validatedControls
                    ))
            case let .prepareAutomation(deviceID):
                return .device(try await prepareAutomation(deviceID: deviceID))
            case let .stopAutomation(deviceID):
                return .device(try await stopAutomation(deviceID: deviceID))
            case let .setAutomationReady(deviceID, ready):
                return .device(try await setAutomationReady(ready, deviceID: deviceID))
            case let .updateAlias(deviceID, alias):
                return .device(try await updateAlias(alias, deviceID: deviceID))
            case let .resetAlias(deviceID):
                return .device(try await resetAlias(deviceID: deviceID))
            case let .forget(deviceID):
                try await forget(deviceID: deviceID)
                return .accepted
            case let .acquire(deviceID, owner, ttl):
                return .lease(try await acquire(deviceID: deviceID, owner: owner, ttl: ttl))
            case let .heartbeat(sessionID, owner, ttl):
                return .lease(try await heartbeat(sessionID: sessionID, owner: owner, ttl: ttl))
            case let .release(sessionID, owner):
                try await release(sessionID: sessionID, owner: owner)
                return .accepted
            case let .submitJob(request):
                return .job(try await submit(request))
            case let .jobStatus(id):
                return .job(try job(id: id))
            case let .cancelJob(id):
                try cancelJob(id: id)
                return .job(try job(id: id))
            case let .setupChecklist(deviceID):
                return .checklist(try await setupChecklist(deviceID: deviceID))
            case let .installedApps(deviceID, readingNames):
                return .apps(try await installedApps(deviceID: deviceID, readingNames: readingNames))
            case let .listActions(deviceID):
                return .actions(try await actions(deviceID: deviceID))
            case let .addAction(deviceID, appIdentifier, appName):
                return .action(
                    try await addAction(deviceID: deviceID, appIdentifier: appIdentifier, appName: appName))
            case let .removeAction(id):
                try await removeAction(id: id)
                return .accepted
            case let .runAction(id, owner, leases):
                return .job(try await runAction(id: id, owner: owner, leases: leases))
            }
        } catch {
            return .error(FleetWireError(error))
        }
    }
}

public enum FleetSocketPath {
    public static func defaultURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeDirectory
            .appendingPathComponent("Library/Application Support/Fleet Review", isDirectory: true)
            .appendingPathComponent("device-fleet.sock")
    }
}

private extension JSONEncoder {
    static var fleetWire: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

public final class FleetSocketServer: @unchecked Sendable {
    public let path: URL
    public let maximumMessageSize: Int

    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var listener: (any DispatchSourceRead)?
    private var listenerID: UUID?
    private var connections: [UUID: OwnedFleetSocket] = [:]
    private var ownsSocketPath = false

    public init(path: URL = FleetSocketPath.defaultURL(), maximumMessageSize: Int = 1_048_576) {
        self.path = path
        self.maximumMessageSize = maximumMessageSize
    }

    deinit { stop() }

    public func start(handler: @escaping @Sendable (FleetWireRequest) async -> FleetWireResponse) throws {
        lock.lock()
        defer { lock.unlock() }
        guard descriptor == -1 else { return }

        let parent = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try Self.removeStaleSocket(at: path)

        let server = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { throw Self.posixError("socket") }
        do {
            try Self.suppressSIGPIPE(on: server)
            try Self.bind(server, to: path.path)
            guard Darwin.chmod(path.path, S_IRUSR | S_IWUSR) == 0 else { throw Self.posixError("chmod") }
            guard Darwin.listen(server, 16) == 0 else { throw Self.posixError("listen") }
            let flags = Darwin.fcntl(server, F_GETFL)
            guard flags >= 0, Darwin.fcntl(server, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw Self.posixError("fcntl")
            }
        } catch {
            Darwin.close(server)
            Darwin.unlink(path.path)
            throw error
        }

        let generation = UUID()
        let source = DispatchSource.makeReadSource(
            fileDescriptor: server, queue: DispatchQueue(label: "org.example.review.Fleet.socket.accept", qos: .utility))
        source.setEventHandler { [weak self] in
            self?.acceptConnections(server: server, generation: generation, handler: handler)
        }
        // Dispatch guarantees this runs after any executing event handler. Stop
        // never closes this fd itself, so queued accepts cannot see a reused fd.
        source.setCancelHandler { Darwin.close(server) }
        descriptor = server
        listenerID = generation
        listener = source
        ownsSocketPath = true
        source.resume()
    }

    public func stop() {
        lock.lock()
        let source = listener
        listener = nil
        listenerID = nil
        descriptor = -1
        let clients = Array(connections.values)
        connections.removeAll()
        if ownsSocketPath {
            // Keep unlink inside the lifecycle lock so a concurrent start
            // cannot bind a new socket which this stop would then remove.
            try? Self.removeStaleSocket(at: path, checkForActiveServer: false)
            ownsSocketPath = false
        }
        lock.unlock()

        source?.cancel()
        for client in clients { client.cancel() }
    }

    private func acceptConnections(
        server: Int32,
        generation: UUID,
        handler: @escaping @Sendable (FleetWireRequest) async -> FleetWireResponse
    ) {
        while isCurrentListener(generation) {
            let client = Darwin.accept(server, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            do {
                try Self.suppressSIGPIPE(on: client)
                // Some Unix systems inherit O_NONBLOCK on accept. The dedicated
                // I/O queue uses blocking reads, so set the accepted mode explicitly.
                let flags = Darwin.fcntl(client, F_GETFL)
                guard flags >= 0, Darwin.fcntl(client, F_SETFL, flags & ~O_NONBLOCK) == 0 else {
                    throw Self.posixError("fcntl")
                }
            } catch {
                Darwin.close(client)
                continue
            }
            let connection = OwnedFleetSocket(descriptor: client)
            let id = UUID()
            lock.lock()
            let registered = listenerID == generation
            if registered { connections[id] = connection }
            lock.unlock()
            guard registered else { connection.close(); return }
            let limit = maximumMessageSize
            let task = Task.detached(priority: .utility) { [weak self] in
                defer {
                    connection.close()
                    self?.removeConnection(id)
                }
                do {
                    let response: FleetWireResponse
                    do {
                        let data = try await fleetSocketIO {
                            try connection.checkCancellation()
                            return try Self.readLine(from: client, maximumSize: limit)
                        }
                        try Task.checkCancellation()
                        let request = try JSONDecoder.fleet.decode(FleetWireRequest.self, from: data)
                        response = await handler(request)
                    } catch {
                        try Task.checkCancellation()
                        response = .error(FleetWireError(error))
                    }
                    try Task.checkCancellation()
                    var data = try JSONEncoder.fleetWire.encode(response)
                    data.append(0x0A)
                    let payload = data
                    try await fleetSocketIO {
                        try connection.checkCancellation()
                        try Self.writeAll(payload, to: client)
                    }
                } catch {
                    // Cancellation or a disconnected peer ends this owned connection.
                }
            }
            connection.setTask(task)
        }
    }

    private func isCurrentListener(_ generation: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return listenerID == generation
    }

    private func removeConnection(_ id: UUID) {
        lock.lock()
        connections.removeValue(forKey: id)
        lock.unlock()
    }

    private static func bind(_ descriptor: Int32, to path: String) throws {
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw DeviceFleetError.transport("Socket path is too long: \(path)")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let length = MemoryLayout<sa_family_t>.size + bytes.count
        address.sun_len = UInt8(length)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
                for index in bytes.indices { destination[index] = bytes[index] }
            }
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(length))
            }
        }
        guard result == 0 else { throw posixError("bind") }
    }

    private static func removeStaleSocket(at url: URL, checkForActiveServer: Bool = true) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw posixError("lstat")
        }
        guard info.st_mode & S_IFMT == S_IFSOCK else {
            throw DeviceFleetError.transport("Refusing to replace non-socket path at \(url.path)")
        }
        if checkForActiveServer {
            let probe = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard probe >= 0 else { throw posixError("socket") }
            defer { Darwin.close(probe) }
            if (try? connect(probe, to: url.path)) != nil {
                throw DeviceFleetError.transport("Fleet is already serving \(url.path)")
            }
        }
        guard Darwin.unlink(url.path) == 0 else { throw posixError("unlink") }
    }

    fileprivate static func connect(_ descriptor: Int32, to path: String) throws {
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw DeviceFleetError.transport("Socket path is too long: \(path)")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let length = MemoryLayout<sa_family_t>.size + bytes.count
        address.sun_len = UInt8(length)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
                for index in bytes.indices { destination[index] = bytes[index] }
            }
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(length))
            }
        }
        guard result == 0 else { throw posixError("connect") }
    }

    fileprivate static func readLine(from descriptor: Int32, maximumSize: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maximumSize {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw posixError("read")
            }
            data.append(buffer, count: count)
            if let newline = data.firstIndex(of: 0x0A) {
                data = Data(data[..<newline])
                break
            }
        }
        guard !data.isEmpty else { throw DeviceFleetError.transport("Socket peer sent no request") }
        guard data.count <= maximumSize else {
            throw DeviceFleetError.transport("Socket request exceeds \(maximumSize) bytes")
        }
        return data
    }

    fileprivate static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), data.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw posixError("write")
                }
                guard count > 0 else { throw DeviceFleetError.transport("Socket peer accepted no response data") }
                offset += count
            }
        }
    }

    fileprivate static func suppressSIGPIPE(on descriptor: Int32) throws {
        var enabled: Int32 = 1
        let result = Darwin.setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &enabled,
            socklen_t(MemoryLayout<Int32>.size)
        )
        guard result == 0 else { throw posixError("setsockopt(SO_NOSIGPIPE)") }
    }

    fileprivate static func posixError(_ operation: String) -> DeviceFleetError {
        DeviceFleetError.transport("Socket \(operation) failed: \(String(cString: strerror(errno)))")
    }
}

public struct FleetSocketClient: Sendable {
    public let path: URL
    public let maximumMessageSize: Int

    public init(path: URL = FleetSocketPath.defaultURL(), maximumMessageSize: Int = 1_048_576) {
        self.path = path
        self.maximumMessageSize = maximumMessageSize
    }

    public func send(_ request: FleetWireRequest) async throws -> FleetWireResponse {
        let path = self.path
        let maximumMessageSize = self.maximumMessageSize
        let owned = OwnedFleetSocket()
        return try await withTaskCancellationHandler {
            do {
                let response = try await fleetSocketIO {
                    let client = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                    guard client >= 0 else { throw FleetSocketServer.posixError("socket") }
                    owned.install(client)
                    defer { owned.close() }
                    try owned.checkCancellation()
                    try FleetSocketServer.suppressSIGPIPE(on: client)
                    try FleetSocketServer.connect(client, to: path.path)
                    try owned.checkCancellation()
                    var payload = try JSONEncoder.fleetWire.encode(request)
                    payload.append(0x0A)
                    try FleetSocketServer.writeAll(payload, to: client)
                    let data = try FleetSocketServer.readLine(from: client, maximumSize: maximumMessageSize)
                    try owned.checkCancellation()
                    return try JSONDecoder.fleet.decode(FleetWireResponse.self, from: data)
                }
                try Task.checkCancellation()
                return response
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            owned.cancel()
        }
    }
}

/// POSIX socket calls must never occupy Swift's cooperative executor. Only the
/// response handler is asynchronous; blocking I/O is dispatched off that pool.
private func fleetSocketIO<Value: Sendable>(
    _ operation: @escaping @Sendable () throws -> Value
) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
            continuation.resume(with: Result { try operation() })
        }
    }
}

/// Cancellation interrupts I/O with shutdown, but only its worker closes the
/// descriptor. This also covers cancellation before a queued worker starts.
private final class OwnedFleetSocket: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32
    private var cancelled = false
    private var completed = false
    private var task: Task<Void, Never>?

    init(descriptor: Int32 = -1) { self.descriptor = descriptor }

    func install(_ descriptor: Int32) {
        lock.lock()
        self.descriptor = descriptor
        if cancelled { Darwin.shutdown(descriptor, SHUT_RDWR) }
        lock.unlock()
    }

    func setTask(_ task: Task<Void, Never>) {
        lock.lock()
        if !completed { self.task = task }
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func checkCancellation() throws {
        lock.lock()
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { throw CancellationError() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        if descriptor >= 0 { Darwin.shutdown(descriptor, SHUT_RDWR) }
        let running = task
        lock.unlock()
        running?.cancel()
    }

    func close() {
        lock.lock()
        if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 }
        completed = true
        task = nil
        lock.unlock()
    }
}
