import Foundation

/// The wire rules of the Supervisor as a development assistant: which host feature its client
/// messages need, and how the board is cut into lines.
extension ClientMessage {
    /// The host feature this message needs, or nil. A client sends it only to a host whose
    /// snapshot announces that feature (`isServed(by:)`): an older host would answer
    /// "unsupported message" or skip the line.
    public var requiredFeature: HostFeature? {
        switch self {
        case .openBoard, .closeBoard, .saveGoal, .setStep, .removeGoal, .followGoal, .actOnProposal, .dismissProposalRecord,
             .editNote, .confirmNote:
            .supervisorAssistant
        case .orderGoals, .reviseBrief:
            .assistantEdits
        case .openGrants, .giveGrant, .revokeGrants, .auditEntries, .sendProposedReply:
            .grants
        default:
            nil
        }
    }

    /// Whether a host that announced `features` serves this message.
    public func isServed(by features: Set<HostFeature>) -> Bool {
        requiredFeature.map(features.contains) ?? true
    }
}

/// How the board travels: one `boardState` line of at most `maxStateBytes`, then one
/// `goalUpdated` line for each goal that did not fit it. A goal at `BoardLimits` is far under
/// `LineCodec.maxLineBytes`, so every line can be sent.
public enum BoardWire {
    /// UTF-8 bytes of a `boardState` line, newline included.
    public static let maxStateBytes = 64 << 10
    /// Room for `{"boardState":{"_0":[` and `]}}` and the newline.
    static let envelopeBytes = 32

    /// The board's lines: the leading goals whose encoded sizes fit `maxStateBytes` in one
    /// `boardState` (always sent, empty when none fits), then each other goal on its own.
    public static func messages(_ goals: [GoalWithSteps]) -> [ServerMessage] {
        var budget = maxStateBytes - envelopeBytes
        var fitting: [GoalWithSteps] = []
        var index = goals.startIndex
        while index < goals.endIndex {
            // One comma between goals; a goal that cannot be encoded counts as too large.
            let size = ((try? LineCodec.encode(goals[index]).count) ?? LineCodec.maxLineBytes) + 1
            guard size <= budget else { break }
            budget -= size
            fitting.append(goals[index])
            index += 1
        }
        return [.boardState(fitting)] + goals[index...].map(ServerMessage.goalUpdated)
    }
}
