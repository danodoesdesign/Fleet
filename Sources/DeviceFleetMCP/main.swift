import Darwin
import DeviceFleetAgentSupport
import Foundation

@main
enum DeviceFleetMCPMain {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let socketPath: String?
        do {
            socketPath = try parseSocketPath(arguments)
        } catch {
            write("DeviceFleetMCP: \(error)\n", to: .standardError)
            Darwin.exit(2)
        }

        let server = MCPServer(executor: SocketAgentCommandExecutor(socketPath: socketPath))
        while let line = readLine(strippingNewline: true) {
            if let response = await server.process(line: line) {
                write(response + "\n", to: .standardOutput)
            }
        }
    }

    private static func parseSocketPath(_ arguments: [String]) throws -> String? {
        guard !arguments.isEmpty else { return ProcessInfo.processInfo.environment["DEVICE_FLEET_SOCKET_PATH"] }
        guard arguments.count == 2, arguments[0] == "--socket", !arguments[1].isEmpty else {
            throw MCPMainError.invalidArguments
        }
        return arguments[1]
    }

    private static func write(_ value: String, to handle: FileHandle) {
        handle.write(Data(value.utf8))
    }
}

private enum MCPMainError: Error, CustomStringConvertible {
    case invalidArguments

    var description: String { "usage: DeviceFleetMCP [--socket PATH]" }
}
