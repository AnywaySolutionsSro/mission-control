import Foundation
import MCProtocol

/// The `propose_session` tool of a chat run: the model proposes a session (an open idea of
/// this project, a prompt, or both) and the host turns it into a thread action the user may
/// start. Never a start: the user's permission pick is the consent.
enum SessionProposal {
    static let tool = "propose_session"
    static let maxPromptBytes = IdeaSchema.maxPromptBytes

    struct Refused: Error, Equatable {
        let reason: String
    }

    static let definition: JSONValue = .object([
        "name": .string(tool),
        "description": .string(
            "Propose a session for the user to start, only when the user asks to start one (for example \"start the "
                + "second idea\"). Give ideaId (from the open ideas list) to carry out an idea, and/or prompt (the "
                + "session's first prompt). The user sees a card and picks how much the session may do; nothing "
                + "starts until then. Call it at most once per reply."),
        "input_schema": .object([
            "type": .string("object"),
            "properties": .object([
                "ideaId": .object(["type": .string("string"), "description": .string("The id of an open idea")]),
                "prompt": .object(["type": .string("string"), "maxLength": .number(Double(maxPromptBytes))]),
            ]),
            "additionalProperties": .bool(false),
        ]),
    ])

    /// The action for a `propose_session` input. The idea must be one of `ideas` (the open
    /// ideas of `projectPath`); the prompt is cleaned and bounded, and falls back to the
    /// idea's proposed prompt, then its title and rationale.
    static func validate(_ input: JSONValue, projectPath: String, ideas: [SupervisorIdea]) throws(Refused) -> ThreadAction {
        let rawId = input["ideaId"]?.stringValue.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        var idea: SupervisorIdea?
        if let rawId {
            guard let id = UUID(uuidString: rawId),
                  let found = ideas.first(where: { $0.id == id && $0.projectPath == projectPath && $0.status != .dismissed })
            else { throw Refused(reason: "refused: no open idea of this project has that id") }
            idea = found
        }
        let given = input["prompt"]?.stringValue.map(cleaned) ?? ""
        let prompt = given.isEmpty ? idea.map(fallbackPrompt) ?? "" : given
        guard !prompt.isEmpty else { throw Refused(reason: "refused: give an ideaId or a prompt") }
        return .startSession(ideaId: idea?.id, prompt: prompt)
    }

    /// The prompt an idea starts a session with.
    static func fallbackPrompt(_ idea: SupervisorIdea) -> String {
        let proposed = idea.proposedPrompt.map(cleaned) ?? ""
        return proposed.isEmpty ? cleaned(idea.title + "\n\n" + idea.rationale) : proposed
    }

    private static func cleaned(_ text: String) -> String {
        SupervisorText.clean(text, maxBytes: maxPromptBytes).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
