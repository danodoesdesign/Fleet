import Darwin
import DeviceFleetAgentSupport
import Foundation

@main
enum DeviceFleetCLIMain {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let socketPath = (try? CLIParser.parse(arguments: arguments))?.socketPath
        let result = await CLIApplication.run(
            arguments: arguments,
            executor: SocketAgentCommandExecutor(socketPath: socketPath)
        )
        write(result.standardOutput, to: .standardOutput)
        write(result.standardError, to: .standardError)
        Darwin.exit(result.exitCode)
    }

    private static func write(_ value: String, to handle: FileHandle) {
        guard !value.isEmpty else { return }
        handle.write(Data(value.utf8))
    }
}
