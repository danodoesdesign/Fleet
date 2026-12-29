import Darwin
import Foundation

/// One device on macOS's older device list, the one that phones are on when
/// they're plugged in, or when their older kind of Wi-Fi connection is on.
public struct UsbmuxDevice: Equatable, Sendable {
    public var udid: String
    public var connection: DeviceConnection

    public init(udid: String, connection: DeviceConnection) {
        self.udid = udid
        self.connection = connection
    }
}

public protocol UsbmuxDeviceListing: Sendable {
    /// `nil` when the list couldn't be read, which says nothing about any device.
    func devices() async -> [UsbmuxDevice]?
    /// Whether someone has tapped Trust for this Mac. `nil` when that's unknown.
    func hasTrustRecord(for udid: String) async -> Bool?
}

public extension UsbmuxDeviceListing {
    func hasTrustRecord(for udid: String) async -> Bool? { nil }
}

/// Reads the list from the service that macOS always runs. Reading it changes
/// nothing on a device and never makes one ask whether to trust this Mac.
public struct SystemUsbmuxDeviceList: UsbmuxDeviceListing {
    private let socketPath: String

    public init(socketPath: String = "/var/run/usbmuxd") { self.socketPath = socketPath }

    public func devices() async -> [UsbmuxDevice]? {
        let path = socketPath
        return await Task.detached { Self.ask(["MessageType": "ListDevices"], at: path).flatMap(Self.parse) }.value
    }

    /// Looks only at whether there is a record. The keys inside it are dropped unread.
    public func hasTrustRecord(for udid: String) async -> Bool? {
        let path = socketPath
        return await Task.detached {
            Self.ask(["MessageType": "ReadPairRecord", "PairRecordID": udid], at: path).flatMap {
                (try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any])
                    .map { $0["PairRecordData"] != nil }
            }
        }.value
    }

    static func parse(_ data: Data) -> [UsbmuxDevice]? {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let entries = root["DeviceList"] as? [[String: Any]]
        else { return nil }
        return entries.compactMap { entry in
            guard let properties = entry["Properties"] as? [String: Any],
                let serial = properties["SerialNumber"] as? String, !serial.isEmpty
            else { return nil }
            return UsbmuxDevice(
                udid: serial, connection: properties["ConnectionType"] as? String == "Network" ? .wifi : .usb)
        }
    }

    static func request(_ message: [String: String] = ["MessageType": "ListDevices"]) throws -> Data {
        let body = try PropertyListSerialization.data(
            fromPropertyList: (message as [String: Any]).merging(
                ["ClientVersionString": "Fleet", "ProgName": "Fleet", "kLibUSBMuxVersion": 3]
            ) { $1 }, format: .xml, options: 0)
        // Length including this header, protocol version 1, property list message 8, tag 1.
        return [UInt32(body.count + headerSize), 1, 8, 1].reduce(into: Data()) { data, field in
            withUnsafeBytes(of: field.littleEndian) { data.append(contentsOf: $0) }
        } + body
    }

    private static let headerSize = 16
    private static let largestReply = 4_194_304

    private static func ask(_ message: [String: String], at path: String) -> Data? {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var limit = timeval(tv_sec: 3, tv_usec: 0)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(descriptor, SOL_SOCKET, option, &limit, socklen_t(MemoryLayout<timeval>.size))
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0, let request = try? request(message) else { return nil }
        let sent = request.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        guard sent == request.count, let header = receive(headerSize, from: descriptor) else { return nil }
        let length = header.prefix(4).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        guard length > headerSize, length < largestReply,
            let body = receive(length - headerSize, from: descriptor)
        else { return nil }
        return body
    }

    private static func receive(_ count: Int, from descriptor: Int32) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count < count {
            let received = Darwin.read(descriptor, &buffer, min(buffer.count, count - data.count))
            guard received > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(received))
        }
        return data
    }
}
