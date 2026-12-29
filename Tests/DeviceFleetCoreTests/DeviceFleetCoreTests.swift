import Darwin
import Foundation
import Testing

@testable import DeviceFleetCore

@Test func appleDiscoveryParsesPhysicalPhonesAndTabletsIncludingUnavailable() throws {
    let json = """
        {"result":{"devices":[
          {"hardwareProperties":{"reality":"physical","deviceType":"iPhone","udid":"PHONE-UDID","marketingName":"iPhone 15 Pro","productType":"iPhone16,1"},"deviceProperties":{"name":"Daily phone","osVersionNumber":"27.0","developerModeStatus":"enabled"},"connectionProperties":{"pairingState":"paired","transportType":"localNetwork","lastConnectionDate":"2026-09-05T04:42:00Z"}},
          {"hardwareProperties":{"reality":"physical","deviceType":"iPad","udid":"IPAD-UDID","marketingName":"iPad mini (6th generation)"},"deviceProperties":{"name":"Test iPad","osVersionNumber":"26.5","developerModeStatus":"enabled"},"connectionProperties":{"pairingState":"paired","tunnelState":"unavailable"}},
          {"hardwareProperties":{"reality":"simulated","deviceType":"iPhone","udid":"SIM"},"deviceProperties":{},"connectionProperties":{}},
          {"hardwareProperties":{"reality":"physical","deviceType":"AppleTV","udid":"TV"},"deviceProperties":{},"connectionProperties":{}}
        ]}}
        """
    let observed = Date(timeIntervalSince1970: 1_000)
    let devices = try AppleDeviceDiscovery.parse(Data(json.utf8), observedAt: observed)

    #expect(devices.count == 2)
    let phone = try #require(devices.first { $0.nativeIdentifier == "PHONE-UDID" })
    #expect(phone.id == DeviceID(rawValue: "apple:PHONE-UDID"))
    #expect(phone.connections == [.wifi])
    #expect(phone.lastSeen == observed)
    #expect(phone.formFactor == .phone)
    let tablet = try #require(devices.first { $0.nativeIdentifier == "IPAD-UDID" })
    #expect(tablet.connections.isEmpty)
    #expect(tablet.readiness == .offline)
    #expect(tablet.formFactor == .tablet)
}

@Test func androidDiscoveryParsesNetworkUSBAndAuthorisationStates() throws {
    let output = """
        List of devices attached
        192.0.2.10:5555 device product:husky model:Pixel_8_Pro device:husky transport_id:3
        adb-SAMPLE0000-demo00 (2)._adb-tls-connect._tcp device product:redfin model:Pixel_5 device:redfin transport_id:5
        SAMPLE0003 unauthorized usb:1-2 product:a14 model:Galaxy_A14 device:a14 transport_id:4

        """
    let devices = AndroidDeviceDiscovery.parse(output, observedAt: Date(timeIntervalSince1970: 2_000))
    #expect(devices.count == 3)
    let pixel = try #require(devices.first { $0.nativeIdentifier.hasPrefix("192.") })
    #expect(pixel.connections == [.wifi])
    #expect(pixel.model == "Pixel 8 Pro")
    let pairedPixel = try #require(devices.first { $0.nativeIdentifier.contains("_adb-tls-connect") })
    #expect(pairedPixel.connections == [.wifi])
    #expect(pairedPixel.id == DeviceID(rawValue: "android:SAMPLE0000"))
    #expect(pairedPixel.nativeIdentifier == "adb-SAMPLE0000-demo00 (2)._adb-tls-connect._tcp")
    let galaxy = try #require(devices.first { $0.nativeIdentifier == "SAMPLE0003" })
    #expect(galaxy.connections.isEmpty)
    #expect(galaxy.readiness == .needsAttention)
    #expect(galaxy.statusDetail?.contains("Authorise") == true)

    let properties = AndroidDeviceDiscovery.parseProperties(
        """
        [ro.build.version.release]: [15]
        [ro.build.version.sdk]: [35]
        [ro.product.cpu.abilist]: [arm64-v8a,armeabi-v7a]
        """)
    #expect(properties["ro.build.version.sdk"] == "35")
}

@Test func androidDiscoveryUsesCompleteSpacedMDNSEndpointForEnrichment() async throws {
    let service = "adb-SAMPLE0000-demo00 (2)._adb-tls-connect._tcp"
    let listing = """
        List of devices attached
        \(service) device product:redfin model:Pixel_5 device:redfin transport_id:8

        """
    let properties = """
        [ro.serialno]: [SAMPLE0000]
        [ro.build.version.release]: [15]
        """
    let runner = AndroidFixtureRunner(
        responses: [
            "devices -l": listing,
            "-s \(service) shell getprop": properties,
        ])

    let devices = try await AndroidDeviceDiscovery(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb")
    ).discover()
    let pixel = try #require(devices.first)
    #expect(devices.count == 1)
    #expect(pixel.id == DeviceID(rawValue: "android:SAMPLE0000"))
    #expect(pixel.nativeIdentifier == service)
    #expect(pixel.osVersion == "15")
    #expect(pixel.isReachable)
    #expect(pixel.statusDetail?.contains("could not be read") != true)
}

@Test func androidDiscoveryDeduplicatesUSBAndWiFiUsingStableIdentity() async throws {
    let adb = URL(fileURLWithPath: "/android/adb")
    let listing = """
        List of devices attached
        SAMPLE0003 device model:Galaxy_S24 device:e1q transport_id:1
        192.0.2.15:37123 device model:Galaxy_S24 device:e1q transport_id:2

        """
    let properties = """
        [ro.serialno]: [SAMPLE0003]
        [ro.build.version.release]: [15]
        [ro.build.version.sdk]: [35]
        [ro.product.cpu.abilist]: [arm64-v8a]
        """
    let runner = AndroidFixtureRunner(
        responses: [
            "devices -l": listing,
            "-s SAMPLE0003 shell getprop": properties,
            "-s 192.0.2.15:37123 shell getprop": properties,
        ])
    let devices = try await AndroidDeviceDiscovery(runner: runner, adbURL: adb).discover()
    let device = try #require(devices.first)
    #expect(devices.count == 1)
    #expect(device.id == DeviceID(rawValue: "android:SAMPLE0003"))
    #expect(device.connections == [.usb, .wifi])
    #expect(device.nativeIdentifier == "192.0.2.15:37123")

    let changedRunner = AndroidFixtureRunner(
        responses: [
            "devices -l": "List of devices attached\n192.0.2.17:44001 device model:Galaxy_S24\n",
            "-s 192.0.2.17:44001 shell getprop": properties,
        ])
    let changed = try await AndroidDeviceDiscovery(runner: changedRunner, adbURL: adb).discover()
    #expect(changed.first?.id == device.id)
    #expect(changed.first?.nativeIdentifier == "192.0.2.17:44001")
}

@Test func androidDiscoveryPreservesOtherDevicesWhenEnrichmentFails() async throws {
    let listing = """
        List of devices attached
        GOOD device model:Good
        BAD device model:Bad

        """
    let runner = AndroidFixtureRunner(
        responses: [
            "devices -l": listing,
            "-s GOOD shell getprop": "[ro.serialno]: [GOOD-STABLE]",
        ])
    let devices = try await AndroidDeviceDiscovery(
        runner: runner, adbURL: URL(fileURLWithPath: "/android/adb")
    ).discover()
    #expect(devices.count == 2)
    #expect(devices.contains { $0.id == DeviceID(rawValue: "android:GOOD-STABLE") })
    let failed = try #require(devices.first { $0.nativeIdentifier == "BAD" })
    #expect(failed.readiness == .needsAttention)
    #expect(failed.statusDetail?.contains("could not be read") == true)
}

@Test func compositeDiscoveryReturnsSuccessfulSourcesAndThrowsWhenAllFail() async throws {
    let expected = fixtureDevice(id: "apple")
    let partial = CompositeDeviceDiscovery(sources: [
        ThrowingDiscovery(), FixtureDiscovery(devices: [expected]),
    ])
    #expect(try await partial.discover().map(\.id) == [expected.id])

    let failed = CompositeDeviceDiscovery(sources: [ThrowingDiscovery(), ThrowingDiscovery()])
    await #expect(throws: DeviceFleetError.self) { try await failed.discover() }
}

@Test func inventoryPersistsEnrollmentAndRemembersOfflineDevices() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("inventory.json")
    let store = DeviceInventoryStore(fileURL: file)
    var phone = fixtureDevice(id: "one")
    phone.isEnrolled = true
    phone.isAutomationReady = true
    phone.recomputeReadiness()
    _ = try await store.reconcile(discovered: [phone], at: Date(timeIntervalSince1970: 100))
    var named = try #require(try await store.device(id: phone.id))
    named.name = "Lab phone"
    named.customName = "Lab phone"
    _ = try await store.update(named)
    var rediscovered = phone
    rediscovered.name = "Phone from ADB"
    _ = try await store.reconcile(discovered: [rediscovered], at: Date(timeIntervalSince1970: 150))
    _ = try await store.reconcile(discovered: [], at: Date(timeIntervalSince1970: 200))

    let reloaded = DeviceInventoryStore(fileURL: file)
    let saved = try #require(try await reloaded.devices().first)
    #expect(saved.isEnrolled)
    #expect(saved.readiness == .offline)
    #expect(saved.lastSeen == Date(timeIntervalSince1970: 150))
    #expect(saved.name == "Lab phone")
}

@Test func inventoryMigratesLegacyAndroidMDNSIdentityAndMergesDuplicateRecords() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("inventory.json")
    let serial = "SAMPLE0000"
    let service = "adb-SAMPLE0000-demo00 (2)._adb-tls-connect._tcp"
    let canonicalID = DeviceID(rawValue: "android:\(serial)")

    let canonical = FleetDevice(
        id: canonicalID,
        nativeIdentifier: serial,
        name: "Bench Pixel",
        customName: "Bench Pixel",
        model: "Pixel 5",
        platform: .android,
        formFactor: .phone,
        osVersion: "14",
        sdkLevel: 34,
        architectures: ["arm64-v8a"],
        connections: [.usb],
        capabilities: FleetDevice.baselineCapabilities(for: .android).union([.lock]),
        lastSeen: Date(timeIntervalSince1970: 100),
        lastConnection: Date(timeIntervalSince1970: 100),
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: true,
        isEnrolled: true
    )
    let legacy = FleetDevice(
        id: DeviceID(rawValue: "android:\(service)"),
        nativeIdentifier: service,
        name: "Google Pixel 5",
        model: "Google Pixel 5",
        platform: .android,
        formFactor: .phone,
        osVersion: "15",
        sdkLevel: 35,
        architectures: ["armeabi-v7a"],
        connections: [.wifi],
        capabilities: FleetDevice.baselineCapabilities(for: .android).union([.restart]),
        lastSeen: Date(timeIntervalSince1970: 200),
        lastConnection: Date(timeIntervalSince1970: 200),
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: true,
        isEnrolled: false
    )
    let truncatedService = "adb-SAMPLE0000-demo00"
    let truncated = FleetDevice(
        id: DeviceID(rawValue: "android:\(truncatedService)"),
        nativeIdentifier: truncatedService,
        name: "Android device",
        model: "Android device",
        platform: .android,
        formFactor: .phone,
        statusDetail: "ADB reports (2)._adb-tls-connect._tcp",
        capabilities: FleetDevice.baselineCapabilities(for: .android),
        isPaired: true,
        isDeveloperModeEnabled: false,
        isAutomationReady: false,
        isEnrolled: false
    )
    let unrelated = FleetDevice(
        id: DeviceID(rawValue: "android:adb-test-device"),
        nativeIdentifier: "adb-test-device",
        name: "Unrelated Android",
        model: "Android",
        platform: .android,
        formFactor: .phone,
        capabilities: FleetDevice.baselineCapabilities(for: .android),
        isPaired: true,
        isDeveloperModeEnabled: false,
        isAutomationReady: false,
        isEnrolled: false
    )
    let unrelatedCanonical = FleetDevice(
        id: DeviceID(rawValue: "android:test"),
        nativeIdentifier: "test",
        name: "Canonical test device",
        model: "Android",
        platform: .android,
        formFactor: .phone,
        capabilities: FleetDevice.baselineCapabilities(for: .android),
        isPaired: true,
        isDeveloperModeEnabled: false,
        isAutomationReady: false,
        isEnrolled: false
    )
    let data = try JSONEncoder.fleet.encode(
        PersistedInventoryFixture(
            schemaVersion: 1,
            devices: [canonical, legacy, truncated, unrelated, unrelatedCanonical]
        ))
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try data.write(to: file, options: .atomic)

    let migratedDevices = try await DeviceInventoryStore(fileURL: file).devices()
    #expect(migratedDevices.count == 3)
    let migrated = try #require(migratedDevices.first { $0.id == canonicalID })
    #expect(migrated.id == canonicalID)
    #expect(migrated.nativeIdentifier == service)
    #expect(migrated.name == "Bench Pixel")
    #expect(migrated.customName == "Bench Pixel")
    #expect(migrated.osVersion == "15")
    #expect(migrated.sdkLevel == 35)
    #expect(migrated.architectures == ["arm64-v8a", "armeabi-v7a"])
    #expect(migrated.connections == [.usb, .wifi])
    #expect(migrated.capabilities.isSuperset(of: [.lock, .restart]))
    #expect(migrated.isEnrolled)
    #expect(!migrated.isAutomationReady)
    #expect(migrated.readiness == .online)
    #expect(migratedDevices.contains { $0.id == DeviceID(rawValue: "android:adb-test-device") })
    #expect(migratedDevices.contains { $0.id == DeviceID(rawValue: "android:test") })

    let persisted = try JSONDecoder.fleet.decode(PersistedInventoryFixture.self, from: Data(contentsOf: file))
    let expectedIDs: Set<DeviceID> = [
        canonicalID, DeviceID(rawValue: "android:adb-test-device"), DeviceID(rawValue: "android:test"),
    ]
    #expect(Set(persisted.devices.map(\.id)) == expectedIDs)
    #expect(
        Set(try await DeviceInventoryStore(fileURL: file).devices().map(\.id))
            == expectedIDs)
}

@Test func inventoryMergesTruncatedAndroidRecordWhenCanonicalDiscoveryArrivesLater() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("inventory.json")
    let serial = "SAMPLE0000"
    let truncatedService = "adb-SAMPLE0000-demo00"
    let fullService = "adb-SAMPLE0000-demo00 (2)._adb-tls-connect._tcp"
    let canonicalID = DeviceID(rawValue: "android:\(serial)")
    let truncated = FleetDevice(
        id: DeviceID(rawValue: "android:\(truncatedService)"),
        nativeIdentifier: truncatedService,
        name: "Pixel 5",
        model: "Pixel 5",
        platform: .android,
        formFactor: .phone,
        statusDetail: "ADB reports (2)._adb-tls-connect._tcp",
        capabilities: FleetDevice.baselineCapabilities(for: .android),
        isPaired: true,
        isDeveloperModeEnabled: false,
        isAutomationReady: false,
        isEnrolled: false
    )
    let data = try JSONEncoder.fleet.encode(
        PersistedInventoryFixture(schemaVersion: 1, devices: [truncated]))
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try data.write(to: file, options: .atomic)

    let store = DeviceInventoryStore(fileURL: file)
    #expect(try await store.devices().map(\.id) == [truncated.id])

    let observedAt = Date(timeIntervalSince1970: 300)
    let discovered = FleetDevice(
        id: canonicalID,
        nativeIdentifier: fullService,
        name: "Pixel 5",
        model: "Pixel 5",
        platform: .android,
        formFactor: .phone,
        osVersion: "15",
        sdkLevel: 35,
        architectures: ["arm64-v8a"],
        connections: [.wifi],
        capabilities: FleetDevice.baselineCapabilities(for: .android),
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: false,
        isEnrolled: false
    )
    let reconciled = try await store.reconcile(discovered: [discovered], at: observedAt)
    let pixel = try #require(reconciled.first)
    #expect(reconciled.count == 1)
    #expect(pixel.id == canonicalID)
    #expect(pixel.nativeIdentifier == fullService)
    #expect(pixel.connections == [.wifi])
    #expect(pixel.lastSeen == observedAt)

    let persisted = try JSONDecoder.fleet.decode(PersistedInventoryFixture.self, from: Data(contentsOf: file))
    #expect(persisted.devices.map(\.id) == [canonicalID])
    #expect(try await DeviceInventoryStore(fileURL: file).devices().map(\.id) == [canonicalID])
}

@Test func inventoryInvalidatesPersistedAutomationReadinessOnRestart() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("inventory.json")
    let store = DeviceInventoryStore(fileURL: file)
    var device = fixtureDevice(id: "ready-before-restart")
    device.readiness = .needsAttention
    device.statusDetail = "Automation health check required"
    _ = try await store.update(device)

    let restartedStore = DeviceInventoryStore(fileURL: file)
    let restored = try #require(try await restartedStore.devices().first)
    #expect(!restored.isAutomationReady)
    #expect(restored.readiness == .online)
    #expect(restored.statusDetail == "Connected; automation is off")
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test func inventoryKeepsTheRealErrorAcrossRefreshAndTriesAfreshAfterRestart() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("inventory.json")
    let store = DeviceInventoryStore(fileURL: file)
    var failed = onlineDevice(id: "failed-health")
    let issue = AutomationIssue(DeviceFleetError.macFault(.nodeMissing, detail: "env: node: No such file"))
    failed.automationIssue = issue
    failed.recomputeReadiness()
    _ = try await store.update(failed)

    let refreshed = try #require(
        try await store.reconcile(discovered: [onlineDevice(id: "failed-health")]).first)
    #expect(refreshed.readiness == .online)
    #expect(refreshed.automationIssue == issue)
    #expect(refreshed.statusDetail?.contains("can’t find Node on this Mac") == true)

    let restored = try #require(try await DeviceInventoryStore(fileURL: file).devices().first)
    #expect(!restored.isAutomationReady)
    #expect(restored.readiness == .online)
    #expect(restored.automationIssue == nil)
}

@Test func urlValidationRejectsMacOnlyAndCredentialBearingURLs() throws {
    #expect(throws: DeviceFleetError.self) { try FleetValidation.deviceReachableURL("http://localhost:3000") }
    #expect(throws: DeviceFleetError.self) { try FleetValidation.deviceReachableURL("https://sample@example.com") }
    let url = try FleetValidation.deviceReachableURL("https://192.0.2.14:8443/test")
    #expect(url.host() == "192.0.2.14")
}

@Test func urlValidationNormalizesBareHostsAndPreservesExplicitHTTP() throws {
    #expect(try FleetValidation.deviceReachableURL("  example.org  ").absoluteString == "https://example.org")
    #expect(
        try FleetValidation.deviceReachableURL("example.org:8443/member?q=1#cover").absoluteString
            == "https://example.org:8443/member?q=1#cover"
    )
    #expect(
        try FleetValidation.deviceReachableURL("  http://example.com:8080/path  ").absoluteString
            == "http://example.com:8080/path"
    )
    let mixedCase = try FleetValidation.deviceReachableURL("HTTP://Example.com/path")
    #expect(mixedCase.scheme?.lowercased() == "http")
    #expect(!mixedCase.absoluteString.lowercased().hasPrefix("https://"))
    #expect(
        try FleetValidation.deviceReachableURL("192.0.2.14:8443/test").absoluteString
            == "https://192.0.2.14:8443/test"
    )
}

@Test func urlValidationRejectsUnsupportedSchemesMalformedHostsAndPorts() {
    for value in [
        "mailto:person@example.com",
        "myapp://open/example",
        "http://",
        "http:///path",
        "https:example.com",
        "https://example.com:",
        "https://example.com:0/path",
        "https://example.com:65536/path",
        "https://example.com/%ZZ",
        "https://-bad-.com",
        "https://example..com",
        "localhost:3000",
        "https://LOCALHOST.:3000",
        "127.0.0.2:3000",
        "0.0.0.0:3000",
        "[::1]:3000",
        "https://[0:0:0:0:0:0:0:1]:3000",
        "https://[::ffff:127.0.0.1]:3000",
    ] {
        #expect(throws: DeviceFleetError.self) { try FleetValidation.deviceReachableURL(value) }
    }
}

@Test func coordinatorStoresNormalizedURLInSubmittedJob() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = fixtureDevice(id: "normalized-url")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [FixtureAdapter(platform: .apple, failing: [], probe: ConcurrencyProbe())],
        automationManager: FixtureAutomationManager(healthy: true)
    )

    let submitted = try await coordinator.submit(
        FleetJobRequest(
            target: .devices([device.id]),
            command: .openURL(" example.org/member "),
            owner: "tester"
        ))
    #expect(submitted.request.command == .openURL("https://example.org/member"))
    _ = try await waitForJob(submitted.id, coordinator: coordinator)
}

@Test func artifactValidationRejectsSimulatorAndTargetOSMismatch() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let app = root.appendingPathComponent("Example.app")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    let info: NSDictionary = [
        "CFBundleIdentifier": "design.example.App",
        "CFBundleSupportedPlatforms": ["iPhoneSimulator"],
        "MinimumOSVersion": "18.0",
    ]
    #expect(info.write(to: app.appendingPathComponent("Info.plist"), atomically: true))
    let artifact = AppArtifact(platform: .apple, path: app.path, applicationIdentifier: "design.example.App")
    #expect(throws: DeviceFleetError.self) { try FleetValidation.artifact(artifact) }

    let deviceInfo: NSDictionary = [
        "CFBundleIdentifier": "design.example.App",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "MinimumOSVersion": "28.0",
    ]
    #expect(deviceInfo.write(to: app.appendingPathComponent("Info.plist"), atomically: true))
    #expect(throws: DeviceFleetError.self) {
        try FleetValidation.validateMinimumOS(artifact, for: fixtureDevice(id: "old", osVersion: "27.0"))
    }
}

@Test func leaseContentionHeartbeatReleaseAndExpiry() async throws {
    let clock = ManualClock(Date(timeIntervalSince1970: 1_000))
    let manager = DeviceLeaseManager(clock: clock)
    let id = DeviceID(platform: .apple, nativeIdentifier: "phone")
    let lease = try await manager.acquire(deviceID: id, owner: "agent-one", ttl: 10)
    await #expect(throws: DeviceFleetError.self) {
        try await manager.acquire(deviceID: id, owner: "agent-two", ttl: 10)
    }
    await clock.advance(by: 5)
    let renewed = try await manager.heartbeat(sessionID: lease.id, owner: "agent-one", ttl: 20)
    #expect(renewed.expiresAt == Date(timeIntervalSince1970: 1_025))
    try await manager.release(sessionID: lease.id, owner: "agent-one")
    _ = try await manager.acquire(deviceID: id, owner: "agent-two", ttl: 1)
    await clock.advance(by: 2)
    #expect(await manager.expireLeases().count == 1)
    #expect(await manager.activeLeases().isEmpty)
}

@Test func operationHoldsBlockNewOwnersAfterReleaseOrTTLExpiry() async throws {
    let clock = ManualClock(Date(timeIntervalSince1970: 1_000))
    let manager = DeviceLeaseManager(clock: clock)
    let releasedID = DeviceID(platform: .apple, nativeIdentifier: "released")
    let releasedLease = try await manager.acquire(deviceID: releasedID, owner: "first", ttl: 10)
    let releasedHold = try await manager.beginOperation(
        deviceID: releasedID, owner: "first", sessionID: releasedLease.id)
    try await manager.release(sessionID: releasedLease.id, owner: "first")
    await #expect(throws: DeviceFleetError.self) {
        try await manager.acquire(deviceID: releasedID, owner: "second", ttl: 10)
    }
    await manager.endOperation(releasedHold)
    _ = try await manager.acquire(deviceID: releasedID, owner: "second", ttl: 10)

    let expiredID = DeviceID(platform: .apple, nativeIdentifier: "expired")
    let expiringLease = try await manager.acquire(deviceID: expiredID, owner: "first", ttl: 1)
    let expiredHold = try await manager.beginOperation(
        deviceID: expiredID, owner: "first", sessionID: expiringLease.id)
    await clock.advance(by: 2)
    await #expect(throws: DeviceFleetError.self) {
        try await manager.acquire(deviceID: expiredID, owner: "second", ttl: 10)
    }
    await manager.endOperation(expiredHold)
    _ = try await manager.acquire(deviceID: expiredID, owner: "second", ttl: 10)
}

@Test func operationPoolRemovesCancelledWaitersWithoutLeakingPermits() async throws {
    let pool = DeviceOperationPool(limit: 1)
    try await pool.acquire()
    let waiting = Task { try await pool.acquire() }
    await Task.yield()
    waiting.cancel()
    await pool.release()
    await #expect(throws: CancellationError.self) { try await waiting.value }
    try await pool.acquire()
    await pool.release()
}

@Test func processRunnerCancelsTheChildProcess() async throws {
    let runner = ProcessCommandRunner()
    let task = Task {
        try await runner.run(
            CommandInvocation(executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"])
        )
    }
    try await Task.sleep(for: .milliseconds(30))
    let started = ContinuousClock.now
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(ContinuousClock.now - started < .seconds(1))
}

@Test func batchKeepsPerDeviceSuccessAndFailureAndLimitsConcurrency() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let devices = [fixtureDevice(id: "one"), fixtureDevice(id: "two"), fixtureDevice(id: "three")]
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: devices)
    let probe = ConcurrencyProbe()
    let adapter = FixtureAdapter(platform: .apple, failing: [devices[1].id], probe: probe)
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: devices),
        adapters: [adapter],
        operationPool: DeviceOperationPool(limit: 2)
    )
    let request = FleetJobRequest(
        target: .group(.allDevices),
        command: .openURL("https://example.com"),
        owner: "test-agent"
    )
    let submitted = try await coordinator.submit(request)
    let finished = try await waitForJob(submitted.id, coordinator: coordinator)

    #expect(finished.status == .completed)
    #expect(finished.results.filter { $0.status == .succeeded }.count == 2)
    #expect(finished.results.filter { $0.status == .failed }.count == 1)
    #expect(await probe.maximum == 2)
    #expect(await coordinator.leaseManager.activeLeases().isEmpty)
}

@Test func operationsForOneDeviceAreSerializedEvenWhenGlobalLimitAllowsMore() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = fixtureDevice(id: "serial")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let probe = ConcurrencyProbe()
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [FixtureAdapter(platform: .apple, failing: [], probe: probe)],
        operationPool: DeviceOperationPool(limit: 2),
        automationManager: FixtureAutomationManager(healthy: true)
    )
    let request = FleetJobRequest(
        target: .devices([device.id]),
        command: .openURL("https://example.com"),
        owner: "tester"
    )
    let first = try await coordinator.submit(request)
    let second = try await coordinator.submit(request)
    let firstFinished = try await waitForJob(first.id, coordinator: coordinator)
    let secondFinished = try await waitForJob(second.id, coordinator: coordinator)

    #expect(firstFinished.status == .completed)
    #expect(secondFinished.status == .completed)
    #expect(await probe.maximum == 1)
}

@Test func cancellationWaitsForQueuedAndRunningOperationsToSettle() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let devices = [fixtureDevice(id: "cancel-one"), fixtureDevice(id: "cancel-two")]
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: devices)
    let control = BlockingAdapterControl()
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: devices),
        adapters: [BlockingAdapter(platform: .apple, control: control)],
        operationPool: DeviceOperationPool(limit: 1),
        automationManager: FixtureAutomationManager(healthy: true)
    )
    let submitted = try await coordinator.submit(
        FleetJobRequest(
            target: .devices(devices.map(\.id)),
            command: .openURL("https://example.com"),
            owner: "tester"
        ))
    await control.waitForEntryCount(1)
    try await coordinator.cancelJob(id: submitted.id)

    let cancelling = try await coordinator.job(id: submitted.id)
    #expect(cancelling.status == .running)
    #expect(cancelling.finishedAt == nil)
    #expect(cancelling.results.contains { $0.status == .running })

    await control.releaseAll()
    let finished = try await waitForJob(submitted.id, coordinator: coordinator)
    #expect(finished.status == .cancelled)
    #expect(finished.finishedAt != nil)
    #expect(finished.results.allSatisfy { [.succeeded, .failed, .cancelled].contains($0.status) })
}

@Test func shutdownRejectsNewWorkRevokesLeasesAndStopsAutomation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = fixtureDevice(id: "shutdown")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let automation = FixtureAutomationManager(healthy: true)
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [FixtureAdapter(platform: .apple, failing: [], probe: ConcurrencyProbe())],
        automationManager: automation
    )
    _ = try await coordinator.acquire(deviceID: device.id, owner: "menu")

    await coordinator.shutdown()

    #expect(await coordinator.leaseManager.activeLeases().isEmpty)
    #expect(await automation.stopAllCount == 1)
    await #expect(throws: DeviceFleetError.self) {
        try await coordinator.acquire(deviceID: device.id, owner: "late-menu")
    }
    await #expect(throws: DeviceFleetError.self) {
        try await coordinator.enroll(deviceID: device.id)
    }
    await #expect(throws: DeviceFleetError.self) {
        try await coordinator.submit(
            FleetJobRequest(
                target: .devices([device.id]),
                command: .openURL("https://example.com"),
                owner: "late-agent"
            ))
    }
}

@Test func groupTargetsExcludeDiscoveredButUnenrolledDevices() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var enrolled = fixtureDevice(id: "enrolled")
    var setup = fixtureDevice(id: "setup")
    enrolled.isEnrolled = true
    setup.isEnrolled = false
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [enrolled, setup])
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: []),
        adapters: [FixtureAdapter(platform: .apple, failing: [], probe: ConcurrencyProbe())]
    )
    let job = try await coordinator.submit(
        FleetJobRequest(
            target: .group(.allDevices), command: .openURL("https://example.com"), owner: "tester"
        ))
    #expect(job.results.map(\.deviceID) == [enrolled.id])
}

@Test func coordinatorInvalidatesAutomationReadinessWhenSessionProbeFails() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = fixtureDevice(id: "lost-session")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [FixtureAdapter(platform: .apple, failing: [], probe: ConcurrencyProbe())],
        automationManager: FixtureAutomationManager(healthy: false)
    )

    let invalidated = try #require(try await coordinator.devices().first)
    #expect(!invalidated.isAutomationReady)
    #expect(invalidated.readiness == .online)
    #expect(invalidated.automationIssue?.code == AutomationIssue.stoppedCode)
}

@Test func readinessLeaseDoesNotMakeAnUnpreparedDeviceAppearReservedOrReady() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var device = fixtureDevice(id: "setup-lease")
    device.isAutomationReady = false
    device.recomputeReadiness()
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [FixtureAdapter(platform: .apple, failing: [], probe: ConcurrencyProbe())],
        automationManager: FixtureAutomationManager(healthy: false)
    )
    _ = try await coordinator.acquire(deviceID: device.id, owner: "menu-readiness")

    let leased = try #require(try await coordinator.devices().first)
    #expect(!leased.isAutomationReady)
    #expect(leased.readiness == .online)
    #expect(leased.statusDetail == "Connected; automation is off")
}

@Test func automationJobPreparesOnlyOnlineTargetWhileReadyTargetContinues() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ready = fixtureDevice(id: "already-ready")
    let online = onlineDevice(id: "needs-automation")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [ready, online])
    let automation = ControlledAutomationManager(blockedDeviceIDs: [online.id])
    let recorder = AdapterCallRecorder()
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [ready, online]),
        adapters: [RecordingAdapter(platform: .apple, recorder: recorder)],
        automationManager: automation
    )

    let submitted = try await coordinator.submit(
        FleetJobRequest(
            target: .devices([ready.id, online.id]),
            command: .inspectUI,
            owner: "mixed-agent"
        ))
    #expect(await automation.waitUntilPreparationStarts(for: online.id))
    #expect(await recorder.waitUntilExecuted(ready.id))

    let starting = try #require(try await coordinator.devices().first { $0.id == online.id })
    #expect(starting.readiness == .interacting)
    #expect(starting.statusDetail?.localizedCaseInsensitiveContains("starting") == true)
    #expect(await recorder.executedDeviceIDs == [ready.id])

    await automation.releasePreparation(for: online.id)
    let finished = try await waitForJob(submitted.id, coordinator: coordinator)
    #expect(finished.status == .completed)
    #expect(finished.results.allSatisfy { $0.status == .succeeded })
    #expect(Set(await recorder.executedDeviceIDs) == [ready.id, online.id])
    #expect(await automation.preparedDeviceIDs == [online.id])
    let prepared = try #require(try await inventory.device(id: online.id))
    #expect(prepared.isAutomationReady)
    #expect(prepared.readiness == .ready)
}

@Test func automationPrepareFailureDoesNotExecuteAdapterAndRemainsActionable() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = onlineDevice(id: "prepare-fails")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let automation = FixtureAutomationManager(healthy: false)
    let recorder = AdapterCallRecorder()
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [RecordingAdapter(platform: .apple, recorder: recorder)],
        automationManager: automation
    )

    let submitted = try await coordinator.submit(
        FleetJobRequest(target: .devices([device.id]), command: .inspectUI, owner: "test-agent")
    )
    let finished = try await waitForJob(submitted.id, coordinator: coordinator)
    let result = try #require(finished.results.first)
    #expect(finished.status == .failed)
    #expect(result.status == .failed)
    #expect(result.errorMessage?.localizedCaseInsensitiveContains("unlock") == false)
    #expect(await recorder.executedDeviceIDs.isEmpty)
    #expect(await automation.preparedDeviceIDs == [device.id])
    #expect(await automation.stoppedDeviceIDs == [device.id])
    let persisted = try #require(try await inventory.device(id: device.id))
    #expect(!persisted.isAutomationReady)
    #expect(persisted.readiness == .online)
    #expect(persisted.automationIssue != nil)
}

@Test func cancellingAutomationJobDuringPrepareCleansSessionAndLease() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = onlineDevice(id: "cancel-prepare")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let automation = ControlledAutomationManager(blockedDeviceIDs: [device.id])
    let recorder = AdapterCallRecorder()
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [RecordingAdapter(platform: .apple, recorder: recorder)],
        automationManager: automation
    )

    let submitted = try await coordinator.submit(
        FleetJobRequest(target: .devices([device.id]), command: .inspectUI, owner: "test-agent")
    )
    #expect(await automation.waitUntilPreparationStarts(for: device.id))
    try await coordinator.cancelJob(id: submitted.id)
    let finished = try await waitForJob(submitted.id, coordinator: coordinator)

    #expect(finished.status == .cancelled)
    #expect(finished.results.first?.status == .cancelled)
    #expect(await recorder.executedDeviceIDs.isEmpty)
    #expect(await automation.stoppedDeviceIDs == [device.id])
    #expect(await coordinator.leaseManager.activeLeases().isEmpty)
    let persisted = try #require(try await inventory.device(id: device.id))
    #expect(!persisted.isAutomationReady)
    #expect(persisted.readiness == .online)
}

@Test func leaseConflictRejectsAutomationJobBeforePreparation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = onlineDevice(id: "reserved-online")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let automation = FixtureAutomationManager(healthy: true)
    let recorder = AdapterCallRecorder()
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [RecordingAdapter(platform: .apple, recorder: recorder)],
        automationManager: automation
    )
    let lease = try await coordinator.acquire(deviceID: device.id, owner: "other-agent")

    let submitted = try await coordinator.submit(
        FleetJobRequest(target: .devices([device.id]), command: .inspectUI, owner: "test-agent")
    )
    let finished = try await waitForJob(submitted.id, coordinator: coordinator)
    #expect(finished.status == .failed)
    #expect(finished.results.first?.errorMessage?.contains("other-agent") == true)
    #expect(await automation.preparedDeviceIDs.isEmpty)
    #expect(await recorder.executedDeviceIDs.isEmpty)
    try await coordinator.release(sessionID: lease.id, owner: "other-agent")
}

@Test func plainURLOnOnlineDeviceNeverStartsAutomation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = onlineDevice(id: "online-url")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let automation = FixtureAutomationManager(healthy: true)
    let recorder = AdapterCallRecorder()
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [RecordingAdapter(platform: .apple, recorder: recorder)],
        automationManager: automation
    )

    let submitted = try await coordinator.submit(
        FleetJobRequest(
            target: .devices([device.id]),
            command: .openURL("https://example.com"),
            owner: "test-agent"
        ))
    let finished = try await waitForJob(submitted.id, coordinator: coordinator)
    #expect(finished.status == .completed)
    #expect(await automation.preparedDeviceIDs.isEmpty)
    #expect(await recorder.executedDeviceIDs == [device.id])
    let persisted = try #require(try await inventory.device(id: device.id))
    #expect(persisted.readiness == .online)
    #expect(!persisted.isAutomationReady)
}

@Test(arguments: [true, false])
func failedCommandOnlyStopsFullControlWhenItsHelperHasStoppedAnswering(helperAnswers: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = fixtureDevice(id: "failed-action-\(helperAnswers)")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let automation = FixtureAutomationManager(healthy: helperAnswers)
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [FixtureAdapter(platform: .apple, failing: [device.id], probe: ConcurrencyProbe())],
        automationManager: automation
    )

    let submitted = try await coordinator.submit(
        FleetJobRequest(target: .devices([device.id]), command: .inspectUI, owner: "test-agent")
    )
    let finished = try await waitForJob(submitted.id, coordinator: coordinator)
    #expect(finished.status == .failed)
    #expect(await automation.stoppedDeviceIDs == (helperAnswers ? [] : [device.id]))
    let persisted = try #require(try await inventory.device(id: device.id))
    #expect(persisted.isAutomationReady == helperAnswers)
    #expect(persisted.readiness == (helperAnswers ? .ready : .online))
    #expect(persisted.automationIssue?.code == (helperAnswers ? nil : AutomationIssue.stoppedCode))
}

@Test func prepareAutomationNeverPublishesReadyUntilTheDeviceProbePasses() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = fixtureDevice(id: "prepare-probe-failure")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let automation = FixtureAutomationManager(healthy: false)
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [FixtureAdapter(platform: .apple, failing: [], probe: ConcurrencyProbe())],
        automationManager: automation
    )

    await #expect(throws: DeviceFleetError.self) {
        try await coordinator.prepareAutomation(deviceID: device.id)
    }
    let persisted = try #require(try await inventory.device(id: device.id))
    #expect(!persisted.isAutomationReady)
    #expect(persisted.readiness == .online)
    #expect(persisted.automationIssue != nil)
    #expect(await automation.stoppedDeviceIDs == [device.id])
}

@Test func routineReadinessRefreshSkipsADeviceWhileItsAdapterCommandIsRunning() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = fixtureDevice(id: "active-appium-command")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let control = BlockingAdapterControl()
    let automation = FixtureAutomationManager(healthy: true)
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [BlockingAdapter(platform: .apple, control: control)],
        automationManager: automation
    )
    let submitted = try await coordinator.submit(
        FleetJobRequest(target: .devices([device.id]), command: .inspectUI, owner: "active-agent")
    )
    await control.waitForEntryCount(1)

    let duringCommand = try #require(try await coordinator.devices().first)
    #expect(duringCommand.readiness == .interacting)
    #expect(await automation.probeCount == 0)
    #expect(await automation.stoppedDeviceIDs.isEmpty)

    await control.releaseAll()
    _ = try await waitForJob(submitted.id, coordinator: coordinator)
    _ = try await coordinator.devices()
    #expect(await automation.probeCount == 1)
    #expect(await automation.stoppedDeviceIDs.isEmpty)
}

@Test func oneFailedCommandDoesNotMarkTheDeviceAsBroken() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let device = fixtureDevice(id: "transport-failure")
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [device])
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [FixtureAdapter(platform: .apple, failing: [device.id], probe: ConcurrencyProbe())],
        automationManager: FixtureAutomationManager(healthy: true)
    )
    let submitted = try await coordinator.submit(
        FleetJobRequest(
            target: .devices([device.id]),
            command: .openURL("https://example.com"),
            owner: "tester"
        ))
    _ = try await waitForJob(submitted.id, coordinator: coordinator)

    let after = try #require(try await coordinator.devices().first)
    #expect(after.readiness == .ready)
    #expect(after.automationIssue == nil)
    let recovered = try #require(try await coordinator.discover().first)
    #expect(recovered.readiness == .ready)
    #expect(recovered.statusDetail == nil)
}

@Test func unvalidatedEnrollmentDoesNotExposeLockOrPowerControls() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var discovered = fixtureDevice(id: "controls")
    discovered.isEnrolled = false
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [discovered])
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: []),
        adapters: [FixtureAdapter(platform: .apple, failing: [], probe: ConcurrencyProbe())]
    )
    let enrolled = try await coordinator.enroll(deviceID: discovered.id)
    #expect(enrolled.capabilities.isDisjoint(with: [.lock, .unlock, .restart, .shutdown]))
    let validated = try await coordinator.enroll(
        deviceID: discovered.id,
        automationReady: true,
        validatedControls: [.lock, .restart]
    )
    #expect(validated.capabilities.contains(.lock))
    #expect(validated.capabilities.contains(.restart))
    #expect(!validated.capabilities.contains(.shutdown))
}

@Test func commandMappingUsesArgumentVectorsWithoutShellInterpolation() throws {
    let device = fixtureDevice(id: "native id")
    let url = "https://example.com/path?q=$(touch%20bad)"
    let apple = try #require(try AppleDeviceAdapter.commandInvocation(for: .openURL(url), device: device))
    #expect(apple.executableURL.path == "/usr/bin/xcrun")
    #expect(apple.arguments.contains(url))
    #expect(apple.arguments.contains("native id"))

    var android = device
    android.platform = .android
    android.nativeIdentifier = "serial;rm -rf"
    let adb = URL(fileURLWithPath: "/opt/android/adb")
    let invocations = AndroidDeviceAdapter.commandInvocations(for: .unlock, device: android, adbURL: adb)
    #expect(invocations.count == 2)
    #expect(invocations.allSatisfy { $0.executableURL == adb && $0.arguments[1] == "serial;rm -rf" })
}

@Test func appleAdapterNeverMapsShutdownAndMapsNativeScreenshot() throws {
    let device = fixtureDevice(id: "phone")
    let screenshot = try #require(
        try AppleDeviceAdapter.commandInvocation(
            for: .screenshot(destinationPath: "/tmp/evidence.png"), device: device
        ))
    #expect(
        screenshot.arguments == [
            "devicectl", "device", "capture", "screenshot", "--device", "phone", "--destination", "/tmp/evidence.png",
        ])
    #expect(throws: DeviceFleetError.self) {
        _ = try AppleDeviceAdapter.commandInvocation(for: .shutdown, device: device)
    }
}

@Test func appiumTypingAlternatesKeysAndScrollUsesPixelPointerActions() async throws {
    let store = AppiumSessionStore()
    let device = fixtureDevice(id: "appium")
    await store.register(
        AppiumSession(id: "session", serverURL: URL(string: "http://127.0.0.1:4723/wd/hub")!), for: device.id)
    let http = FixtureHTTP()
    let client = AppiumClient(http: http, sessions: store)
    _ = try await client.execute(.typeText("ab"), on: device)
    await http.enqueue(value: ["x": 0, "y": 0, "width": 400, "height": 800])
    _ = try await client.execute(.scroll(direction: .up, distance: 0.5), on: device)

    let calls = await http.calls
    let typeBody = try #require(calls.first?.body)
    let typeJSON = try #require(JSONSerialization.jsonObject(with: typeBody) as? [String: Any])
    let typeSources = try #require(typeJSON["actions"] as? [[String: Any]])
    let keyActions = try #require(typeSources.first?["actions"] as? [[String: Any]])
    #expect(keyActions.compactMap { $0["type"] as? String } == ["keyDown", "keyUp", "keyDown", "keyUp"])

    let scrollCall = try #require(calls.last)
    #expect(scrollCall.url.path.hasSuffix("/actions"))
    let scrollBody = try #require(scrollCall.body)
    let scrollText = String(decoding: scrollBody, as: UTF8.self)
    #expect(scrollText.contains("pointerMove"))
    #expect(!scrollText.contains("scrollGesture"))
}

@Test func appleAppearanceCanBeSetWhenInitialReadbackIsUnknown() async throws {
    let store = AppiumSessionStore()
    let device = fixtureDevice(id: "unknown-appearance")
    await store.register(
        AppiumSession(id: "session", serverURL: URL(string: "http://127.0.0.1:4723/wd/hub")!),
        for: device.id
    )
    let http = FixtureHTTP()
    await http.enqueue(value: ["style": "unknown-style"])
    await http.enqueue(value: NSNull())
    await http.enqueue(value: ["style": "dark"])

    let output = try await AppiumClient(http: http, sessions: store).execute(
        .setAppearance(.dark),
        on: device
    )
    #expect(output.preferences?.appearance == .dark)
    #expect(output.preferences?.appearanceAvailability == .available)

    let calls = await http.calls
    #expect(calls.count == 3)
    let requestBody = try #require(calls[1].body)
    #expect(String(decoding: requestBody, as: UTF8.self).contains("mobile: setAppearance"))
}

@Test func appiumHealthProbeRequiresARealPositiveWindowRectangle() throws {
    let session = AppiumSession(
        id: "device-session",
        serverURL: URL(string: "http://127.0.0.1:4723/wd/hub")!
    )
    #expect(
        AppiumSessionHealth.endpoint(for: session).path
            == "/wd/hub/session/device-session/window/rect"
    )

    let valid = HTTPResponse(
        statusCode: 200,
        data: try JSONSerialization.data(
            withJSONObject: ["value": ["x": 0, "y": 0, "width": 393, "height": 852]]
        )
    )
    #expect(AppiumSessionHealth.isHealthy(valid))

    let appiumOnlySession = HTTPResponse(
        statusCode: 200,
        data: try JSONSerialization.data(withJSONObject: ["value": ["sessionId": "still-cached"]])
    )
    #expect(!AppiumSessionHealth.isHealthy(appiumOnlySession))

    let booleanDimensions = HTTPResponse(
        statusCode: 200,
        data: try JSONSerialization.data(withJSONObject: ["value": ["width": true, "height": true]])
    )
    #expect(!AppiumSessionHealth.isHealthy(booleanDimensions))
}

@Test func appiumSessionCreationUsesColdStartBudgetAndStopAllOwnsPendingServer() async throws {
    let http = BlockingSessionCreationHTTP()
    let store = AppiumSessionStore()
    let runner = AndroidFixtureRunner(
        responses: ["--sdk iphoneos --show-sdk-version": "26.2\n"]
    )
    let runtime = AutomationRuntime(
        appiumExecutableURL: URL(fileURLWithPath: "/usr/bin/yes"),
        appiumHomeURL: FileManager.default.temporaryDirectory
    )
    let manager = AppiumSessionManager(
        runtime: runtime,
        store: store,
        http: http,
        commandRunner: runner,
        nodeLocator: nil,
        appleSigning: AppleAutomationSigningConfiguration(
            teamIdentifier: "EXAMPLE000",
            updatedWDABundleIdentifier: "design.example.DeviceFleet.WebDriverAgentRunner"
        )
    )
    let device = fixtureDevice(id: "cold-start")
    let preparation = Task { try await manager.prepare(device: device) }

    await http.waitUntilSessionCreationStarts()
    #expect(await http.timeoutIntervals == [180])
    #expect(await manager.ownedProcessCount() == 1)

    await manager.stopAll()
    #expect(await manager.ownedProcessCount() == 0)
    await http.releaseSessionCreation()

    do {
        _ = try await preparation.value
        Issue.record("A stopped Appium startup unexpectedly published a session")
    } catch let error as DeviceFleetError {
        #expect(error == .cancelled)
    }
    #expect(await store.session(for: device.id) == nil)
}

@Test func appiumSessionCreationTimeoutHasActionableRecovery() {
    let device = fixtureDevice(id: "timeout")
    let error = AppiumSessionManager.sessionCreationTimeoutError(for: device)
    let expected =
        "within 180 seconds"
    // A timeout doesn't say whose fault it was, so it mustn't tell anyone to unlock anything.
    #expect(error.localizedDescription.contains(expected))
    #expect(!error.localizedDescription.localizedCaseInsensitiveContains("unlock"))
}

@Test func stopAllInvalidatesPreparationBeforeAppiumProcessLaunch() async throws {
    let http = FixtureHTTP()
    let store = AppiumSessionStore()
    let runner = BlockingCommandRunner(
        result: CommandResult(exitCode: 0, standardOutput: Data("26.2\n".utf8))
    )
    let manager = AppiumSessionManager(
        runtime: AutomationRuntime(
            appiumExecutableURL: URL(fileURLWithPath: "/usr/bin/yes"),
            appiumHomeURL: FileManager.default.temporaryDirectory
        ),
        store: store,
        http: http,
        commandRunner: runner,
        nodeLocator: nil,
        appleSigning: AppleAutomationSigningConfiguration(
            teamIdentifier: "EXAMPLE000",
            updatedWDABundleIdentifier: "design.example.DeviceFleet.WebDriverAgentRunner"
        )
    )
    let preparation = Task { try await manager.prepare(device: fixtureDevice(id: "preflight-stop")) }

    await runner.waitUntilStarted()
    #expect(await manager.ownedProcessCount() == 0)
    await manager.stopAll()
    await runner.release()

    do {
        _ = try await preparation.value
        Issue.record("A stopped preflight unexpectedly started Appium")
    } catch let error as DeviceFleetError {
        #expect(error == .cancelled)
    }
    #expect(await manager.ownedProcessCount() == 0)
    #expect(await http.calls.isEmpty)
}

@Test func appleAutomationCapabilitiesIncludeSigningAndSupportedWDABuildMinimum() {
    let signing = AppleAutomationSigningConfiguration(
        teamIdentifier: "EXAMPLE000",
        updatedWDABundleIdentifier: "design.example.DeviceFleet.WebDriverAgentRunner"
    )
    let capabilities = AppiumSessionManager.capabilities(
        for: fixtureDevice(id: "signed-phone"),
        automationIdentifier: "signed-phone",
        automationPort: 8_100,
        secondaryPort: 9_100,
        appleSigning: signing,
        applePlatformVersion: "26.2"
    )

    #expect(capabilities["appium:xcodeOrgId"] as? String == "EXAMPLE000")
    #expect(capabilities["appium:xcodeSigningId"] as? String == "Apple Development")
    #expect(
        capabilities["appium:updatedWDABundleId"] as? String
            == "design.example.DeviceFleet.WebDriverAgentRunner"
    )
    #expect(capabilities["appium:allowProvisioningDeviceRegistration"] as? Bool == true)
    #expect(capabilities["appium:platformVersion"] as? String == "26.2")
}

@Test func appleAutomationSigningAllowsExplicitNonSecretOverrides() throws {
    let signing = try #require(
        AppleAutomationSigningLocator.currentProcess(
            environment: [
                "DEVICE_FLEET_XCODE_ORG_ID": " EXAMPLE000 ",
                "DEVICE_FLEET_XCODE_SIGNING_ID": "Apple Development",
                "DEVICE_FLEET_WDA_BUNDLE_ID": "design.example.CustomWDA",
                "DEVICE_FLEET_ALLOW_PROVISIONING_DEVICE_REGISTRATION": "0",
            ]
        )
    )
    #expect(signing.teamIdentifier == "EXAMPLE000")
    #expect(signing.signingIdentity == "Apple Development")
    #expect(signing.updatedWDABundleIdentifier == "design.example.CustomWDA")
    #expect(!signing.allowProvisioningDeviceRegistration)
}

@Test func appleAutomationLowersOnlyWDABuildMinimumForForwardOSDevices() {
    #expect(AppleAutomationPlatformVersion.override(deviceVersion: "27.0", sdkVersion: "26.2") == "26.2")
    #expect(AppleAutomationPlatformVersion.override(deviceVersion: "26.3", sdkVersion: "26.2") == "26.2")
    #expect(AppleAutomationPlatformVersion.override(deviceVersion: "26.2", sdkVersion: "26.2") == nil)
    #expect(AppleAutomationPlatformVersion.override(deviceVersion: "26.1", sdkVersion: "26.2") == nil)
    #expect(AppleAutomationPlatformVersion.override(deviceVersion: "18.7", sdkVersion: "26.2") == nil)
    #expect(AppleAutomationPlatformVersion.override(deviceVersion: nil, sdkVersion: "26.2") == nil)
}

@Test func androidAutomationPrefersConnectedSpaceFreeEndpointForStableDevice() async throws {
    let service = "adb-SAMPLE0000-demo00 (2)._adb-tls-connect._tcp"
    let listing = """
        List of devices attached
        192.0.2.11:38695 device product:redfin model:Pixel_5 device:redfin transport_id:12
        \(service) device product:redfin model:Pixel_5 device:redfin transport_id:8

        """
    let runner = AndroidFixtureRunner(
        responses: [
            "devices -l": listing,
            "-s 192.0.2.11:38695 shell getprop": "[ro.serialno]: [SAMPLE0000]\n",
        ])
    let bonjour = FixtureBonjourResolver(
        resolution: ResolvedBonjourService(host: "example-host-3.local.", port: 1))
    let endpoint = try await AndroidAutomationEndpointResolver(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb"),
        bonjour: bonjour
    ).endpoint(for: pixelFixture(nativeIdentifier: service))

    #expect(endpoint == "192.0.2.11:38695")
    #expect(await bonjour.calls.isEmpty)
    let capabilities = AppiumSessionManager.capabilities(
        for: pixelFixture(nativeIdentifier: service),
        automationIdentifier: endpoint,
        automationPort: 8_205,
        secondaryPort: 7_815
    )
    #expect(capabilities["appium:udid"] as? String == endpoint)
}

@Test func androidAutomationResolvesAndConnectsSpacedMDNSServiceWhenAliasIsAbsent() async throws {
    let service = "adb-SAMPLE0000-demo00 (2)._adb-tls-connect._tcp"
    let listing = """
        List of devices attached
        \(service) device product:redfin model:Pixel_5 device:redfin transport_id:8

        """
    let runner = AndroidFixtureRunner(
        responses: [
            "devices -l": listing,
            "connect example-host-1.local:38695": "connected to example-host-1.local:38695\n",
            "-s example-host-1.local:38695 shell getprop": "[ro.serialno]: [SAMPLE0000]\n",
        ])
    let bonjour = FixtureBonjourResolver(
        resolution: ResolvedBonjourService(host: "example-host-1.local.", port: 38_695))
    let endpoint = try await AndroidAutomationEndpointResolver(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb"),
        bonjour: bonjour
    ).endpoint(for: pixelFixture(nativeIdentifier: service))

    #expect(endpoint == "example-host-1.local:38695")
    #expect(
        await bonjour.calls == [
            BonjourCall(
                name: "adb-SAMPLE0000-demo00 (2)",
                type: "_adb-tls-connect._tcp",
                domain: "local."
            )
        ])
}

@Test func androidAutomationRejectsSpaceFreeEndpointForDifferentHardwareIdentity() async throws {
    let service = "adb-SAMPLE0000-demo00 (2)._adb-tls-connect._tcp"
    let listing = """
        List of devices attached
        192.0.2.12:38695 device product:redfin model:Pixel_5 device:redfin transport_id:12
        \(service) device product:redfin model:Pixel_5 device:redfin transport_id:8

        """
    let runner = AndroidFixtureRunner(
        responses: [
            "devices -l": listing,
            "-s 192.0.2.12:38695 shell getprop": "[ro.serialno]: [SOME_OTHER_PHONE]\n",
            "connect example-host-1.local:38695": "connected to example-host-1.local:38695\n",
            "-s example-host-1.local:38695 shell getprop": "[ro.serialno]: [SOME_OTHER_PHONE]\n",
        ])
    let resolver = AndroidAutomationEndpointResolver(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb"),
        bonjour: FixtureBonjourResolver(
            resolution: ResolvedBonjourService(host: "example-host-1.local.", port: 38_695))
    )

    await #expect(throws: DeviceFleetError.self) {
        try await resolver.endpoint(for: pixelFixture(nativeIdentifier: service))
    }
}

@Test func androidAutomationMatchesBootSerialFallbackUsedByDiscovery() async throws {
    let endpoint = "USB-BOOT-ENDPOINT"
    let listing = """
        List of devices attached
        \(endpoint) device product:fixture model:Fixture device:fixture transport_id:1

        """
    let runner = AndroidFixtureRunner(
        responses: [
            "devices -l": listing,
            "-s \(endpoint) shell getprop": "[ro.boot.serialno]: [BOOT-SERIAL-123]\n",
        ])
    let device = pixelFixture(nativeIdentifier: endpoint, stableIdentifier: "BOOT-SERIAL-123")
    let resolved = try await AndroidAutomationEndpointResolver(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb"),
        bonjour: FixtureBonjourResolver(
            resolution: ResolvedBonjourService(host: "example-host-3.local.", port: 1))
    ).endpoint(for: device)

    #expect(resolved == endpoint)
}

@Test func androidAutomationMatchesSecureAndroidIDFallbackUsedByDiscovery() async throws {
    let endpoint = "USB-ANDROID-ID-ENDPOINT"
    let listing = """
        List of devices attached
        \(endpoint) device product:fixture model:Fixture device:fixture transport_id:1

        """
    let runner = AndroidFixtureRunner(
        responses: [
            "devices -l": listing,
            "-s \(endpoint) shell getprop": "[ro.product.model]: [Fixture]\n",
            "-s \(endpoint) shell settings get secure android_id": "android-id-123\n",
        ])
    let device = pixelFixture(nativeIdentifier: endpoint, stableIdentifier: "android-id-123")
    let resolved = try await AndroidAutomationEndpointResolver(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb"),
        bonjour: FixtureBonjourResolver(
            resolution: ResolvedBonjourService(host: "example-host-3.local.", port: 1))
    ).endpoint(for: device)

    #expect(resolved == endpoint)
}

@Test func cancellingAndroidBonjourResolutionNeverConnectsADB() async throws {
    let service = "adb-SAMPLE0000-demo00 (2)._adb-tls-connect._tcp"
    let listing = """
        List of devices attached
        \(service) device product:redfin model:Pixel_5 device:redfin transport_id:8

        """
    let runner = AndroidFixtureRunner(responses: ["devices -l": listing])
    let bonjour = BlockingBonjourResolver(
        resolution: ResolvedBonjourService(host: "example-host-1.local.", port: 38_695))
    let resolver = AndroidAutomationEndpointResolver(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb"),
        bonjour: bonjour
    )
    let task = Task {
        try await resolver.endpoint(for: pixelFixture(nativeIdentifier: service))
    }
    await bonjour.waitUntilStarted()
    task.cancel()
    await bonjour.release()

    do {
        _ = try await task.value
        Issue.record("Cancelled endpoint resolution unexpectedly succeeded")
    } catch is CancellationError {
        // Expected: cancellation is checked before any ADB connection attempt.
    }
    #expect(await runner.calls.allSatisfy { $0.arguments.first != "connect" })
}

@Test func androidWirelessCandidateNormalizesBonjourCallbackServiceType() {
    let candidate = AndroidWirelessCandidate(
        serviceName: "adb-SAMPLE0002-fixture (2)",
        serviceType: "_adb-tls-connect._tcp.",
        domain: "local"
    )

    #expect(candidate.serviceName == "adb-SAMPLE0002-fixture (2)")
    #expect(candidate.serviceType == "_adb-tls-connect._tcp")
    #expect(candidate.domain == "local.")
    #expect(candidate.serialHint == "SAMPLE0002")
    #expect(candidate.displayName == "Android SAMPLE0002")
    #expect(candidate.id == "adb-sample0002-fixture (2)|_adb-tls-connect._tcp|local.")
}

@Test func androidWirelessBrowseIsReadOnlyAndDoesNotRefreshInventory() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let candidate = AndroidWirelessCandidate(serviceName: "adb-SAMPLE0002-fixture")
    let browser = FixtureAndroidWirelessBrowser(result: .success([candidate]))
    let connector = FixtureAndroidWirelessConnector(deviceID: DeviceID(rawValue: "android:SAMPLE0002"))
    let discovery = CountingDiscovery(devices: [])
    let coordinator = DeviceFleetCoordinator(
        inventory: DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json")),
        discovery: discovery,
        adapters: [],
        androidWirelessBrowser: browser,
        androidWirelessConnector: connector
    )

    #expect(try await coordinator.browseAndroidWirelessDevices() == [candidate])
    #expect(await connector.candidates.isEmpty)
    #expect(await discovery.callCount == 0)
    #expect(try await coordinator.devices().isEmpty)
}

@Test func androidWirelessConnectTargetsOnlySelectionAndDoesNotEnroll() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let selected = AndroidWirelessCandidate(serviceName: "adb-SAMPLE0002-selected")
    let other = AndroidWirelessCandidate(serviceName: "adb-OTHERDEVICE-other")
    let expectedID = DeviceID(rawValue: "android:SAMPLE0002")
    var device = pixelFixture(nativeIdentifier: "192.0.2.13:37000", stableIdentifier: "SAMPLE0002")
    device.isEnrolled = false
    device.isAutomationReady = false
    device.recomputeReadiness()
    let connector = FixtureAndroidWirelessConnector(deviceID: expectedID)
    let coordinator = DeviceFleetCoordinator(
        inventory: DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json")),
        discovery: FixtureDiscovery(devices: [device]),
        adapters: [],
        androidWirelessBrowser: FixtureAndroidWirelessBrowser(result: .success([selected, other])),
        androidWirelessConnector: connector
    )

    let connected = try await coordinator.connectAndroidWirelessDevice(selected)
    #expect(connected.id == expectedID)
    #expect(!connected.isEnrolled)
    #expect(await connector.candidates == [selected])
}

@Test func androidWirelessConnectRejectsIdentityMismatchAfterSelectedEndpointConnects() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let candidate = AndroidWirelessCandidate(serviceName: "adb-SAMPLE0002-selected")
    let preexisting = pixelFixture(
        nativeIdentifier: "192.0.2.13:37000",
        stableIdentifier: "SAMPLE0002"
    )
    let inventory = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await inventory.reconcile(discovered: [preexisting])
    let runner = AndroidFixtureRunner(
        responses: [
            "connect example-host-4.local:37123": "connected to example-host-4.local:37123\n",
            "-s example-host-4.local:37123 shell getprop": "[ro.serialno]: [OTHERDEVICE]\n",
        ])
    let connector = ADBAndroidWirelessConnector(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb"),
        bonjour: FixtureBonjourResolver(
            resolution: ResolvedBonjourService(host: "example-host-4.local.", port: 37_123))
    )
    let coordinator = DeviceFleetCoordinator(
        inventory: inventory,
        discovery: FixtureDiscovery(devices: [preexisting]),
        adapters: [],
        androidWirelessBrowser: nil,
        androidWirelessConnector: connector
    )

    await #expect(throws: DeviceFleetError.self) {
        try await coordinator.connectAndroidWirelessDevice(candidate)
    }
    #expect(
        await runner.calls.map(\.arguments) == [
            ["connect", "example-host-4.local:37123"],
            ["-s", "example-host-4.local:37123", "shell", "getprop"],
        ])
}

@Test func androidWirelessConnectorResolvesAndVerifiesOnlyTheSelectedService() async throws {
    let candidate = AndroidWirelessCandidate(
        serviceName: "adb-SAMPLE0002-selected (2)",
        serviceType: "_adb-tls-connect._tcp.",
        domain: "local"
    )
    let runner = AndroidFixtureRunner(
        responses: [
            "connect example-host-2.local:37123": "connected to example-host-2.local:37123\n",
            "-s example-host-2.local:37123 shell getprop": "[ro.serialno]: [SAMPLE0002]\n",
        ])
    let bonjour = FixtureBonjourResolver(
        resolution: ResolvedBonjourService(host: "example-host-2.local.", port: 37_123))
    let connectedID = try await ADBAndroidWirelessConnector(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb"),
        bonjour: bonjour
    ).connect(candidate)

    #expect(connectedID == DeviceID(rawValue: "android:SAMPLE0002"))
    #expect(
        await bonjour.calls == [
            BonjourCall(
                name: "adb-SAMPLE0002-selected (2)",
                type: "_adb-tls-connect._tcp",
                domain: "local."
            )
        ])
    #expect(await runner.calls.map(\.arguments).first == ["connect", "example-host-2.local:37123"])
}

@Test func androidWirelessCancellationAndTimeoutNeverConnectADB() async throws {
    let candidate = AndroidWirelessCandidate(serviceName: "adb-SAMPLE0002-selected")
    let runner = AndroidFixtureRunner(responses: [:])
    let resolver = BlockingBonjourResolver(
        resolution: ResolvedBonjourService(host: "example-host-2.local.", port: 37_123))
    let connector = ADBAndroidWirelessConnector(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb"),
        bonjour: resolver
    )
    let task = Task { try await connector.connect(candidate) }
    await resolver.waitUntilStarted()
    task.cancel()
    await resolver.release()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await runner.calls.isEmpty)

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let timeout = DeviceFleetError.transport("Android wireless device search timed out")
    let coordinator = DeviceFleetCoordinator(
        inventory: DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json")),
        discovery: FixtureDiscovery(devices: []),
        adapters: [],
        androidWirelessBrowser: FixtureAndroidWirelessBrowser(result: .failure(timeout)),
        androidWirelessConnector: nil
    )
    await #expect(throws: timeout) { try await coordinator.browseAndroidWirelessDevices() }
    #expect(await runner.calls.isEmpty)
}

@Test func androidWirelessAuthenticationFailureIsActionableAndDoesNotInspectDevice() async throws {
    let candidate = AndroidWirelessCandidate(serviceName: "adb-SAMPLE0002-selected")
    let runner = AndroidFixtureRunner(
        responses: ["connect example-host-2.local:37123": "failed to authenticate to example-host-2.local:37123\n"])
    let connector = ADBAndroidWirelessConnector(
        runner: runner,
        adbURL: URL(fileURLWithPath: "/android/adb"),
        bonjour: FixtureBonjourResolver(
            resolution: ResolvedBonjourService(host: "example-host-2.local.", port: 37_123))
    )

    do {
        _ = try await connector.connect(candidate)
        Issue.record("Authentication failure unexpectedly succeeded")
    } catch let error as DeviceFleetError {
        #expect(error.code == "transport_error")
        #expect(error.localizedDescription.contains("Wireless debugging"))
    }
    #expect(await runner.calls.map(\.arguments) == [["connect", "example-host-2.local:37123"]])
}

@Test func aaptBadgingMetadataParsesPackageSDKAndArchitectures() throws {
    let metadata = try APKMetadata.parse(
        """
        package: name='org.example.review.example' versionCode='1' versionName='1.0'
        sdkVersion:'26'
        native-code: 'arm64-v8a' 'x86_64'
        """)
    #expect(metadata.applicationIdentifier == "org.example.review.example")
    #expect(metadata.minimumSDK == 26)
    #expect(metadata.architectures == ["arm64-v8a", "x86_64"])
}

@Test func wireErrorsExposeStableCodes() {
    let error = FleetWireError(
        DeviceFleetError.leaseConflict(
            device: DeviceID(rawValue: "apple:one"), owner: "other"
        ))
    #expect(error.code == "lease_conflict")
}

@Test func wireModelsRoundTripAndSocketUsesPrivateMode() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let socketURL = root.appendingPathComponent("fleet.sock")
    let server = FleetSocketServer(path: socketURL)
    try server.start { request in
        switch request {
        case .listDevices: .devices([fixtureDevice(id: "socket")])
        default: .accepted
        }
    }
    defer { server.stop() }

    let response = try await FleetSocketClient(path: socketURL).send(.listDevices)
    guard case let .devices(devices) = response else {
        Issue.record("Expected a device response")
        return
    }
    #expect(devices.count == 1)
    let attributes = try FileManager.default.attributesOfItem(atPath: socketURL.path)
    let permissions = try #require(attributes[.posixPermissions] as? NSNumber)
    #expect(permissions.intValue == 0o600)

    let competingServer = FleetSocketServer(path: socketURL)
    #expect(throws: DeviceFleetError.self) { try competingServer.start { _ in .accepted } }
    competingServer.stop()
    let stillServing = try await FleetSocketClient(path: socketURL).send(.listDevices)
    guard case .devices = stillServing else {
        Issue.record("Competing server removed the live socket")
        return
    }
}

@Test func socketServerSurvivesPeerDisconnectBeforeResponseWrite() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let socketURL = root.appendingPathComponent("fleet.sock")
    let server = FleetSocketServer(path: socketURL)
    try server.start { _ in
        try? await Task.sleep(for: .milliseconds(30))
        return .accepted
    }
    defer { server.stop() }

    try sendWireRequestAndDisconnect(path: socketURL.path)
    try await Task.sleep(for: .milliseconds(80))
    let response = try await FleetSocketClient(path: socketURL).send(.listDevices)
    #expect(response == .accepted)
}

private func fixtureDevice(id: String, osVersion: String = "27.0") -> FleetDevice {
    FleetDevice(
        id: DeviceID(platform: .apple, nativeIdentifier: id),
        nativeIdentifier: id,
        name: "Phone \(id)",
        model: "iPhone",
        platform: .apple,
        formFactor: .phone,
        osVersion: osVersion,
        connections: [.wifi],
        readiness: .ready,
        capabilities: FleetDevice.baselineCapabilities(for: .apple),
        lastSeen: Date(),
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: true,
        isEnrolled: true
    )
}

private func onlineDevice(id: String) -> FleetDevice {
    var device = fixtureDevice(id: id)
    device.isAutomationReady = false
    device.recomputeReadiness()
    return device
}

private func pixelFixture(
    nativeIdentifier: String,
    stableIdentifier: String = "SAMPLE0000"
) -> FleetDevice {
    FleetDevice(
        id: DeviceID(platform: .android, nativeIdentifier: stableIdentifier),
        nativeIdentifier: nativeIdentifier,
        name: "Google Pixel 5",
        model: "Google Pixel 5",
        platform: .android,
        formFactor: .phone,
        osVersion: "14",
        sdkLevel: 34,
        architectures: ["arm64-v8a"],
        connections: [.wifi],
        readiness: .needsAttention,
        capabilities: FleetDevice.baselineCapabilities(for: .android),
        lastSeen: Date(),
        isPaired: true,
        isDeveloperModeEnabled: true,
        isAutomationReady: false,
        isEnrolled: true
    )
}

private actor ManualClock: FleetClock {
    private var date: Date
    init(_ date: Date) { self.date = date }
    func now() -> Date { date }
    func advance(by interval: TimeInterval) { date = date.addingTimeInterval(interval) }
}

private struct FixtureDiscovery: DeviceDiscovering {
    var devices: [FleetDevice]
    func discover() async throws -> [FleetDevice] { devices }
}

private actor CountingDiscovery: DeviceDiscovering {
    var devices: [FleetDevice]
    private(set) var callCount = 0

    init(devices: [FleetDevice]) { self.devices = devices }

    func discover() async throws -> [FleetDevice] {
        callCount += 1
        return devices
    }
}

private actor FixtureAndroidWirelessBrowser: AndroidWirelessBrowsing {
    let result: Result<[AndroidWirelessCandidate], DeviceFleetError>
    private(set) var callCount = 0

    init(result: Result<[AndroidWirelessCandidate], DeviceFleetError>) { self.result = result }

    func browse() async throws -> [AndroidWirelessCandidate] {
        callCount += 1
        return try result.get()
    }
}

private actor FixtureAndroidWirelessConnector: AndroidWirelessConnecting {
    let deviceID: DeviceID
    private(set) var candidates: [AndroidWirelessCandidate] = []

    init(deviceID: DeviceID) { self.deviceID = deviceID }

    func connect(_ candidate: AndroidWirelessCandidate) async throws -> DeviceID {
        candidates.append(candidate)
        return deviceID
    }
}

private struct PersistedInventoryFixture: Codable {
    var schemaVersion: Int
    var devices: [FleetDevice]
}

private struct ThrowingDiscovery: DeviceDiscovering {
    func discover() async throws -> [FleetDevice] {
        throw DeviceFleetError.transport("fixture source failed")
    }
}

private actor ConcurrencyProbe {
    private(set) var active = 0
    private(set) var maximum = 0

    func enter() {
        active += 1
        maximum = max(maximum, active)
    }

    func leave() { active -= 1 }
}

private struct FixtureAdapter: DeviceAdapting {
    var platform: DevicePlatform
    var failing: Set<DeviceID>
    var probe: ConcurrencyProbe

    func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        await probe.enter()
        try await Task.sleep(for: .milliseconds(30))
        await probe.leave()
        if failing.contains(device.id) { throw DeviceFleetError.transport("fixture failure") }
        return DeviceCommandOutput(message: command.activityDescription)
    }
}

private actor BlockingAdapterControl {
    private var entryCount = 0
    private var entryWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    func run() async {
        entryCount += 1
        let ready = entryWaiters.filter { entryCount >= $0.0 }
        entryWaiters.removeAll { entryCount >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
        await withCheckedContinuation { operationWaiters.append($0) }
    }

    func waitForEntryCount(_ count: Int) async {
        if entryCount >= count { return }
        await withCheckedContinuation { entryWaiters.append((count, $0)) }
    }

    func releaseAll() {
        let waiters = operationWaiters
        operationWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private struct BlockingAdapter: DeviceAdapting {
    var platform: DevicePlatform
    var control: BlockingAdapterControl

    func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        await control.run()
        return DeviceCommandOutput(message: command.activityDescription)
    }
}

private actor AdapterCallRecorder {
    private(set) var executedDeviceIDs: [DeviceID] = []

    func record(_ deviceID: DeviceID) {
        executedDeviceIDs.append(deviceID)
    }

    func waitUntilExecuted(_ deviceID: DeviceID) async -> Bool {
        for _ in 0..<200 {
            if executedDeviceIDs.contains(deviceID) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
}

private struct RecordingAdapter: DeviceAdapting {
    var platform: DevicePlatform
    var recorder: AdapterCallRecorder

    func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        await recorder.record(device.id)
        return DeviceCommandOutput(message: command.activityDescription)
    }
}

private actor ControlledAutomationManager: AutomationSessionManaging {
    private var blockedDeviceIDs: Set<DeviceID>
    private(set) var preparedDeviceIDs: [DeviceID] = []
    private(set) var stoppedDeviceIDs: [DeviceID] = []

    init(blockedDeviceIDs: Set<DeviceID>) {
        self.blockedDeviceIDs = blockedDeviceIDs
    }

    func prepare(device: FleetDevice) async throws -> AppiumSession {
        preparedDeviceIDs.append(device.id)
        while blockedDeviceIDs.contains(device.id) {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(5))
        }
        return AppiumSession(
            id: "fixture-\(device.nativeIdentifier)",
            serverURL: URL(string: "http://127.0.0.1:4723/wd/hub")!
        )
    }

    func probe(deviceID: DeviceID) async -> Bool { true }

    func stop(deviceID: DeviceID) {
        stoppedDeviceIDs.append(deviceID)
        blockedDeviceIDs.remove(deviceID)
    }

    func stopAll() {
        blockedDeviceIDs.removeAll()
    }

    func waitUntilPreparationStarts(for deviceID: DeviceID) async -> Bool {
        for _ in 0..<200 {
            if preparedDeviceIDs.contains(deviceID) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    func releasePreparation(for deviceID: DeviceID) {
        blockedDeviceIDs.remove(deviceID)
    }
}

private actor FixtureAutomationManager: AutomationSessionManaging {
    private let healthy: Bool
    private(set) var stopAllCount = 0
    private(set) var stoppedDeviceIDs: [DeviceID] = []
    private(set) var preparedDeviceIDs: [DeviceID] = []
    private(set) var probeCount = 0

    init(healthy: Bool) { self.healthy = healthy }

    func prepare(device: FleetDevice) async throws -> AppiumSession {
        preparedDeviceIDs.append(device.id)
        return AppiumSession(id: "fixture", serverURL: URL(string: "http://127.0.0.1:4723/wd/hub")!)
    }

    func probe(deviceID: DeviceID) async -> Bool {
        probeCount += 1
        return healthy
    }
    func stop(deviceID: DeviceID) async { stoppedDeviceIDs.append(deviceID) }
    func stopAll() async { stopAllCount += 1 }
}

private actor FixtureHTTP: HTTPRequestSending {
    struct Call: @unchecked Sendable {
        var method: String
        var url: URL
        var body: Data?
    }

    private(set) var calls: [Call] = []
    private var queuedValues: [Any] = []

    func enqueue(value: Any) { queuedValues.append(value) }

    func send(method: String, url: URL, body: Data?) async throws -> HTTPResponse {
        calls.append(Call(method: method, url: url, body: body))
        let value = queuedValues.isEmpty ? NSNull() : queuedValues.removeFirst()
        return HTTPResponse(
            statusCode: 200,
            data: try JSONSerialization.data(withJSONObject: ["value": value])
        )
    }
}

private actor BlockingSessionCreationHTTP: HTTPRequestSending {
    private(set) var timeoutIntervals: [TimeInterval] = []
    private var sessionCreationStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func send(method: String, url: URL, body: Data?) async throws -> HTTPResponse {
        HTTPResponse(statusCode: 200, data: Data(#"{"value":{"ready":true}}"#.utf8))
    }

    func send(
        method: String,
        url: URL,
        body: Data?,
        timeoutInterval: TimeInterval
    ) async throws -> HTTPResponse {
        if url.path.hasSuffix("/status") {
            return HTTPResponse(statusCode: 200, data: Data(#"{"value":{"ready":true}}"#.utf8))
        }
        timeoutIntervals.append(timeoutInterval)
        sessionCreationStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { releaseWaiter = $0 }
        return HTTPResponse(statusCode: 200, data: Data(#"{"value":{"sessionId":"late-session"}}"#.utf8))
    }

    func waitUntilSessionCreationStarts() async {
        if sessionCreationStarted { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseSessionCreation() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor BlockingCommandRunner: CommandRunning {
    let result: CommandResult
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    init(result: CommandResult) {
        self.result = result
    }

    func run(_ command: CommandInvocation) async throws -> CommandResult {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { releaseWaiter = $0 }
        return result
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor AndroidFixtureRunner: CommandRunning {
    var responses: [String: String]
    private(set) var calls: [CommandInvocation] = []

    init(responses: [String: String]) {
        self.responses = responses
    }

    func run(_ command: CommandInvocation) async throws -> CommandResult {
        calls.append(command)
        let key = command.arguments.joined(separator: " ")
        guard let response = responses[key] else {
            throw DeviceFleetError.transport("Missing fixture response for \(key)")
        }
        return CommandResult(exitCode: 0, standardOutput: Data(response.utf8))
    }
}

private actor BlockingBonjourResolver: BonjourServiceResolving {
    let resolution: ResolvedBonjourService
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var resolutionWaiter: CheckedContinuation<ResolvedBonjourService, Never>?

    init(resolution: ResolvedBonjourService) {
        self.resolution = resolution
    }

    func resolve(name: String, type: String, domain: String) async throws -> ResolvedBonjourService {
        started = true
        let waiters = startedWaiters
        startedWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        return await withCheckedContinuation { resolutionWaiter = $0 }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        resolutionWaiter?.resume(returning: resolution)
        resolutionWaiter = nil
    }
}

private struct BonjourCall: Equatable, Sendable {
    var name: String
    var type: String
    var domain: String
}

private actor FixtureBonjourResolver: BonjourServiceResolving {
    let resolution: ResolvedBonjourService
    private(set) var calls: [BonjourCall] = []

    init(resolution: ResolvedBonjourService) {
        self.resolution = resolution
    }

    func resolve(name: String, type: String, domain: String) async throws -> ResolvedBonjourService {
        calls.append(BonjourCall(name: name, type: type, domain: domain))
        return resolution
    }
}

private func waitForJob(_ id: UUID, coordinator: DeviceFleetCoordinator) async throws -> FleetJob {
    for _ in 0..<200 {
        let job = try await coordinator.job(id: id)
        if [.completed, .failed, .cancelled].contains(job.status) { return job }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Timed out waiting for job")
    return try await coordinator.job(id: id)
}

private func sendWireRequestAndDisconnect(path: String) throws {
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw DeviceFleetError.transport("Could not create test socket") }
    defer { Darwin.close(descriptor) }

    let bytes = Array(path.utf8CString)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sa_family_t>.size + bytes.count)
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
            for index in bytes.indices { destination[index] = bytes[index] }
        }
    }
    let addressLength = socklen_t(address.sun_len)
    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, addressLength)
        }
    }
    guard connected == 0 else { throw DeviceFleetError.transport("Could not connect test socket") }

    var payload = try JSONEncoder().encode(FleetWireRequest.listDevices)
    payload.append(0x0A)
    try payload.withUnsafeBytes { buffer in
        guard let base = buffer.baseAddress else { return }
        guard Darwin.write(descriptor, base, payload.count) == payload.count else {
            throw DeviceFleetError.transport("Could not write test request")
        }
    }
    var reset = linger(l_onoff: 1, l_linger: 0)
    _ = Darwin.setsockopt(
        descriptor,
        SOL_SOCKET,
        SO_LINGER,
        &reset,
        socklen_t(MemoryLayout<linger>.size)
    )
}

@Test func deviceAliasResetRestoresLatestDiscoveredNameAfterRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("inventory.json")
    let store = DeviceInventoryStore(fileURL: file)
    var device = fixtureDevice(id: "names")
    device.name = "Reported phone"
    _ = try await store.reconcile(discovered: [device])
    let coordinator = DeviceFleetCoordinator(inventory: store, discovery: FixtureDiscovery(devices: []), adapters: [])
    let renamed = try await coordinator.updateAlias(" Lab phone ", deviceID: device.id)
    #expect(renamed.name == "Lab phone")
    #expect(renamed.discoveredName == "Reported phone")
    device.name = "New device name"
    _ = try await store.reconcile(discovered: [device])
    #expect(try await store.device(id: device.id)?.name == "Lab phone")
    let reloaded = DeviceInventoryStore(fileURL: file)
    let restarted = DeviceFleetCoordinator(inventory: reloaded, discovery: FixtureDiscovery(devices: []), adapters: [])
    let reset = try await restarted.resetAlias(deviceID: device.id)
    #expect(reset.customName == nil)
    #expect(reset.name == "New device name")
    #expect(reset.id == device.id)
    #expect(reset.isEnrolled)
}

@Test func legacyAliasWithoutReportedNameWaitsForDiscoveryBeforeReset() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("inventory.json")
    var device = fixtureDevice(id: "legacy-name")
    device.name = "Only surviving alias"
    device.customName = device.name
    device.discoveredName = nil
    let data = try JSONEncoder.fleet.encode(PersistedInventoryFixture(schemaVersion: 1, devices: [device]))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try data.write(to: file)
    let store = DeviceInventoryStore(fileURL: file)
    let coordinator = DeviceFleetCoordinator(inventory: store, discovery: FixtureDiscovery(devices: []), adapters: [])
    await #expect(throws: DeviceFleetError.self) { try await coordinator.resetAlias(deviceID: device.id) }
    #expect(try await store.device(id: device.id)?.customName == "Only surviving alias")
}

@Test func screenshotTargetPathsAreUniqueAndCannotUseDeviceNameTraversal() throws {
    var device = fixtureDevice(id: "capture")
    device.name = "../../Library/evil"
    let directory = "/tmp/Fleet captures/"
    let first = FleetValidation.commandForTarget(
        .screenshot(destinationPath: directory), device: device, multipleTargets: true)
    let second = FleetValidation.commandForTarget(
        .screenshot(destinationPath: directory), device: device, multipleTargets: true)
    guard case let .screenshot(firstPath) = first, case let .screenshot(secondPath) = second else {
        Issue.record("Missing screenshot command")
        return
    }
    #expect(firstPath != secondPath)
    #expect(URL(fileURLWithPath: firstPath).deletingLastPathComponent().path == "/tmp/Fleet captures")
    #expect(firstPath.hasSuffix(".png"))
    let explicit = DeviceCommand.screenshot(destinationPath: "/tmp/exact.png")
    #expect(FleetValidation.commandForTarget(explicit, device: device, multipleTargets: false) == explicit)
    #expect(FleetValidation.commandForTarget(explicit, device: device, multipleTargets: true) != explicit)
}

@Test func coordinatorGroupScreenshotsRetainSeparatePerDeviceEvidenceFiles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let devices = [fixtureDevice(id: "capture-one"), fixtureDevice(id: "capture-two")]
    let store = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    _ = try await store.reconcile(discovered: devices)
    let coordinator = DeviceFleetCoordinator(
        inventory: store, discovery: FixtureDiscovery(devices: []), adapters: [ScreenshotEvidenceAdapter()])
    let submitted = try await coordinator.submit(
        FleetJobRequest(
            target: .devices(devices.map(\.id)),
            command: .screenshot(destinationPath: root.appendingPathComponent("capture.png").path),
            owner: "capture-test"))
    let completed = try await waitForJob(submitted.id, coordinator: coordinator)
    #expect(completed.results.allSatisfy { $0.status == .succeeded })
    let paths = completed.results.compactMap { $0.output?.evidencePath }
    #expect(paths.count == 2)
    #expect(Set(paths).count == 2)
    for result in completed.results {
        let path = try #require(result.output?.evidencePath)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == result.deviceID.rawValue)
    }
}

private struct ScreenshotEvidenceAdapter: DeviceAdapting {
    var platform: DevicePlatform { .apple }
    func execute(_ command: DeviceCommand, on device: FleetDevice) async throws -> DeviceCommandOutput {
        guard case let .screenshot(path) = command else { throw DeviceFleetError.invalidDevice("Expected screenshot") }
        try Data(device.id.rawValue.utf8).write(to: URL(fileURLWithPath: path))
        return DeviceCommandOutput(message: "Captured", evidencePath: path)
    }
}

@Test func manySocketListenersAndClientsLeaveCooperativeTasksRunnable() async throws {
    let root = URL(fileURLWithPath: "/tmp/fleet-sockets-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let servers = (0..<32).map { FleetSocketServer(path: root.appendingPathComponent("\($0).sock")) }
    defer { servers.forEach { $0.stop() } }
    for server in servers {
        try server.start { _ in
            await Task.yield()
            return .accepted
        }
    }
    try await withThrowingTaskGroup(of: FleetWireResponse.self) { group in
        for server in servers {
            group.addTask { try await FleetSocketClient(path: server.path).send(.listDevices) }
        }
        var received = 0
        for try await response in group {
            #expect(response == .accepted)
            received += 1
        }
        #expect(received == servers.count)
    }
}

@Test func socketClientCancellationInterruptsPendingResponseRead() async throws {
    let root = URL(fileURLWithPath: "/tmp/fleet-cancel-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let server = FleetSocketServer(path: root.appendingPathComponent("fleet.sock"))
    let started = AsyncStream<Void>.makeStream()
    try server.start { _ in
        started.continuation.yield(())
        try? await Task.sleep(for: .seconds(30))
        return .accepted
    }
    defer { server.stop(); started.continuation.finish() }
    let pending = Task { try await FleetSocketClient(path: server.path).send(.listDevices) }
    for await _ in started.stream { break }
    pending.cancel()
    await #expect(throws: CancellationError.self) { try await pending.value }
    // Stopping also cancels the async handler; its sleep must not retain the
    // accepted descriptor after a cancelled client has gone away.
    server.stop()
}

@Test func socketImmediateStopAndRestartKeepsNewListenerOwned() async throws {
    let root = URL(fileURLWithPath: "/tmp/fleet-restart-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let server = FleetSocketServer(path: root.appendingPathComponent("fleet.sock"))
    defer { server.stop() }
    for generation in 0..<20 {
        try server.start { _ in .accepted }
        server.stop()
        let expected = FleetWireResponse.error(FleetWireError(code: "fixture", message: String(generation)))
        try server.start { _ in expected }
        #expect(try await FleetSocketClient(path: server.path).send(.listDevices) == expected)
        server.stop()
    }
}

@Test func quietInventorySnapshotsNeverProbeAutomationOrRediscover() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    let device = fixtureDevice(id: "quiet")
    _ = try await store.reconcile(discovered: [device])
    let discovery = CountingDiscovery(devices: [device])
    let automation = FixtureAutomationManager(healthy: true)
    let coordinator = DeviceFleetCoordinator(
        inventory: store, discovery: discovery, adapters: [], automationManager: automation)
    for _ in 0..<5 { #expect(try await coordinator.snapshotDevices().first?.id == device.id) }
    #expect(await discovery.callCount == 0)
    #expect(await automation.probeCount == 0)
}

@Test func activityObserversSeeJobStartAndFinishWithoutPollingHardware() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DeviceInventoryStore(fileURL: root.appendingPathComponent("inventory.json"))
    let device = fixtureDevice(id: "activity")
    _ = try await store.reconcile(discovered: [device])
    let automation = FixtureAutomationManager(healthy: true)
    let control = BlockingAdapterControl()
    let coordinator = DeviceFleetCoordinator(
        inventory: store, discovery: FixtureDiscovery(devices: []),
        adapters: [BlockingAdapter(platform: .apple, control: control)],
        automationManager: automation)
    let first = await coordinator.activityUpdates()
    let second = await coordinator.activityUpdates()
    let cancelledObserver = Task { for await _ in first { if Task.isCancelled { break } } }
    cancelledObserver.cancel()
    await cancelledObserver.value
    let observations = Task {
        var sawInteraction = false
        for await _ in second {
            let state = try await coordinator.snapshotDevices().first?.readiness
            if state == .interacting {
                sawInteraction = true
                await control.waitForEntryCount(1)
                await control.releaseAll()
            }
            if sawInteraction, state != .interacting { return true }
        }
        return false
    }
    let job = try await coordinator.submit(
        FleetJobRequest(target: .devices([device.id]), command: .openURL("https://example.com"), owner: "activity-test")
    )
    _ = try await waitForJob(job.id, coordinator: coordinator)
    #expect(try await observations.value)
    #expect(await automation.probeCount == 0)
    await coordinator.shutdown()
    let finishedStream = await coordinator.activityUpdates()
    var finished = finishedStream.makeAsyncIterator()
    #expect(await finished.next() == nil)
}
