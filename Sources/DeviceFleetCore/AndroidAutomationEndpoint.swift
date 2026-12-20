import Darwin
import Foundation
import dnssd

public struct ResolvedBonjourService: Equatable, Sendable {
    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    public var endpoint: String {
        let host = host.hasSuffix(".") ? String(host.dropLast()) : host
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}

public protocol BonjourServiceResolving: Sendable {
    func resolve(name: String, type: String, domain: String) async throws -> ResolvedBonjourService
}

/// Resolves one Bonjour service through macOS's DNS-SD API. The socket poll
/// bounds both successful and failed lookups without launching a long-lived
/// `dns-sd` helper process.
public struct DNSSDBonjourServiceResolver: BonjourServiceResolving {
    public var timeoutMilliseconds: Int32

    public init(timeoutMilliseconds: Int32 = 5_000) {
        self.timeoutMilliseconds = max(timeoutMilliseconds, 1)
    }

    public func resolve(name: String, type: String, domain: String) async throws -> ResolvedBonjourService {
        let timeoutMilliseconds = timeoutMilliseconds
        let task = Task.detached {
            try Self.resolveSynchronously(
                name: name,
                type: type,
                domain: domain,
                timeoutMilliseconds: timeoutMilliseconds
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func resolveSynchronously(
        name: String,
        type: String,
        domain: String,
        timeoutMilliseconds: Int32
    ) throws -> ResolvedBonjourService {
        let resultBox = DNSServiceResolutionBox()
        var serviceReference: DNSServiceRef?
        let context = Unmanaged.passUnretained(resultBox).toOpaque()
        let started = name.withCString { namePointer in
            type.withCString { typePointer in
                domain.withCString { domainPointer in
                    DNSServiceResolve(
                        &serviceReference,
                        0,
                        0,
                        namePointer,
                        typePointer,
                        domainPointer,
                        deviceFleetDNSServiceResolveCallback,
                        context
                    )
                }
            }
        }
        guard started == kDNSServiceErr_NoError, let serviceReference else {
            throw DeviceFleetError.transport("Bonjour resolution could not start (error \(started))")
        }
        defer { DNSServiceRefDeallocate(serviceReference) }

        var descriptor = pollfd(
            fd: DNSServiceRefSockFD(serviceReference),
            events: Int16(POLLIN),
            revents: 0
        )
        let deadline = ProcessInfo.processInfo.systemUptime + (Double(timeoutMilliseconds) / 1_000)
        while true {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                throw DeviceFleetError.transport("Bonjour service resolution timed out")
            }
            let interval = min(Int32((remaining * 1_000).rounded(.up)), 100)
            let pollResult = Darwin.poll(&descriptor, 1, interval)
            if pollResult == 0 { continue }
            guard pollResult > 0 else {
                throw DeviceFleetError.transport(
                    "Bonjour service resolution failed: \(String(cString: strerror(errno)))")
            }
            break
        }
        let processed = DNSServiceProcessResult(serviceReference)
        guard processed == kDNSServiceErr_NoError else {
            throw DeviceFleetError.transport("Bonjour service resolution failed (error \(processed))")
        }
        return try resultBox.value()
    }
}

public protocol AndroidAutomationEndpointResolving: Sendable {
    func endpoint(for device: FleetDevice) async throws -> String
}

/// Finds an Appium-compatible ADB endpoint for one stable fleet identity.
/// Appium's current ADB parser truncates mDNS service names at whitespace, so
/// a spaced Bonjour endpoint must be represented by an equivalent host:port
/// connection before session creation.
public struct AndroidAutomationEndpointResolver: AndroidAutomationEndpointResolving {
    public let runner: any CommandRunning
    public let adbURL: URL
    public let bonjour: any BonjourServiceResolving

    public init(
        runner: any CommandRunning = ProcessCommandRunner(),
        adbURL: URL,
        bonjour: any BonjourServiceResolving = DNSSDBonjourServiceResolver()
    ) {
        self.runner = runner
        self.adbURL = adbURL
        self.bonjour = bonjour
    }

    public func endpoint(for device: FleetDevice) async throws -> String {
        try Task.checkCancellation()
        guard device.platform == .android else {
            throw DeviceFleetError.transport("Android automation endpoint resolution requires an Android device")
        }
        let targetSerial = stableSerial(for: device)
        if let connected = try await matchingConnectedEndpoint(serial: targetSerial) { return connected }

        guard let service = Self.serviceComponents(from: device.nativeIdentifier) else {
            throw DeviceFleetError.transport(
                "No Appium-compatible ADB endpoint is connected for \(device.id.rawValue)"
            )
        }
        let resolved = try await bonjour.resolve(name: service.name, type: service.type, domain: "local.")
        try Task.checkCancellation()
        let endpoint = resolved.endpoint
        let connect = CommandInvocation(executableURL: adbURL, arguments: ["connect", endpoint])
        _ = try (await runner.run(connect)).requireSuccess(for: connect)

        if let connected = try await matchingConnectedEndpoint(serial: targetSerial) { return connected }
        if try await hardwareIdentity(for: endpoint) == targetSerial { return endpoint }
        throw DeviceFleetError.transport(
            "ADB connected \(endpoint), but it did not identify as \(targetSerial)"
        )
    }

    private func matchingConnectedEndpoint(serial: String) async throws -> String? {
        let invocation = CommandInvocation(executableURL: adbURL, arguments: ["devices", "-l"])
        let output = try (await runner.run(invocation)).requireSuccess(for: invocation).standardOutputString
        let candidates = AndroidDeviceDiscovery.parse(output)
            .filter { $0.isReachable && !$0.nativeIdentifier.contains(where: \.isWhitespace) }
            .map(\.nativeIdentifier)
            .sorted { lhs, rhs in
                if lhs.contains(":") != rhs.contains(":") { return lhs.contains(":") }
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
        for endpoint in candidates where try await hardwareIdentity(for: endpoint) == serial {
            return endpoint
        }
        return nil
    }

    private func hardwareIdentity(for endpoint: String) async throws -> String? {
        let propertiesInvocation = CommandInvocation(
            executableURL: adbURL,
            arguments: ["-s", endpoint, "shell", "getprop"]
        )
        do {
            let output = try (await runner.run(propertiesInvocation)).requireSuccess(
                for: propertiesInvocation
            ).standardOutputString
            let properties = AndroidDeviceDiscovery.parseProperties(output)
            if let serial = properties["ro.serialno"]?.nonEmpty
                ?? properties["ro.boot.serialno"]?.nonEmpty
            {
                return serial
            }
            let androidIDInvocation = CommandInvocation(
                executableURL: adbURL,
                arguments: ["-s", endpoint, "shell", "settings", "get", "secure", "android_id"]
            )
            let androidID = try (await runner.run(androidIDInvocation)).requireSuccess(
                for: androidIDInvocation
            ).standardOutputString.trimmingCharacters(in: .whitespacesAndNewlines)
            return androidID.lowercased() == "null" ? nil : androidID.nonEmpty
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func stableSerial(for device: FleetDevice) -> String {
        AndroidDeviceIdentity.serial(inADBServiceName: device.nativeIdentifier)
            ?? device.id.rawValue.removingPrefix("android:")
    }

    private static func serviceComponents(from endpoint: String) -> (name: String, type: String)? {
        guard let marker = endpoint.range(of: "._adb-tls-connect._tcp", options: .caseInsensitive) else {
            return nil
        }
        let name = String(endpoint[..<marker.lowerBound])
        let type = String(endpoint[endpoint.index(after: marker.lowerBound)..<marker.upperBound])
        guard !name.isEmpty, !type.isEmpty else { return nil }
        return (name, type)
    }
}

private final class DNSServiceResolutionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<ResolvedBonjourService, Error>?

    func complete(_ result: Result<ResolvedBonjourService, Error>) {
        lock.lock()
        if self.result == nil { self.result = result }
        lock.unlock()
    }

    func value() throws -> ResolvedBonjourService {
        lock.lock()
        let result = result
        lock.unlock()
        guard let result else {
            throw DeviceFleetError.transport("Bonjour service resolution returned no endpoint")
        }
        return try result.get()
    }
}

private let deviceFleetDNSServiceResolveCallback: DNSServiceResolveReply = {
    _, _, _, errorCode, _, hostTarget, port, _, _, context in
    guard let context else { return }
    let box = Unmanaged<DNSServiceResolutionBox>.fromOpaque(context).takeUnretainedValue()
    guard errorCode == kDNSServiceErr_NoError, let hostTarget else {
        box.complete(.failure(DeviceFleetError.transport("Bonjour service resolution failed (error \(errorCode))")))
        return
    }
    box.complete(
        .success(
            ResolvedBonjourService(
                host: String(cString: hostTarget),
                port: UInt16(bigEndian: port)
            )))
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }

    func removingPrefix(_ prefix: String) -> String {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : self
    }
}
