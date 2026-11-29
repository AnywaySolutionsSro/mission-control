import MCProtocol

/// What a driver can be asked to do beyond a turn. The design calls it `AgentCommand`; it
/// is the wire's `SessionCommand`, so a client's request reaches the driver unchanged and
/// there is one list of commands, not two to keep alike.
public typealias AgentCommand = SessionCommand
