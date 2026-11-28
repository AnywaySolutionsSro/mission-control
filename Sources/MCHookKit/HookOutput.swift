import Foundation
import MCProtocol

/// What `mc-hook` writes to stdout and its exit code.
public struct HookOutput: Equatable, Sendable {
    public let stdout: Data
    public let exitCode: Int32

    public init(stdout: Data, exitCode: Int32) {
        self.stdout = stdout
        self.exitCode = exitCode
    }

    /// Empty stdout, exit 0: Claude Code shows its normal permission prompt.
    public static let noDecision = HookOutput(stdout: Data(), exitCode: 0)

    /// Used when a deny arrives with no message, or one that sanitises to nothing.
    static let defaultDenyMessage = "Denied in AI Mission Control"
    static let maxMessageLength = 500

    /// The verified `PermissionRequest` decision JSON (docs/notes/hook-behaviour.md).
    /// The deny message is untrusted host text, so it is reduced to plain single-line text.
    /// An allow carries `updatedInput` only when it is an object (an answered
    /// `AskUserQuestion`: Claude's input plus `answers`, verified on Claude Code 2.1.332).
    static func permissionDecision(_ verdict: Verdict, message: String?, updatedInput: JSONValue? = nil) -> HookOutput {
        let decision: JSONValue
        switch verdict {
        case .allow:
            if let updatedInput, case .object = updatedInput {
                decision = .object(["behavior": .string("allow"), "updatedInput": updatedInput])
            } else {
                decision = .object(["behavior": .string("allow")])
            }
        case .deny:
            let text = TextSanitizer.plain(message ?? "", maxLength: maxMessageLength)
            decision = .object([
                "behavior": .string("deny"),
                "message": .string(text.isEmpty ? defaultDenyMessage : text),
            ])
        }
        let root = JSONValue.object([
            "hookSpecificOutput": .object([
                "hookEventName": .string("PermissionRequest"),
                "decision": decision,
            ]),
        ])
        return HookOutput(stdout: encoded(root), exitCode: 0)
    }

    /// One JSON line, or empty (no decision) if encoding fails.
    static func encoded<T: Encodable>(_ value: T) -> Data {
        (try? LineCodec.encode(value)) ?? Data()
    }
}
