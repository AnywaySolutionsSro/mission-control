// mc-hook: the command hook Claude Code runs. All logic lives in MCHookKit.
import Foundation
import MCHookKit

let output = await HookRunner.runCommand(
    arguments: CommandLine.arguments,
    environment: ProcessInfo.processInfo.environment,
    input: FileHandle.standardInput
)
try? FileHandle.standardOutput.write(contentsOf: output.stdout)
exit(output.exitCode)
