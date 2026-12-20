import Darwin
import Foundation
import dnssd

/// A wireless-debugging service advertised by one Android device.
///
/// The identity is derived only from the Bonjour service tuple. Resolving the
/// service to a host and asking ADB to connect are separate, explicit actions.
public struct AndroidWirelessCandidate: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var serviceName: String
    public var serviceType: String
    public var domain: String
    public var displayName: String
    public var serialHint: String?

    public var id: String {
        [serviceName, serviceType, domain]
            .map { $0.lowercased() }
            .joined(separator: "|")
    }

    public init(
        serviceName: String,
        serviceType: String = "_adb-tls-connect._tcp",
        domain: String = "local.",
        displayName: String? = nil,
        serialHint: String? = nil
    ) {
        self.serviceName = serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.serviceType =
            serviceType
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.newlines))
        let normalizedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        self.domain = normalizedDomain.hasSuffix(".") ? normalizedDomain : "\(normalizedDomain)."
        let inferredSerial = AndroidDeviceIdentity.serial(
            inADBServiceName: "\(self.serviceName).\(self.serviceType)"
        )
        self.serialHint = serialHint ?? inferredSerial
        self.displayName =
            displayName ?? inferredSerial.map { "Android \($0)" }
            ?? "Android wireless device"
    }
}

public protocol AndroidWirelessBrowsing: Sendable {
    func browse() async throws -> [AndroidWirelessCandidate]
}

/// Performs a bounded, read-only browse for Android Wireless debugging
/// services. It never resolves a service and never invokes ADB.
public struct DNSSDAndroidWirelessBrowser: AndroidWirelessBrowsing {
    public var browseDurationMilliseconds: Int32
    public var serviceType: String
    public var domain: String

    public init(
        browseDurationMilliseconds: Int32 = 1_500,
        serviceType: String = "_adb-tls-connect._tcp",
        domain: String = "local."
    ) {
        self.browseDurationMilliseconds = max(browseDurationMilliseconds, 1)
        self.serviceType = serviceType
        self.domain = domain
    }

    public func browse() async throws -> [AndroidWirelessCandidate] {
        let duration = browseDurationMilliseconds
        let serviceType = serviceType
        let domain = domain
        let task = Task.detached {
            try Self.browseSynchronously(
                durationMilliseconds: duration,
                serviceType: serviceType,
                domain: domain
            )
        }
        return try await withTaskCancellationHandler {
            let candidates = try await task.value
            try Task.checkCancellation()
            return candidates
        } onCancel: {
            task.cancel()
        }
    }

    private static func browseSynchronously(
        durationMilliseconds: Int32,
        serviceType: String,
        domain: String
    ) throws -> [AndroidWirelessCandidate] {
        let resultBox = AndroidWirelessBrowseBox()
        var serviceReference: DNSServiceRef?
        let context = Unmanaged.passUnretained(resultBox).toOpaque()
        let started = serviceType.withCString { typePointer in
            domain.withCString { domainPointer in
                DNSServiceBrowse(
                    &serviceReference,
                    0,
                    0,
                    typePointer,
                    domainPointer,
                    deviceFleetDNSServiceBrowseCallback,
                    context
                )
            }
        }
        guard started == kDNSServiceErr_NoError, let serviceReference else {
            throw DeviceFleetError.transport(
                "Android wireless device search could not start (Bonjour error \(started))")
        }
        defer { DNSServiceRefDeallocate(serviceReference) }

        var descriptor = pollfd(
            fd: DNSServiceRefSockFD(serviceReference),
            events: Int16(POLLIN),
            revents: 0
        )
        let deadline =
            ProcessInfo.processInfo.systemUptime
            + (Double(durationMilliseconds) / 1_000)
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            try resultBox.throwIfFailed()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            let interval = min(Int32(max(remaining * 1_000, 1).rounded(.up)), 100)
            descriptor.revents = 0
            let pollResult = Darwin.poll(&descriptor, 1, interval)
            if pollResult == 0 { continue }
            if pollResult < 0, errno == EINTR { continue }
            guard pollResult > 0 else {
                throw DeviceFleetError.transport(
                    "Android wireless device search failed: \(String(cString: strerror(errno)))")
            }
            let processed = DNSServiceProcessResult(serviceReference)
            guard processed == kDNSServiceErr_NoError else {
                throw DeviceFleetError.transport(
                    "Android wireless device search failed (Bonjour error \(processed))")
            }
        }
        try Task.checkCancellation()
        try resultBox.throwIfFailed()
        return resultBox.candidates()
    }
}

public protocol AndroidWirelessConnecting: Sendable {
    /// Connects only the selected Bonjour service and returns the stable Android
    /// identity that discovery must confirm after ADB accepts the request.
    func connect(_ candidate: AndroidWirelessCandidate) async throws -> DeviceID
}

/// Resolves and connects one explicitly selected Android Bonjour service.
public struct ADBAndroidWirelessConnector: AndroidWirelessConnecting {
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

    public func connect(_ candidate: AndroidWirelessCandidate) async throws -> DeviceID {
        try Task.checkCancellation()
        guard candidate.serviceType.caseInsensitiveCompare("_adb-tls-connect._tcp") == .orderedSame,
            !candidate.serviceName.isEmpty,
            !candidate.domain.isEmpty
        else {
            throw DeviceFleetError.invalidDevice(
                "The selected service is not an Android Wireless debugging connection")
        }
        let embeddedSerial = AndroidDeviceIdentity.serial(
            inADBServiceName: "\(candidate.serviceName).\(candidate.serviceType)"
        )
        guard let embeddedSerial else {
            throw DeviceFleetError.invalidDevice(
                "The selected Android service does not expose a stable device identity")
        }
        if let serialHint = candidate.serialHint, serialHint != embeddedSerial {
            throw DeviceFleetError.invalidDevice(
                "The selected Android service identity changed; search for devices again")
        }

        let resolved = try await bonjour.resolve(
            name: candidate.serviceName,
            type: candidate.serviceType,
            domain: candidate.domain
        )
        try Task.checkCancellation()
        let invocation = CommandInvocation(
            executableURL: adbURL,
            arguments: ["connect", resolved.endpoint]
        )
        let result = try await runner.run(invocation)
        try Task.checkCancellation()
        let message = [result.standardOutputString, result.standardErrorString]
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercasedMessage = message.lowercased()
        if lowercasedMessage.contains("authenticate") || lowercasedMessage.contains("unauthorized") {
            throw DeviceFleetError.transport(
                "Android could not authenticate this device. Confirm Wireless debugging on the phone, then search again."
            )
        }
        if lowercasedMessage.contains("failed") || lowercasedMessage.contains("unable")
            || lowercasedMessage.contains("cannot connect")
        {
            throw DeviceFleetError.transport(
                "Android could not connect to the selected device. Keep Wireless debugging open on the phone, then try again."
            )
        }
        _ = try result.requireSuccess(for: invocation)
        guard try await stableIdentity(for: resolved.endpoint) == embeddedSerial else {
            throw DeviceFleetError.invalidDevice(
                "The connected Android device did not match the selected wireless service. Search again and choose the device once more."
            )
        }
        return DeviceID(platform: .android, nativeIdentifier: embeddedSerial)
    }

    private func stableIdentity(for endpoint: String) async throws -> String? {
        let propertiesInvocation = CommandInvocation(
            executableURL: adbURL,
            arguments: ["-s", endpoint, "shell", "getprop"]
        )
        do {
            let properties = AndroidDeviceDiscovery.parseProperties(
                try (await runner.run(propertiesInvocation)).requireSuccess(
                    for: propertiesInvocation
                ).standardOutputString
            )
            if let serial = properties["ro.serialno"]?.nonEmpty
                ?? properties["ro.boot.serialno"]?.nonEmpty
            {
                return serial
            }
            let identityInvocation = CommandInvocation(
                executableURL: adbURL,
                arguments: ["-s", endpoint, "shell", "settings", "get", "secure", "android_id"]
            )
            let identity = try (await runner.run(identityInvocation)).requireSuccess(
                for: identityInvocation
            ).standardOutputString.trimmingCharacters(in: .whitespacesAndNewlines)
            return identity.isEmpty || identity.lowercased() == "null" ? nil : identity
        } catch is CancellationError {
            throw CancellationError()
        } catch let fleetError as DeviceFleetError {
            throw DeviceFleetError.transport(
                "Android connected but its identity could not be verified. Confirm the debugging prompt on the selected phone. \(fleetError.localizedDescription)"
            )
        } catch {
            throw DeviceFleetError.transport(
                "Android connected but its identity could not be verified. Confirm the debugging prompt on the selected phone."
            )
        }
    }
}

private final class AndroidWirelessBrowseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: AndroidWirelessCandidate] = [:]
    private var failure: (any Error)?

    func apply(_ candidate: AndroidWirelessCandidate, isAdded: Bool) {
        lock.lock()
        if isAdded {
            values[candidate.id] = candidate
        } else {
            values.removeValue(forKey: candidate.id)
        }
        lock.unlock()
    }

    func fail(_ error: any Error) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
    }

    func throwIfFailed() throws {
        lock.lock()
        let failure = failure
        lock.unlock()
        if let failure { throw failure }
    }

    func candidates() -> [AndroidWirelessCandidate] {
        lock.lock()
        let candidates = Array(values.values)
        lock.unlock()
        return candidates.sorted {
            let displayOrder = $0.displayName.localizedStandardCompare($1.displayName)
            return displayOrder == .orderedSame ? $0.id < $1.id : displayOrder == .orderedAscending
        }
    }
}

private let deviceFleetDNSServiceBrowseCallback: DNSServiceBrowseReply = {
    _, flags, _, errorCode, serviceName, registrationType, replyDomain, context in
    guard let context else { return }
    let box = Unmanaged<AndroidWirelessBrowseBox>.fromOpaque(context).takeUnretainedValue()
    guard errorCode == kDNSServiceErr_NoError,
        let serviceName,
        let registrationType,
        let replyDomain
    else {
        box.fail(
            DeviceFleetError.transport(
                "Android wireless device search failed (Bonjour error \(errorCode))"))
        return
    }
    box.apply(
        AndroidWirelessCandidate(
            serviceName: String(cString: serviceName),
            serviceType: String(cString: registrationType),
            domain: String(cString: replyDomain)
        ),
        isAdded: flags & kDNSServiceFlagsAdd != 0
    )
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
