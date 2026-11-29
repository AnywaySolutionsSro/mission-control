import Foundation
import MCProtocol

/// What a Codex session last told app-server to run with: the approval policy, the sandbox
/// and the collaboration mode, as the wire names them. Codex keeps it for whatever starts
/// next without a policy of its own (a review, a queued message).
///
/// The session emits it (`AgentEvent.policy`) whenever it changes. The host stores the
/// last one and hands it back in `AgentLaunchSpec.lastAppliedPolicy`: a journal that was cut
/// no longer says it. A value that is not one Octopod sends reads as "not known".
public struct CodexPolicy: Sendable, Equatable, Codable {
    /// `on-request` or `never`.
    public let approval: String
    /// `readOnly` or `workspaceWrite`.
    public let sandbox: String
    public let network: Bool
    /// `default` or `plan`.
    public let collaboration: String

    public init(approval: String, sandbox: String, network: Bool, collaboration: String) {
        self.approval = approval
        self.sandbox = sandbox
        self.network = network
        self.collaboration = collaboration
    }
}

extension CodexPolicy {
    private static let sandboxes: [CodexSandboxPolicy] = [
        .readOnly(network: false), .readOnly(network: true), .workspaceWrite(network: false), .workspaceWrite(network: true),
    ]
    private static let collaborations: [CodexCollaboration] = [.standard, .plan]

    init(_ applied: CodexSession.AppliedPolicy) {
        let sandbox: (name: String, network: Bool) = switch applied.sandbox {
        case .readOnly(let network): ("readOnly", network)
        case .workspaceWrite(let network): ("workspaceWrite", network)
        }
        self.init(
            approval: applied.approval.rawValue, sandbox: sandbox.name, network: sandbox.network,
            collaboration: applied.collaboration.mode)
    }

    /// The policy as the session keeps it, or nil when any part is not one Octopod sends.
    var applied: CodexSession.AppliedPolicy? {
        let named: JSONValue = .object(["type": .string(sandbox), "networkAccess": .bool(network)])
        guard let approval = CodexApprovalPolicy(rawValue: approval),
              let sandbox = Self.sandboxes.first(where: { $0.json == named }),
              let collaboration = Self.collaborations.first(where: { $0.mode == self.collaboration })
        else { return nil }
        return CodexSession.AppliedPolicy(approval: approval, sandbox: sandbox, collaboration: collaboration)
    }
}
