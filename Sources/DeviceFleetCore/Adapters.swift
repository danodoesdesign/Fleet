import Darwin
import Foundation
import Security

public protocol DeviceAdapting: Sendable {
    var platform: DevicePlatform { get }
    func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput
}

public struct HTTPResponse: Sendable {
    public var statusCode: Int
    public var data: Data

    public init(statusCode: Int, data: Data) {
        self.statusCode = statusCode
        self.data = data
    }
}

public protocol HTTPRequestSending: Sendable {
    func send(method: String, url: URL, body: Data?) async throws -> HTTPResponse
    func send(method: String, url: URL, body: Data?, timeoutInterval: TimeInterval) async throws -> HTTPResponse
}

public extension HTTPRequestSending {
    func send(method: String, url: URL, body: Data?, timeoutInterval: TimeInterval) async throws -> HTTPResponse {
        try await send(method: method, url: url, body: body)
    }
}

public struct URLSessionHTTPClient: HTTPRequestSending {
    public init() {}

    public func send(method: String, url: URL, body: Data?) async throws -> HTTPResponse {
        try await send(method: method, url: url, body: body, timeoutInterval: 60)
    }

    public func send(
        method: String,
        url: URL,
        body: Data?,
        timeoutInterval: TimeInterval
    ) async throws -> HTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = timeoutInterval
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw DeviceFleetError.transport("Appium returned no HTTP response")
        }
        return HTTPResponse(statusCode: response.statusCode, data: data)
    }
}

public struct AppiumSession: Codable, Equatable, Sendable {
    public var id: String
    public var serverURL: URL

    public init(id: String, serverURL: URL) {
        self.id = id
        self.serverURL = serverURL
    }
}

public actor AppiumSessionStore {
    private var sessions: [DeviceID: AppiumSession] = [:]

    public init() {}

    public func register(_ session: AppiumSession, for deviceID: DeviceID) {
        sessions[deviceID] = session
    }

    public func remove(for deviceID: DeviceID) {
        sessions.removeValue(forKey: deviceID)
    }

    public func session(for deviceID: DeviceID) -> AppiumSession? {
        sessions[deviceID]
    }
}

public protocol AutomationSessionManaging: Sendable {
    func prepare(device: FleetDevice) async throws -> AppiumSession
    /// What the device is waiting for someone to do while `prepare` runs.
    func waitingOn(deviceID: DeviceID) async -> DevicePrompt?
    func probe(deviceID: DeviceID) async -> Bool
    func stop(deviceID: DeviceID) async
    func stopAll() async
}

public extension AutomationSessionManaging {
    func waitingOn(deviceID: DeviceID) async -> DevicePrompt? { nil }
}

public struct AppleAutomationSigningConfiguration: Equatable, Sendable {
    public var teamIdentifier: String
    public var signingIdentity: String
    public var updatedWDABundleIdentifier: String
    public var allowProvisioningDeviceRegistration: Bool

    public init(
        teamIdentifier: String,
        signingIdentity: String = "Apple Development",
        updatedWDABundleIdentifier: String,
        allowProvisioningDeviceRegistration: Bool = true
    ) {
        self.teamIdentifier = teamIdentifier
        self.signingIdentity = signingIdentity
        self.updatedWDABundleIdentifier = updatedWDABundleIdentifier
        self.allowProvisioningDeviceRegistration = allowProvisioningDeviceRegistration
    }
}

public enum AppleAutomationSigningLocator {
    /// Uses the signed app itself as the source of truth for WebDriverAgent
    /// signing. No keychain password or provisioning secret is read or stored.
    public static func currentProcess(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppleAutomationSigningConfiguration? {
        if let team = environment["DEVICE_FLEET_XCODE_ORG_ID"]?.trimmed.nonEmpty {
            let appIdentifier =
                environment["DEVICE_FLEET_WDA_BUNDLE_ID"]?.trimmed.nonEmpty
                ?? "org.example.review.DeviceFleet.WebDriverAgentRunner"
            return AppleAutomationSigningConfiguration(
                teamIdentifier: team,
                signingIdentity: environment["DEVICE_FLEET_XCODE_SIGNING_ID"]?.trimmed.nonEmpty
                    ?? "Apple Development",
                updatedWDABundleIdentifier: appIdentifier,
                allowProvisioningDeviceRegistration:
                    environment["DEVICE_FLEET_ALLOW_PROVISIONING_DEVICE_REGISTRATION"] != "0"
            )
        }

        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }
        var rawInformation: CFDictionary?
        let status = SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &rawInformation
        )
        guard status == errSecSuccess,
            let information = rawInformation as? [String: Any],
            let teamIdentifier = (information[kSecCodeInfoTeamIdentifier as String] as? String)?.trimmed.nonEmpty,
            let applicationIdentifier = (information[kSecCodeInfoIdentifier as String] as? String)?.trimmed.nonEmpty
        else { return nil }

        return AppleAutomationSigningConfiguration(
            teamIdentifier: teamIdentifier,
            updatedWDABundleIdentifier: "\(applicationIdentifier).WebDriverAgentRunner"
        )
    }
}

enum AppiumSessionHealth {
    static func endpoint(for session: AppiumSession) -> URL {
        session.serverURL
            .appendingPathComponent("session")
            .appendingPathComponent(session.id)
            .appendingPathComponent("window/rect")
    }

    static func isHealthy(_ response: HTTPResponse) -> Bool {
        guard (200..<300).contains(response.statusCode),
            let json = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
            let value = json["value"] as? [String: Any],
            positiveNumber(value["width"]),
            positiveNumber(value["height"])
        else { return false }
        return true
    }

    private static func positiveNumber(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue > 0
    }
}

enum AppleAutomationPlatformVersion {
    /// XCUITest maps `platformVersion` to WDA's minimum deployment target.
    /// When a device runs a newer OS than the installed SDK, cap that minimum
    /// to the SDK instead of declaring the forward-compatible device unusable.
    static func override(deviceVersion: String?, sdkVersion: String) -> String? {
        guard let deviceVersion,
            let deviceComponents = versionComponents(in: deviceVersion),
            let sdkComponents = versionComponents(in: sdkVersion),
            comparesNewer(deviceComponents, than: sdkComponents)
        else { return nil }
        return sdkVersion
    }

    private static func versionComponents(in value: String) -> [Int]? {
        let version = value.prefix { $0.isNumber || $0 == "." }
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && Int($0) != nil }) else { return nil }
        return components.compactMap { Int($0) }
    }

    private static func comparesNewer(_ lhs: [Int], than rhs: [Int]) -> Bool {
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left > right }
        }
        return false
    }
}

/// Owns one loopback Appium server and WebDriver session per active device.
/// Separate ports keep WDA and UiAutomator2 forwarding isolated when two devices
/// run concurrently.
public actor AppiumSessionManager: AutomationSessionManaging {
    private struct ManagedSession {
        var session: AppiumSession
        var process: Process
        /// Held so the pipe stays open for as long as the server writes to it.
        var output: ProcessOutputTail
    }

    private struct OwnedDescendant: Sendable {
        var pid: pid_t
        var executablePath: String
        var startSeconds: UInt64
        var startMicroseconds: UInt64
    }

    public let runtime: AutomationRuntime
    public let store: AppiumSessionStore
    private let http: any HTTPRequestSending
    private let androidEndpointResolver: (any AndroidAutomationEndpointResolving)?
    private let commandRunner: any CommandRunning
    private let nodeLocator: (any NodeLocating)?
    private let appleSigning: AppleAutomationSigningConfiguration?
    private let usbmux: (any UsbmuxDeviceListing)?
    private var helpers: [DeviceID: Process] = [:]
    private var helperOutputs: [DeviceID: ProcessOutputTail] = [:]
    private var waiting: [DeviceID: DevicePrompt] = [:]
    private var managed: [DeviceID: ManagedSession] = [:]
    private var starting: [DeviceID: Process] = [:]
    private var preparationGenerations: [DeviceID: UUID] = [:]
    private var nextPort: UInt16 = 4_723

    static let sessionCreationTimeout: TimeInterval = 180
    /// A first build is slow, and iOS itself allows a minute for the passcode.
    static let helperStartTimeout: Duration = .seconds(300)

    public init(
        runtime: AutomationRuntime,
        store: AppiumSessionStore,
        http: any HTTPRequestSending = URLSessionHTTPClient(),
        androidEndpointResolver: (any AndroidAutomationEndpointResolving)? = nil,
        commandRunner: any CommandRunning = ProcessCommandRunner(),
        nodeLocator: (any NodeLocating)?,
        appleSigning: AppleAutomationSigningConfiguration? = AppleAutomationSigningLocator.currentProcess(),
        usbmux: (any UsbmuxDeviceListing)? = nil
    ) {
        self.runtime = runtime
        self.store = store
        self.http = http
        self.commandRunner = commandRunner
        self.nodeLocator = nodeLocator
        self.appleSigning = appleSigning
        self.usbmux = usbmux
        self.androidEndpointResolver =
            androidEndpointResolver
            ?? runtime.androidHomeURL.map {
                AndroidAutomationEndpointResolver(adbURL: $0.appendingPathComponent("platform-tools/adb"))
            }
    }

    public func prepare(device: FleetDevice) async throws -> AppiumSession {
        if let existing = managed[device.id] {
            let healthy = await probe(session: existing.session)
            guard managed[device.id]?.process === existing.process else {
                throw DeviceFleetError.cancelled
            }
            if healthy { return existing.session }
        }

        let generation = UUID()
        preparationGenerations[device.id] = generation
        await removeOwnedResources(deviceID: device.id)
        try ensureCurrentPreparation(generation, deviceID: device.id)

        let automationIdentifier: String
        let applePlatformVersion: String?
        if device.platform == .android {
            guard let androidEndpointResolver else {
                throw DeviceFleetError.transport(
                    "Android SDK platform-tools are required before Android automation can start"
                )
            }
            automationIdentifier = try await androidEndpointResolver.endpoint(for: device)
            try ensureCurrentPreparation(generation, deviceID: device.id)
            applePlatformVersion = nil
        } else {
            guard appleSigning != nil else {
                throw DeviceFleetError.macFault(.signingMissing, detail: nil)
            }
            automationIdentifier = device.nativeIdentifier
            applePlatformVersion = await applePlatformVersionOverride(for: device)
            try ensureCurrentPreparation(generation, deviceID: device.id)
        }

        let nodeDirectory = try await nodeLocator?.nodeDirectory()
        try ensureCurrentPreparation(generation, deviceID: device.id)

        let serverPort = try allocatePort()
        let automationPort = try allocatePort()
        let secondaryPort = try allocatePort()
        let baseURL = URL(string: "http://127.0.0.1:\(serverPort)/wd/hub")!
        let process = Process()
        process.executableURL = runtime.appiumExecutableURL
        process.arguments = ["--address", "127.0.0.1", "--port", String(serverPort), "--base-path", "/wd/hub"]
        var environment = ProcessInfo.processInfo.environment.merging(runtime.environment) { _, supplied in supplied }
        if let nodeDirectory {
            environment["PATH"] = [nodeDirectory.path, environment["PATH"]].compactMap { $0 }.joined(separator: ":")
        }
        process.environment = environment
        let output = ProcessOutputTail()
        process.standardOutput = output.pipe
        process.standardError = output.pipe
        do {
            try process.run()
            starting[device.id] = process
        } catch {
            throw DeviceFleetError.macFault(.helperMissing, detail: error.localizedDescription)
        }

        do {
            try await waitUntilReady(at: baseURL.appendingPathComponent("status"), process: process, output: output)
            try ensureCurrentPreparation(generation, deviceID: device.id)
            var helperURL: URL?
            if device.platform == .apple, let appleSigning, await needsHelperFromXcode(device) {
                try ensureCurrentPreparation(generation, deviceID: device.id)
                helperURL = try await startHelper(
                    on: device, signing: appleSigning, minimumVersion: applePlatformVersion ?? device.osVersion,
                    port: automationPort, generation: generation)
                try ensureCurrentPreparation(generation, deviceID: device.id)
            }
            let capabilities = Self.capabilities(
                for: device,
                automationIdentifier: automationIdentifier,
                automationPort: automationPort,
                secondaryPort: secondaryPort,
                appleSigning: appleSigning,
                applePlatformVersion: applePlatformVersion,
                helperURL: helperURL
            )
            let body = try JSONSerialization.data(withJSONObject: ["capabilities": ["alwaysMatch": capabilities]])
            let response: HTTPResponse
            do {
                response = try await Self.createSession(
                    http: http,
                    url: baseURL.appendingPathComponent("session"),
                    body: body
                )
            } catch {
                if Self.isRequestTimeout(error) {
                    // Xcode's own output says when it's stuck behind a lock screen.
                    if let need = AutomationFailureClassifier.deviceNeed(in: output.text) {
                        throw DeviceFleetError.deviceNeeds(
                            need, device: device.name, detail: AutomationFailureClassifier.tail(of: output.text))
                    }
                    throw Self.sessionCreationTimeoutError(for: device)
                }
                throw error
            }
            try ensureCurrentPreparation(generation, deviceID: device.id)
            guard starting[device.id] === process, process.isRunning else {
                throw DeviceFleetError.cancelled
            }
            guard (200..<300).contains(response.statusCode) else {
                throw AutomationFailureClassifier.sessionFailure(
                    AutomationFailureClassifier.message(fromAppiumResponse: response.data),
                    deviceName: device.name
                )
            }
            let json = try JSONSerialization.jsonObject(with: response.data) as? [String: Any]
            let value = json?["value"] as? [String: Any]
            guard let id = (value?["sessionId"] as? String) ?? (json?["sessionId"] as? String), !id.isEmpty else {
                throw DeviceFleetError.transport("Appium did not return a session identifier")
            }
            let session = AppiumSession(id: id, serverURL: baseURL)
            guard await probeWithRetry(session: session) else {
                throw DeviceFleetError.transport(
                    "Full control started on \(device.name), but the device then stopped answering"
                )
            }
            try ensureCurrentPreparation(generation, deviceID: device.id)
            guard starting[device.id] === process, process.isRunning else {
                throw DeviceFleetError.cancelled
            }
            await store.register(session, for: device.id)
            try ensureCurrentPreparation(generation, deviceID: device.id)
            guard starting[device.id] === process, process.isRunning else {
                await store.remove(for: device.id)
                throw DeviceFleetError.cancelled
            }
            starting.removeValue(forKey: device.id)
            managed[device.id] = ManagedSession(session: session, process: process, output: output)
            return session
        } catch {
            let ownsGeneration = preparationGenerations[device.id] == generation
            if ownsGeneration {
                preparationGenerations.removeValue(forKey: device.id)
                await store.remove(for: device.id)
            }
            if starting[device.id] === process {
                starting.removeValue(forKey: device.id)
            }
            waiting.removeValue(forKey: device.id)
            let helper = ownsGeneration ? helpers.removeValue(forKey: device.id) : nil
            await Self.terminate(process)
            if let helper { await Self.terminate(helper) }
            throw error
        }
    }

    public func waitingOn(deviceID: DeviceID) -> DevicePrompt? { waiting[deviceID] }

    /// True when the device is connected but isn't on the list Appium looks at.
    private func needsHelperFromXcode(_ device: FleetDevice) async -> Bool {
        guard let known = await usbmux?.devices() else { return false }
        return !known.contains { $0.udid.caseInsensitiveCompare(device.nativeIdentifier) == .orderedSame }
    }

    private func startHelper(
        on device: FleetDevice, signing: AppleAutomationSigningConfiguration, minimumVersion: String?,
        port: UInt16, generation: UUID
    ) async throws -> URL {
        let plan = AppleHelperPlan(
            device: device,
            projectURL: AppleHelperPlan.projectURL(in: runtime.appiumHomeURL),
            buildDirectory: AppleHelperPlan.buildDirectory(
                for: device, appIdentifier: Bundle.main.bundleIdentifier ?? "org.example.review.DeviceFleet"),
            signing: signing, minimumVersion: Self.majorAndMinor(of: minimumVersion ?? "17.0"), port: port)
        guard FileManager.default.fileExists(atPath: plan.projectURL.path) else {
            throw DeviceFleetError.macFault(.helperMissing, detail: "Not found: \(plan.projectURL.path)")
        }
        try FileManager.default.createDirectory(at: plan.buildDirectory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = plan.arguments
        process.environment = ProcessInfo.processInfo.environment.merging(plan.environment) { _, supplied in supplied }
        process.currentDirectoryURL = plan.projectURL.deletingLastPathComponent()
        let output = ProcessOutputTail(limit: 262_144)
        process.standardOutput = output.pipe
        process.standardError = output.pipe
        do {
            try process.run()
        } catch {
            throw DeviceFleetError.macFault(.buildFailed, detail: error.localizedDescription)
        }
        helpers[device.id] = process
        helperOutputs[device.id] = output
        defer { waiting.removeValue(forKey: device.id) }

        let clock = ContinuousClock()
        let deadline = clock.now + Self.helperStartTimeout
        var openedAt: ContinuousClock.Instant?
        while clock.now < deadline {
            try ensureCurrentPreparation(generation, deviceID: device.id)
            guard process.isRunning else {
                throw AppleHelperOutput.failure(await output.finalText(), deviceName: device.name)
            }
            switch AppleHelperOutput.stage(of: output.text) {
            case .building: break
            case .waitingForDevice:
                let opened = openedAt ?? clock.now
                openedAt = opened
                // Without a passcode to enter, the helper is ready in a second or two.
                if clock.now - opened > .seconds(3) { waiting[device.id] = .passcodeForFullControl }
            case .ready:
                return try await helperAddress(on: device, port: port)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw Self.sessionCreationTimeoutError(for: device)
    }

    private func helperAddress(on device: FleetDevice, port: UInt16) async throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(
            "device-fleet-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        for attempt in 0..<3 {
            if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
            _ = try? await commandRunner.run(
                CommandInvocation(
                    executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
                    arguments: AppleTunnel.arguments(udid: device.nativeIdentifier, outputPath: file.path)))
            if let data = try? Data(contentsOf: file), let address = AppleTunnel.address(in: data),
                let url = AppleTunnel.helperURL(address: address, port: port)
            {
                return url
            }
        }
        throw DeviceFleetError.transport(
            "Fleet’s helper started on \(device.name), but this Mac couldn’t find its address")
    }

    /// Xcode wants "18.7", not "18.7.7".
    static func majorAndMinor(of version: String) -> String {
        let parts = version.split(separator: ".").prefix(2)
        return parts.count == 2 ? parts.joined(separator: ".") : "\(version).0"
    }

    public func probe(deviceID: DeviceID) async -> Bool {
        guard let snapshot = managed[deviceID] else { return false }
        let healthy = await probe(session: snapshot.session)
        guard managed[deviceID]?.process === snapshot.process else { return false }
        if !healthy {
            preparationGenerations.removeValue(forKey: deviceID)
            await removeOwnedResources(deviceID: deviceID)
        }
        return healthy
    }

    public func stop(deviceID: DeviceID) async {
        preparationGenerations.removeValue(forKey: deviceID)
        await removeOwnedResources(deviceID: deviceID)
    }

    public func stopAll() async {
        let deviceIDs = Set(managed.keys).union(starting.keys).union(preparationGenerations.keys)
            .union(helpers.keys)
        preparationGenerations.removeAll()
        waiting.removeAll()
        helperOutputs.removeAll()

        var processes: [Process] = []
        for deviceID in deviceIDs {
            if let process = starting.removeValue(forKey: deviceID) { processes.append(process) }
            if let session = managed.removeValue(forKey: deviceID) { processes.append(session.process) }
            if let helper = helpers.removeValue(forKey: deviceID) { processes.append(helper) }
            await store.remove(for: deviceID)
        }
        await withTaskGroup(of: Void.self) { group in
            for process in processes {
                group.addTask { await Self.terminate(process) }
            }
        }
    }

    func ownedProcessCount() -> Int {
        managed.count + starting.count + helpers.count
    }

    private func ensureCurrentPreparation(_ generation: UUID, deviceID: DeviceID) throws {
        try Task.checkCancellation()
        guard preparationGenerations[deviceID] == generation else {
            throw DeviceFleetError.cancelled
        }
    }

    private func removeOwnedResources(deviceID: DeviceID) async {
        let startingProcess = starting.removeValue(forKey: deviceID)
        let managedSession = managed.removeValue(forKey: deviceID)
        let helper = helpers.removeValue(forKey: deviceID)
        helperOutputs.removeValue(forKey: deviceID)
        waiting.removeValue(forKey: deviceID)
        // Remove the externally visible session before yielding for process
        // cleanup so an older stop cannot erase a replacement's registration.
        await store.remove(for: deviceID)
        if let startingProcess { await Self.terminate(startingProcess) }
        if let managedSession { await Self.terminate(managedSession.process) }
        if let helper { await Self.terminate(helper) }
    }

    private func probe(session: AppiumSession) async -> Bool {
        let http = self.http
        let endpoint = AppiumSessionHealth.endpoint(for: session)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                guard !Task.isCancelled,
                    let response = try? await http.send(
                        method: "GET", url: endpoint, body: nil, timeoutInterval: 3)
                else { return false }
                return AppiumSessionHealth.isHealthy(response)
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func probeWithRetry(session: AppiumSession) async -> Bool {
        for attempt in 0..<3 {
            if Task.isCancelled { return false }
            if await probe(session: session) { return true }
            if attempt < 2 { try? await Task.sleep(for: .milliseconds(100)) }
        }
        return false
    }

    private func applePlatformVersionOverride(for device: FleetDevice) async -> String? {
        let invocation = CommandInvocation(
            executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["--sdk", "iphoneos", "--show-sdk-version"]
        )
        guard let result = try? await commandRunner.run(invocation).requireSuccess(for: invocation) else {
            return nil
        }
        let sdkVersion = result.standardOutputString.trimmed
        guard !sdkVersion.isEmpty else { return nil }
        return AppleAutomationPlatformVersion.override(deviceVersion: device.osVersion, sdkVersion: sdkVersion)
    }

    private func waitUntilReady(
        at statusURL: URL, process: Process, output: ProcessOutputTail
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        while clock.now < deadline {
            try Task.checkCancellation()
            if !process.isRunning {
                throw AutomationFailureClassifier.serverStartFailure(output: await output.finalText())
            }
            if let response = try? await http.send(
                method: "GET", url: statusURL, body: nil, timeoutInterval: 1),
                (200..<300).contains(response.statusCode)
            {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DeviceFleetError.macFault(
            .helperSlow, detail: AutomationFailureClassifier.tail(of: output.text))
    }

    private nonisolated static func terminate(_ process: Process) async {
        guard process.isRunning else { return }
        let descendants = ownedDescendants(of: process.processIdentifier)
        // Appium handles SIGINT by deleting sessions and stopping the
        // xcodebuild/adb helpers it owns. Give that handler time to finish
        // before escalating; a near-immediate SIGKILL can orphan WDA builds.
        process.interrupt()
        if await waitForExit(process, descendants: descendants, attempts: 50, interval: .milliseconds(100)) {
            return
        }
        signal(SIGTERM, to: process, descendants: descendants)
        if await waitForExit(process, descendants: descendants, attempts: 20, interval: .milliseconds(100)) {
            return
        }
        signal(SIGKILL, to: process, descendants: descendants)
    }

    private nonisolated static func waitForExit(
        _ process: Process,
        descendants: [OwnedDescendant],
        attempts: Int,
        interval: Duration
    ) async -> Bool {
        for _ in 0..<attempts {
            if !process.isRunning, descendants.allSatisfy({ !isSameProcess($0) }) { return true }
            // Cleanup also runs from cancelled prepare tasks. A detached delay
            // preserves the grace period instead of immediately falling
            // through to SIGKILL when the caller is already cancelled.
            await Task.detached {
                try? await Task.sleep(for: interval)
            }.value
        }
        return !process.isRunning && descendants.allSatisfy { !isSameProcess($0) }
    }

    private nonisolated static func signal(
        _ signal: Int32,
        to process: Process,
        descendants: [OwnedDescendant]
    ) {
        if process.isRunning { Darwin.kill(process.processIdentifier, signal) }
        for descendant in descendants where isSameProcess(descendant) {
            Darwin.kill(descendant.pid, signal)
        }
    }

    private nonisolated static func ownedDescendants(of rootPID: pid_t) -> [OwnedDescendant] {
        var result: [OwnedDescendant] = []
        var pending = [rootPID]
        var visited = Set<pid_t>()
        while let parent = pending.popLast() {
            for child in directChildPIDs(of: parent) where visited.insert(child).inserted {
                pending.append(child)
                if let identity = processIdentity(of: child) {
                    result.append(
                        OwnedDescendant(
                            pid: child,
                            executablePath: identity.executablePath,
                            startSeconds: identity.startSeconds,
                            startMicroseconds: identity.startMicroseconds
                        )
                    )
                }
            }
        }
        return result
    }

    private nonisolated static func directChildPIDs(of parent: pid_t) -> [pid_t] {
        let requiredCount = proc_listchildpids(parent, nil, 0)
        guard requiredCount > 0 else { return [] }
        var capacity = Int(requiredCount) + 16
        while true {
            var values = [pid_t](repeating: 0, count: capacity)
            let returnedCount = values.withUnsafeMutableBytes { bytes in
                proc_listchildpids(parent, bytes.baseAddress, Int32(bytes.count))
            }
            guard returnedCount > 0 else { return [] }
            if Int(returnedCount) < capacity {
                return Array(values.prefix(Int(returnedCount))).filter { $0 > 0 }
            }
            capacity *= 2
        }
    }

    private nonisolated static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4_096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private nonisolated static func isSameProcess(_ process: OwnedDescendant) -> Bool {
        guard let identity = processIdentity(of: process.pid) else { return false }
        return identity.executablePath == process.executablePath
            && identity.startSeconds == process.startSeconds
            && identity.startMicroseconds == process.startMicroseconds
    }

    private nonisolated static func processIdentity(
        of pid: pid_t
    ) -> (executablePath: String, startSeconds: UInt64, startMicroseconds: UInt64)? {
        guard let executablePath = executablePath(of: pid) else { return nil }
        var information = proc_bsdinfo()
        let byteCount = withUnsafeMutablePointer(to: &information) { pointer in
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, pointer, Int32(MemoryLayout<proc_bsdinfo>.size))
        }
        guard byteCount == MemoryLayout<proc_bsdinfo>.size else { return nil }
        return (
            executablePath,
            UInt64(information.pbi_start_tvsec),
            UInt64(information.pbi_start_tvusec)
        )
    }

    static func createSession(
        http: any HTTPRequestSending,
        url: URL,
        body: Data
    ) async throws -> HTTPResponse {
        try await http.send(
            method: "POST",
            url: url,
            body: body,
            timeoutInterval: sessionCreationTimeout
        )
    }

    static func sessionCreationTimeoutError(for device: FleetDevice) -> DeviceFleetError {
        switch device.platform {
        case .apple:
            .transport(
                "WebDriverAgent did not finish starting on \(device.name) within 180 seconds."
            )
        case .android:
            .transport(
                "Android automation did not finish starting on \(device.name) within 180 seconds."
            )
        }
    }

    private static func isRequestTimeout(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == NSURLErrorDomain && error.code == NSURLErrorTimedOut
    }

    static func capabilities(
        for device: FleetDevice,
        automationIdentifier: String,
        automationPort: UInt16,
        secondaryPort: UInt16,
        appleSigning: AppleAutomationSigningConfiguration? = nil,
        applePlatformVersion: String? = nil,
        helperURL: URL? = nil
    ) -> [String: Any] {
        switch device.platform {
        case .apple:
            if let helperURL {
                // The helper is already running, so Appium has nothing to build
                // or sign. Its log capture needs the older device list, and so
                // does its video port, which is fatal to ask for and optional
                // when left out.
                return [
                    "platformName": "iOS",
                    "appium:automationName": "XCUITest",
                    "appium:udid": automationIdentifier,
                    "appium:platformVersion": majorAndMinor(of: device.osVersion ?? applePlatformVersion ?? "17.0"),
                    "appium:webDriverAgentUrl": helperURL.absoluteString,
                    "appium:newCommandTimeout": 120,
                    "appium:skipLogCapture": true,
                ]
            }
            var capabilities: [String: Any] = [
                "platformName": "iOS",
                "appium:automationName": "XCUITest",
                "appium:udid": automationIdentifier,
                "appium:wdaLocalPort": Int(automationPort),
                "appium:mjpegServerPort": Int(secondaryPort),
                "appium:newCommandTimeout": 120,
                "appium:showXcodeLog": true,
            ]
            if let appleSigning {
                capabilities["appium:xcodeOrgId"] = appleSigning.teamIdentifier
                capabilities["appium:xcodeSigningId"] = appleSigning.signingIdentity
                capabilities["appium:updatedWDABundleId"] = appleSigning.updatedWDABundleIdentifier
                capabilities["appium:allowProvisioningDeviceRegistration"] =
                    appleSigning.allowProvisioningDeviceRegistration
            }
            if let applePlatformVersion {
                capabilities["appium:platformVersion"] = applePlatformVersion
            }
            return capabilities
        case .android:
            return [
                "platformName": "Android",
                "appium:automationName": "UiAutomator2",
                "appium:udid": automationIdentifier,
                "appium:systemPort": Int(automationPort),
                "appium:mjpegServerPort": Int(secondaryPort),
                "appium:newCommandTimeout": 120,
            ]
        }
    }

    private func allocatePort() throws -> UInt16 {
        for _ in 0..<60_000 {
            let candidate = nextPort
            nextPort = nextPort == 65_000 ? 4_723 : nextPort + 1
            if Self.canBind(port: candidate) { return candidate }
        }
        throw DeviceFleetError.transport("No loopback port is available for Appium")
    }

    private static func canBind(port: UInt16) -> Bool {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = port.bigEndian
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bound == 0
    }
}

public struct AppiumClient: Sendable {
    public let http: any HTTPRequestSending
    public let sessions: AppiumSessionStore

    public init(http: any HTTPRequestSending = URLSessionHTTPClient(), sessions: AppiumSessionStore) {
        self.http = http
        self.sessions = sessions
    }

    public func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        guard let session = await sessions.session(for: device.id) else {
            throw DeviceFleetError.appiumSessionUnavailable(device.id)
        }
        let root = session.serverURL
            .appendingPathComponent("session")
            .appendingPathComponent(session.id)

        switch command {
        case .readPreferences, .setAppearance, .setAndroidNightMode, .adjustTextSize, .setTextScale, .adjustVolume,
            .adjustBrightness, .setVolume, .setBrightness:
            return try await executePreferences(command, on: device, root: root)
        case let .screenshot(destinationPath):
            let value = try await requestValue(method: "GET", url: root.appendingPathComponent("screenshot"), body: nil)
            guard let encoded = value as? String, let data = Data(base64Encoded: encoded) else {
                throw DeviceFleetError.transport("Appium returned an invalid screenshot")
            }
            let destination = URL(fileURLWithPath: destinationPath)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
            return DeviceCommandOutput(message: "Screenshot saved", evidencePath: destination.path)
        case .inspectUI:
            let value = try await requestValue(method: "GET", url: root.appendingPathComponent("source"), body: nil)
            return DeviceCommandOutput(message: "Interface inspected", payload: value as? String)
        case let .tap(point):
            let body: [String: Any] = [
                "actions": [
                    [
                        "type": "pointer", "id": "finger", "parameters": ["pointerType": "touch"],
                        "actions": [
                            ["type": "pointerMove", "duration": 0, "x": point.x, "y": point.y, "origin": "viewport"],
                            ["type": "pointerDown", "button": 0],
                            ["type": "pause", "duration": 80],
                            ["type": "pointerUp", "button": 0],
                        ],
                    ]
                ]
            ]
            _ = try await requestValue(method: "POST", url: root.appendingPathComponent("actions"), body: body)
            return DeviceCommandOutput(message: "Tap completed")
        case let .typeText(text):
            let actions = text.flatMap { character -> [[String: Any]] in
                [
                    ["type": "keyDown", "value": String(character)],
                    ["type": "keyUp", "value": String(character)],
                ]
            }
            let body: [String: Any] = ["actions": [["type": "key", "id": "keyboard", "actions": actions]]]
            _ = try await requestValue(method: "POST", url: root.appendingPathComponent("actions"), body: body)
            return DeviceCommandOutput(message: "Text entered")
        case let .scroll(direction, distance):
            let rectValue = try await requestValue(
                method: "GET", url: root.appendingPathComponent("window/rect"), body: nil)
            guard
                let rect = rectValue as? [String: Any],
                let width = (rect["width"] as? NSNumber)?.doubleValue,
                let height = (rect["height"] as? NSNumber)?.doubleValue,
                width > 0, height > 0
            else { throw DeviceFleetError.transport("Appium returned an invalid window rectangle") }
            let start = ScreenPoint(x: width * 0.5, y: height * 0.5)
            let travel = min(width, height) * distance
            let delta: ScreenPoint
            switch direction {
            case .up: delta = ScreenPoint(x: 0, y: -travel)
            case .down: delta = ScreenPoint(x: 0, y: travel)
            case .left: delta = ScreenPoint(x: -travel, y: 0)
            case .right: delta = ScreenPoint(x: travel, y: 0)
            }
            let body: [String: Any] = [
                "actions": [
                    [
                        "type": "pointer", "id": "finger", "parameters": ["pointerType": "touch"],
                        "actions": [
                            ["type": "pointerMove", "duration": 0, "x": start.x, "y": start.y, "origin": "viewport"],
                            ["type": "pointerDown", "button": 0],
                            [
                                "type": "pointerMove", "duration": 350,
                                "x": min(max(start.x + delta.x, 1), width - 1),
                                "y": min(max(start.y + delta.y, 1), height - 1), "origin": "viewport",
                            ],
                            ["type": "pointerUp", "button": 0],
                        ],
                    ]
                ]
            ]
            _ = try await requestValue(method: "POST", url: root.appendingPathComponent("actions"), body: body)
            return DeviceCommandOutput(message: "Scroll completed")
        case .lock:
            _ = try await requestValue(
                method: "POST", url: root.appendingPathComponent("appium/device/lock"), body: [:])
            return DeviceCommandOutput(message: "Device locked")
        case .unlock:
            _ = try await requestValue(
                method: "POST", url: root.appendingPathComponent("appium/device/unlock"), body: [:])
            return DeviceCommandOutput(message: "Unlock requested; a secure passcode may still require manual entry")
        case .openURL, .installApp, .launchApp, .restart, .shutdown:
            throw DeviceFleetError.unsupportedCapability(command.capability, device: device.id)
        }
    }

    func requestValue(method: String, url: URL, body: [String: Any]?) async throws -> Any? {
        let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let response = try await http.send(method: method, url: url, body: bodyData)
        guard (200..<300).contains(response.statusCode) else {
            throw DeviceFleetError.transport(
                "Appium returned HTTP \(response.statusCode): "
                    + AutomationFailureClassifier.message(fromAppiumResponse: response.data))
        }
        guard !response.data.isEmpty else { return nil }
        let json = try JSONSerialization.jsonObject(with: response.data) as? [String: Any]
        return json?["value"]
    }
}

public struct AppleDeviceAdapter: DeviceAdapting {
    public let platform = DevicePlatform.apple
    public let runner: any CommandRunning
    public let appium: AppiumClient
    public let xcrunURL: URL
    public let older: OlderApplePhones?

    public init(
        runner: any CommandRunning = ProcessCommandRunner(),
        appium: AppiumClient,
        xcrunURL: URL = URL(fileURLWithPath: "/usr/bin/xcrun"),
        older: OlderApplePhones? = nil
    ) {
        self.older = older
        self.runner = runner
        self.appium = appium
        self.xcrunURL = xcrunURL
    }

    public func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        if device.isOlderApple, let older { return try await older.execute(command, on: device) }
        if let invocation = try Self.commandInvocation(for: command, device: device, xcrunURL: xcrunURL) {
            if case let .screenshot(path) = command {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            let result = try (await runner.run(invocation)).requireSuccess(for: invocation)
            if case let .screenshot(destinationPath) = command {
                return DeviceCommandOutput(message: "Screenshot saved", evidencePath: destinationPath)
            }
            return DeviceCommandOutput(
                message: result.standardOutputString.trimmed.nonEmpty ?? command.activityDescription)
        }
        return try await appium.execute(command, on: device)
    }

    public static func commandInvocation(
        for command: DeviceCommand,
        device: FleetDevice,
        xcrunURL: URL = URL(fileURLWithPath: "/usr/bin/xcrun")
    ) throws -> CommandInvocation? {
        let prefix = ["devicectl", "device"]
        let arguments: [String]
        switch command {
        case let .openURL(url):
            arguments =
                prefix + [
                    "process", "launch", "--device", device.nativeIdentifier, "--payload-url", url,
                    "com.apple.mobilesafari",
                ]
        case let .installApp(artifact):
            arguments = prefix + ["install", "app", "--device", device.nativeIdentifier, artifact.path]
        case let .launchApp(identifier):
            arguments = prefix + ["process", "launch", "--device", device.nativeIdentifier, identifier]
        case let .screenshot(destinationPath):
            arguments =
                prefix + [
                    "capture", "screenshot", "--device", device.nativeIdentifier, "--destination", destinationPath,
                ]
        case .restart:
            arguments = prefix + ["reboot", "--device", device.nativeIdentifier]
        case .shutdown:
            throw DeviceFleetError.unsupportedCapability(.shutdown, device: device.id)
        case .readPreferences, .setAppearance, .setAndroidNightMode, .adjustTextSize, .setTextScale, .adjustVolume,
            .adjustBrightness, .setVolume, .setBrightness, .inspectUI, .tap,
            .typeText, .scroll,
            .lock, .unlock:
            return nil
        }
        return CommandInvocation(executableURL: xcrunURL, arguments: arguments)
    }
}

public struct AndroidDeviceAdapter: DeviceAdapting {
    public let platform = DevicePlatform.android
    public let runner: any CommandRunning
    public let appium: AppiumClient
    public let adbURL: URL

    public init(runner: any CommandRunning = ProcessCommandRunner(), appium: AppiumClient, adbURL: URL) {
        self.runner = runner
        self.appium = appium
        self.adbURL = adbURL
    }

    public func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        if command.isPreferencesCommand {
            return try await executePreferences(command, on: device)
        }
        let invocations = Self.commandInvocations(for: command, device: device, adbURL: adbURL)
        guard !invocations.isEmpty else { return try await appium.execute(command, on: device) }
        var lastOutput = ""
        for invocation in invocations {
            let result = try (await runner.run(invocation)).requireSuccess(for: invocation)
            if case let .screenshot(destinationPath) = command {
                let destination = URL(fileURLWithPath: destinationPath)
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try result.standardOutput.write(to: destination, options: .atomic)
                return DeviceCommandOutput(message: "Screenshot saved", evidencePath: destination.path)
            }
            lastOutput = result.standardOutputString.trimmed
        }
        return DeviceCommandOutput(message: lastOutput.nonEmpty ?? command.activityDescription)
    }

    public static func commandInvocations(
        for command: DeviceCommand, device: FleetDevice, adbURL: URL
    ) -> [CommandInvocation] {
        let prefix = ["-s", device.nativeIdentifier]
        let arguments: [[String]]
        switch command {
        case let .openURL(url):
            arguments = [prefix + ["shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", url]]
        case let .installApp(artifact):
            arguments = [prefix + ["install", "-r", artifact.path]]
        case let .launchApp(identifier):
            arguments = [prefix + ["shell", "monkey", "-p", identifier, "-c", "android.intent.category.LAUNCHER", "1"]]
        case .screenshot:
            arguments = [prefix + ["exec-out", "screencap", "-p"]]
        case .lock:
            arguments = [prefix + ["shell", "input", "keyevent", "KEYCODE_SLEEP"]]
        case .unlock:
            arguments = [
                prefix + ["shell", "input", "keyevent", "KEYCODE_WAKEUP"],
                prefix + ["shell", "wm", "dismiss-keyguard"],
            ]
        case .restart:
            arguments = [prefix + ["reboot"]]
        case .shutdown:
            arguments = [prefix + ["shell", "reboot", "-p"]]
        case .readPreferences, .setAppearance, .setAndroidNightMode, .adjustTextSize, .setTextScale, .adjustVolume,
            .adjustBrightness, .setVolume, .setBrightness, .inspectUI, .tap,
            .typeText, .scroll:
            return []
        }
        return arguments.map { CommandInvocation(executableURL: adbURL, arguments: $0) }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nonEmpty: String? { isEmpty ? nil : self }
}
