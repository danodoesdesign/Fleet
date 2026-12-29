import AppKit
import DeviceFleetCore
import DeviceFleetUI
import SwiftUI

/// Plays Fix and Try again against the real menu, offscreen, and writes every
/// frame plus a log of the menu's height. The height must not change while the
/// person is still on the same screen.
/// Usage: swift run RenderPreviews --record-setup <dir> [--dark]
@MainActor
enum FlowRecorder {
    static let framesPerSecond = 30.0
    static let canvas = NSSize(width: 340, height: 980)

    static func run(to directory: URL, dark: Bool) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let phone = ScriptedFleet.phone
        let fleet = ScriptedFleet()
        let defaults = UserDefaults(suiteName: "org.example.review.DeviceFleet.recording")!
        defaults.removePersistentDomain(forName: "org.example.review.DeviceFleet.recording")
        let model = DeviceFleetModel(
            defaults: defaults, coordinator: fleet, startsIPC: false, refreshInterval: nil,
            statusRefreshInterval: nil, setupCheckInterval: .milliseconds(500),
            initialDevices: [phone, ScriptedFleet.other], initiallyLoading: false)
        Task { await model.start() }
        model.chooseDevice(phone.id)

        let host = NSHostingView(rootView: MenuContentView(model: model).environment(\.appearsActive, true))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: canvas),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = host.appearance
        let root = NSView(frame: NSRect(origin: .zero, size: canvas))
        root.wantsLayer = true
        window.contentView = root
        root.addSubview(host)
        window.orderBack(nil)

        // Seconds from the start, what happens, and what to call it in the log.
        var script: [(Double, String, @MainActor () -> Void)] = [
            (1.0, "press Fix", { model.beginSetup(phone.id) }),
            (2.5, "press Try again", { Task { await model.performSetupAction() } }),
            (7.0, "press Details", { model.showsSetupDetails = true }),
            (8.2, "press Try again", { Task { await model.performSetupAction() } }),
            (13.0, "press Done", { model.cancelMenuFlow() }),
        ]
        let encoder = OperationQueue()
        encoder.maxConcurrentOperationCount = 6
        var log: [[String: Any]] = []
        let start = Date()
        var frame = 0
        while true {
            let due = start.addingTimeInterval(Double(frame) / framesPerSecond)
            RunLoop.main.run(until: max(due, Date(timeIntervalSinceNow: 0.001)))
            let time = Date().timeIntervalSince(start)
            if time > 14.5 { break }
            var event: String?
            if let next = script.first, time >= next.0 {
                event = next.1
                next.2()
                script.removeFirst()
            }
            // The real menu's window follows its content's height, from the top down.
            let size = host.fittingSize
            host.frame = NSRect(x: 10, y: canvas.height - size.height - 10, width: size.width, height: size.height)
            host.layoutSubtreeIfNeeded()
            guard let image = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            NSColor(white: dark ? 0.1 : 0.82, alpha: 1).setFill()
            root.bounds.fill()
            NSColor(white: dark ? 0.17 : 0.96, alpha: 1).setFill()
            NSBezierPath(roundedRect: host.frame, xRadius: 12, yRadius: 12).fill()
            NSGraphicsContext.restoreGraphicsState()
            root.cacheDisplay(in: root.bounds, to: image)
            // Encoding is the slow part, and would cost frames here.
            let finished = Frame(
                image: image, url: directory.appendingPathComponent(String(format: "f%04d.png", frame)))
            encoder.addOperation {
                try? finished.image.representation(using: .png, properties: [:])?.write(to: finished.url)
            }
            var entry: [String: Any] = ["frame": frame, "time": time, "height": size.height]
            entry["event"] = event
            log.append(entry)
            frame = max(frame + 1, Int(Date().timeIntervalSince(start) * framesPerSecond))
        }
        encoder.waitUntilAllOperationsAreFinished()
        try JSONSerialization.data(withJSONObject: log)
            .write(to: directory.appendingPathComponent("log.json"))
        window.close()
        print("recorded \(log.count) frames in \(directory.path)")
    }
}

/// Drawn once on the main thread, then only read by the encoder.
private struct Frame: @unchecked Sendable {
    let image: NSBitmapImageRep
    let url: URL
}

/// A phone whose first try goes wrong: full control fails, asks for a
/// passcode, then works.
private actor ScriptedFleet: DeviceFleetCoordinating {
    static let phone: FleetDevice = {
        var device = make("demophone XS", "iPhone XS", "XS")
        device.automationIssue = AutomationIssue(
            DeviceFleetError.transport("Unknown device or simulator UDID: '00000000-0000000000000000'"))
        return device
    }()
    static let other = make("demophone 14pro", "iPhone 14 Pro", "14")

    private static func make(_ name: String, _ model: String, _ id: String) -> FleetDevice {
        var device = FleetDevice(
            id: DeviceID(platform: .apple, nativeIdentifier: id), nativeIdentifier: id, name: name, model: model,
            platform: .apple, formFactor: .phone, osVersion: "18.7", connections: [.wifi],
            capabilities: FleetDevice.baselineCapabilities(for: .apple), isPaired: true,
            isDeveloperModeEnabled: true, isEnrolled: true)
        device.liveState = DeviceLiveState(isHere: true, isLocked: false, isDeveloperModeOn: true, batteryLevel: 80)
        device.recomputeReadiness()
        return device
    }

    private var list = [ScriptedFleet.phone, ScriptedFleet.other]
    private var attempts = 0
    private var listeners: [AsyncStream<Void>.Continuation] = []

    private func change(_ edit: (inout FleetDevice) -> Void) {
        edit(&list[0])
        list[0].recomputeReadiness()
        for listener in listeners { listener.yield() }
    }

    func devices() -> [FleetDevice] { list }
    func snapshotDevices() -> [FleetDevice] { list }
    func activityUpdates() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        listeners.append(continuation)
        return stream
    }
    func discover() -> [FleetDevice] { list }
    func browseAndroidWirelessDevices() -> [AndroidWirelessCandidate] { [] }
    func connectAndroidWirelessDevice(_ candidate: AndroidWirelessCandidate) throws -> FleetDevice { list[0] }
    func enroll(deviceID: DeviceID, automationReady: Bool, validatedControls: Set<DeviceCapability>) -> FleetDevice {
        list[0]
    }
    func prepareAutomation(deviceID: DeviceID) async throws -> FleetDevice {
        attempts += 1
        change { $0.automationIssue = nil }
        try await Task.sleep(for: .seconds(1.2))
        change {
            $0.liveState?.prompt = DevicePrompt(message: "Enter its passcode to allow full control", isConfirmed: false)
        }
        try await Task.sleep(for: .seconds(1.6))
        change { $0.liveState?.prompt = nil }
        guard attempts > 1 else {
            let error = DeviceFleetError.deviceNeeds(
                .enableUIAutomation, device: "demophone XS",
                detail: "WebDriverAgentRunner-Runner (1216) encountered an error (The test runner failed to initialize "
                    + "for UI testing. (Underlying Error: Timed out while enabling automation mode.))")
            change { $0.automationIssue = AutomationIssue(error) }
            throw error
        }
        change { $0.isAutomationReady = true }
        return list[0]
    }
    func stopAutomation(deviceID: DeviceID) -> FleetDevice { list[0] }
    func stopAllAutomation() {}
    func setAutomationReady(_ ready: Bool, deviceID: DeviceID) -> FleetDevice { list[0] }
    func updateAlias(_ alias: String, deviceID: DeviceID) -> FleetDevice { list[0] }
    func resetAlias(deviceID: DeviceID) -> FleetDevice { list[0] }
    func forget(deviceID: DeviceID) {}
    func acquire(deviceID: DeviceID, owner: String, ttl: TimeInterval) -> DeviceLease {
        DeviceLease(
            deviceID: deviceID, owner: owner, acquiredAt: Date(), expiresAt: Date(timeIntervalSinceNow: ttl))
    }
    func release(sessionID: UUID, owner: String) {}
    func submit(_ request: FleetJobRequest) throws -> FleetJob { throw DeviceFleetError.cancelled }
    func job(id: UUID) throws -> FleetJob { throw DeviceFleetError.cancelled }
    func cancelJob(id: UUID) {}
    func cancelAllJobs() {}
    func shutdown() {}
}
