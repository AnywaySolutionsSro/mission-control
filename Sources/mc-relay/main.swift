// mc-relay: the forced command for the app's SSH key. All logic lives in MCRelayKit.
import Darwin
import Foundation
import MCRelayKit

// A client that hangs up must end the relay with a write error, not a signal.
signal(SIGPIPE, SIG_IGN)

let status = Relay.run(
    arguments: Array(CommandLine.arguments.dropFirst()),
    environment: ProcessInfo.processInfo.environment,
    system: Relay.System(
        input: STDIN_FILENO,
        output: STDOUT_FILENO,
        errorOutput: STDERR_FILENO,
        isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
        exec: { path, arguments in
            var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
            execv(path, &argv)
        }
    )
)
exit(status)
