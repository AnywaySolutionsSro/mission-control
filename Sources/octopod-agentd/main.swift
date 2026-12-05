// octopod-agentd: one session's broker, which outlives the app. All logic lives in MCHost
// (`BrokerMain`).
import Darwin
import MCHost

// A host that hangs up must end a write with an error, not the broker with a signal.
signal(SIGPIPE, SIG_IGN)
exit(BrokerMain.run(CommandLine.arguments, system: .live))
