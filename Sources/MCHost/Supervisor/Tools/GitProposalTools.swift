import Foundation
import MCProtocol

/// The git action proposal (push, draft pull request, worktree removal). The tool only
/// validates: it returns `ThreadAction.gitAction`, which the user sees as a card naming the
/// action and its target. The card's click asks the host for a preview, and only the Git
/// confirmation sheet, showing the host's exact command, sends `confirmGitAction`.
enum GitProposalTools {
    static let proposeGitAction = "propose_git_action"
    /// UTF-8 bytes of a session id.
    static let maxIdBytes = 128
    /// Kept worktrees searched for an id.
    static let maxKeptWorktrees = 512

    static let unknownAction = ToolRefusal("refused: the action must be push, createDraftPR or removeWorktree")
    static let unreadable = ToolRefusal("refused: the project's git state can't be read")
    static let foreignSession = ToolRefusal("refused: no session of this project has that id")
    static let noKeptWorktree = ToolRefusal("refused: that session has no kept worktree")
    static let worktreeNeedsSession = ToolRefusal("refused: give the session whose kept worktree to remove")

    static let group = SupervisorToolGroup(
        name: "gitProposal", tools: all,
        guidance: "When the user asks to push, open a draft pull request or remove a kept worktree, call "
            + "\(proposeGitAction). The user reviews the exact command before anything runs.")

    static let all: [SupervisorTool] = [
        SupervisorTool(
            name: proposeGitAction,
            description: "Propose pushing the branch, opening a draft pull request or removing an ended session's kept "
                + "worktree, only when the user asks. Without sessionId it is the project's own checkout. The user "
                + "reviews the exact command and confirms; nothing runs until then.",
            inputSchema: SupervisorTool.schema(
                ["action": .object(["type": .string("string"), "enum": .array(GitAction.allCases.map { .string($0.rawValue) })]),
                 "sessionId": SupervisorTool.string("A session id from list_sessions, or a kept worktree's session")],
                required: ["action"]),
            kinds: [.chat], needsProject: true, cost: .subprocess, handler: .propose(propose(_:_:)))
    ]

    /// The action on its target, when the project's git state can be read and the target is
    /// one of this project's: its own checkout, a session of it (push, draft pull request),
    /// or a worktree it kept (removal).
    @Sendable static func propose(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        guard let raw = input["action"]?.stringValue, let action = GitAction(rawValue: raw) else {
            return .failure(unknownAction)
        }
        let sessionId: String?
        switch input["sessionId"] {
        case nil, .null?: sessionId = nil
        case .string(let id)?: sessionId = id
        default: return .failure(action == .removeWorktree ? noKeptWorktree : foreignSession)
        }
        guard let info = await context.app.gitState(context.projectPath), info.problem == nil else {
            return .failure(unreadable)
        }
        return target(action, sessionId: sessionId, info: info, context: context).map { .gitAction(target: $0, action: action) }
    }

    /// Where `action` runs. An id is matched exactly against the host's own lists, after its
    /// length is checked, so an empty, over-long or altered id matches nothing.
    static func target(
        _ action: GitAction, sessionId: String?, info: GitInfo, context: ToolContext
    ) -> Result<GitTarget, ToolRefusal> {
        guard let sessionId else {
            return action == .removeWorktree ? .failure(worktreeNeedsSession) : .success(.project(path: context.projectPath))
        }
        let bounded = (1...maxIdBytes).contains(sessionId.utf8.count)
        if action == .removeWorktree {
            let kept = bounded && info.keptWorktrees.prefix(maxKeptWorktrees).contains { $0.sessionId == sessionId }
            return kept ? .success(.session(id: sessionId)) : .failure(noKeptWorktree)
        }
        let ours = bounded && context.sessions.contains { $0.id == sessionId && $0.projectPath == context.projectPath }
        return ours ? .success(.session(id: sessionId)) : .failure(foreignSession)
    }
}
