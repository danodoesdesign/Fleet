import Foundation

/// An app on a device that a person could open.
public struct InstalledApp: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { identifier }
    public var identifier: String
    public var name: String
    /// Built and installed from a Mac rather than a store.
    public var isOwnBuild: Bool
    /// False while `name` is only a guess from the identifier.
    public var hasProperName: Bool

    public init(identifier: String, name: String, isOwnBuild: Bool = false, hasProperName: Bool = true) {
        self.identifier = identifier
        self.name = name
        self.isOwnBuild = isOwnBuild
        self.hasProperName = hasProperName
    }

    /// Own apps first, then by name.
    public static func inListOrder(_ apps: [InstalledApp]) -> [InstalledApp] {
        apps.sorted {
            if $0.isOwnBuild != $1.isOwnBuild { return $0.isOwnBuild }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

public protocol InstalledAppListing: Sendable {
    /// With `readingNames` false the answer comes back at once and may hold
    /// guessed names; with it true, Fleet takes the extra step to read them.
    func apps(on device: FleetDevice, readingNames: Bool) async throws -> [InstalledApp]
}

public struct AppleInstalledAppLister: InstalledAppListing {
    public let runner: any CommandRunning
    public let xcrunURL: URL
    public let temporaryDirectory: URL
    public let older: OlderApplePhones?

    public init(
        runner: any CommandRunning = ProcessCommandRunner(),
        xcrunURL: URL = URL(fileURLWithPath: "/usr/bin/xcrun"),
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        older: OlderApplePhones? = nil
    ) {
        self.older = older
        self.runner = runner
        self.xcrunURL = xcrunURL
        self.temporaryDirectory = temporaryDirectory
    }

    public func apps(on device: FleetDevice, readingNames: Bool) async throws -> [InstalledApp] {
        if device.isOlderApple, let older { return try await older.apps(on: device, readingNames: readingNames) }
        let outputURL = temporaryDirectory.appendingPathComponent("device-fleet-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: outputURL) }
        let invocation = CommandInvocation(
            executableURL: xcrunURL,
            arguments: [
                "devicectl", "device", "info", "apps", "--device", device.nativeIdentifier, "--include-all-apps",
                "--timeout", "30", "--json-output", outputURL.path,
            ]
        )
        _ = try (await runner.run(invocation)).requireSuccess(for: invocation)
        return try Self.parse(Data(contentsOf: outputURL))
    }

    /// Built-in apps that can't be removed but that people do open. The rest
    /// of that group is background machinery with no screen of its own.
    private static let builtInApps: Set<String> = [
        "com.apple.mobilephone", "com.apple.Preferences", "com.apple.appleseed.FeedbackAssistant",
        "com.apple.mobilesafari", "com.apple.MobileSMS", "com.apple.camera", "com.apple.mobileslideshow",
        "com.apple.AppStore",
    ]

    static func parse(_ data: Data) throws -> [InstalledApp] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let result = root["result"] as? [String: Any],
            let entries = result["apps"] as? [[String: Any]]
        else { throw DeviceFleetError.invalidDiscoveryData("devicectl JSON is missing result.apps") }
        let apps = entries.compactMap { entry -> InstalledApp? in
            guard let identifier = entry["bundleIdentifier"] as? String, !identifier.isEmpty,
                entry["hidden"] as? Bool != true, entry["appClip"] as? Bool != true,
                entry["removable"] as? Bool == true || builtInApps.contains(identifier),
                // Fleet's own helper; opening it does nothing useful.
                !identifier.contains("WebDriverAgentRunner")
            else { return nil }
            return InstalledApp(
                identifier: identifier,
                name: (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? identifier,
                isOwnBuild: entry["builtByDeveloper"] as? Bool == true)
        }
        return InstalledApp.inListOrder(apps)
    }
}

/// Lists apps with an icon in the launcher. Android doesn't hand over their
/// names, so Fleet reads the two small files that hold them from each app,
/// once per version, and remembers the answer.
public actor AndroidInstalledAppLister: InstalledAppListing {
    private struct Package: Sendable {
        var identifier: String
        var version: String
        var isOwnBuild: Bool
        var cacheKey: String { "\(identifier)@\(version)" }
    }

    private let runner: any CommandRunning
    private let adbURL: URL
    private let aapt2URL: URL?
    private let cacheURL: URL
    private let temporaryDirectory: URL
    private var names: [String: String]?

    public init(
        runner: any CommandRunning = ProcessCommandRunner(),
        adbURL: URL,
        aapt2URL: URL? = AutomationRuntimeLocator.defaultAAPT2URL(),
        cacheURL: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        self.runner = runner
        self.adbURL = adbURL
        self.aapt2URL = aapt2URL
        self.cacheURL = cacheURL
        self.temporaryDirectory = temporaryDirectory
    }

    static let listScript =
        "cmd package query-activities --brief --components -a android.intent.action.MAIN "
        + "-c android.intent.category.LAUNCHER; pm list packages -i --show-versioncode; echo ---; pm list packages -3"

    public func apps(on device: FleetDevice, readingNames: Bool) async throws -> [InstalledApp] {
        let invocation = CommandInvocation(
            executableURL: adbURL, arguments: ["-s", device.nativeIdentifier, "shell", Self.listScript])
        let result = try (await runner.run(invocation)).requireSuccess(for: invocation)
        let packages = Self.parse(result.standardOutputString)
        var known = loadNames()
        if readingNames, let aapt2URL {
            let missing = packages.filter { known[$0.cacheKey] == nil }
                .sorted { $0.isOwnBuild && !$1.isOwnBuild }
            // Two at a time keeps a phone on Wi-Fi responsive to everything else.
            for start in stride(from: 0, to: missing.count, by: 2) {
                try Task.checkCancellation()
                await withTaskGroup(of: (String, String?).self) { group in
                    for package in missing[start..<min(start + 2, missing.count)] {
                        group.addTask { [self] in
                            (package.cacheKey, await readName(of: package.identifier, device: device, aapt2: aapt2URL))
                        }
                    }
                    for await (key, name) in group { if let name { known[key] = name } }
                }
                saveNames(known)
            }
        }
        return InstalledApp.inListOrder(
            packages.map {
                let name = known[$0.cacheKey]
                return InstalledApp(
                    identifier: $0.identifier, name: name ?? Self.guessedName(for: $0.identifier),
                    isOwnBuild: $0.isOwnBuild, hasProperName: name != nil)
            })
    }

    private static func parse(_ output: String) -> [Package] {
        var openable: [String] = []
        var details: [String: (version: String, hasInstaller: Bool)] = [:]
        var addedByPerson = Set<String>()
        var isAfterSeparator = false
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "---" {
                isAfterSeparator = true
            } else if line.hasPrefix("package:") {
                let fields = line.dropFirst(8).split(separator: " ").map(String.init)
                guard let identifier = fields.first else { continue }
                if isAfterSeparator {
                    addedByPerson.insert(identifier)
                } else {
                    let version = fields.first { $0.hasPrefix("versionCode:") }.map { String($0.dropFirst(12)) } ?? "?"
                    let installer = fields.first { $0.hasPrefix("installer=") }.map { String($0.dropFirst(10)) }
                    details[identifier] = (version, installer != nil && installer != "null")
                }
            } else if !line.contains(" "), !line.contains("="), let slash = line.firstIndex(of: "/") {
                let identifier = String(line[..<slash])
                if isPackageName(identifier), !openable.contains(identifier) { openable.append(identifier) }
            }
        }
        return openable.map {
            Package(
                identifier: $0, version: details[$0]?.version ?? "?",
                isOwnBuild: addedByPerson.contains($0) && details[$0]?.hasInstaller == false)
        }
    }

    static func isPackageName(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$"#, options: .regularExpression) != nil
    }

    /// "org.example.review.storage_battery" reads as "Storage battery" until the real name arrives.
    static func guessedName(for identifier: String) -> String {
        let generic: Set<String> = ["android", "app", "apps", "mobile", "client", "main"]
        let parts = identifier.split(separator: ".").map(String.init)
        let part = parts.last { !generic.contains($0.lowercased()) } ?? parts.last ?? identifier
        let words = part.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    private nonisolated func readName(of identifier: String, device: FleetDevice, aapt2: URL) async -> String? {
        let folder = temporaryDirectory.appendingPathComponent("device-fleet-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let prefix = ["-s", device.nativeIdentifier]
            let pathResult = try await runner.run(
                CommandInvocation(executableURL: adbURL, arguments: prefix + ["shell", "pm", "path", identifier]))
            guard
                let path = pathResult.standardOutputString.split(whereSeparator: \.isNewline)
                    .map({ $0.trimmingCharacters(in: .whitespaces) })
                    .first(where: { $0.hasPrefix("package:/") && $0.hasSuffix(".apk") })?.dropFirst(8),
                !path.contains("'")
            else { return nil }
            var files: [String] = []
            for name in ["AndroidManifest.xml", "resources.arsc"] {
                let part = try await runner.run(
                    CommandInvocation(
                        executableURL: adbURL, arguments: prefix + ["exec-out", "unzip -p '\(path)' \(name)"]))
                guard part.exitCode == 0, !part.standardOutput.isEmpty else { return nil }
                let file = folder.appendingPathComponent(name)
                try part.standardOutput.write(to: file)
                files.append(file.path)
            }
            let archive = folder.appendingPathComponent("names.apk")
            let zip = CommandInvocation(
                executableURL: URL(fileURLWithPath: "/usr/bin/zip"),
                arguments: ["-q", "-0", "-j", archive.path] + files)
            _ = try (await runner.run(zip)).requireSuccess(for: zip)
            // aapt2 complains about the icons that were left behind, after
            // printing the name, so its exit code isn't useful.
            let badging = try await runner.run(
                CommandInvocation(executableURL: aapt2, arguments: ["dump", "badging", archive.path]))
            return Self.label(inBadging: badging.standardOutputString)
        } catch {
            return nil
        }
    }

    static func label(inBadging output: String) -> String? {
        let prefix = "application-label:'"
        guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(prefix) }),
            line.hasSuffix("'")
        else { return nil }
        let label = line.dropFirst(prefix.count).dropLast().trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : label
    }

    private func loadNames() -> [String: String] {
        if let names { return names }
        let loaded =
            (try? Data(contentsOf: cacheURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
            ?? [:]
        names = loaded
        return loaded
    }

    private func saveNames(_ value: [String: String]) {
        let merged = loadNames().merging(value) { _, new in new }
        names = merged
        guard let data = try? JSONEncoder().encode(merged) else { return }
        try? FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cacheURL, options: .atomic)
    }
}
