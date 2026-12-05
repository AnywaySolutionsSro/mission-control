import Foundation

/// What a request names, so an error answering it carries its target (`HostErrorSubject`).
extension ClientMessage {
    /// The case name, as on the wire (`"setSessionMode"`).
    public var requestName: String {
        Mirror(reflecting: self).children.first?.label ?? String(describing: self)
    }

    /// The subject of an error answering this request: its name, the session, path and item
    /// it names, and the id it carried for its answer.
    public var errorSubject: HostErrorSubject {
        HostErrorSubject(request: requestName, sessionId: namedSession, path: namedPath, itemId: namedItem, requestId: answerId)
    }

    /// The id a `runCommand` carries for its answer (`commandOutput.requestId`).
    private var answerId: UUID? {
        if case .runCommand(_, _, _, let requestId) = self { requestId } else { nil }
    }

    private var namedSession: String? {
        switch self {
        case .renameSession(let id, _), .sendText(let id, _, _, _, _, _), .sendNow(let id, _), .interrupt(let id),
             .retire(let id), .resumeSession(let id, _), .wakeSession(let id, _), .watchTimeline(let id, _), .unwatchTimeline(let id),
             .setSessionModel(let id, _, _), .restartSession(let id), .listChanges(let id, _), .fileDiff(let id, _, _),
             .readFile(let id, _, _), .watchPorts(let id), .unwatchPorts(let id), .listArtifacts(let id),
             .pinArtifact(let id, _), .unpinArtifact(let id, _), .readArtifactChunk(let id, _, _, _),
             .prepareArtifactDownload(let id, _), .beginAttachment(_, let id, _, _, _), .answerTrustPrompt(let id, _, _),
             .runCommand(let id, _, _, _), .setSessionMode(let id, _, _), .searchFiles(let id, _, _),
             .openInTerminal(let id, _, _), .returnFromTerminal(let id, _), .cancelInput(let id, _),
             .gitStatus(.session(let id)), .previewGitAction(.session(let id), _):
            id
        default:
            nil
        }
    }

    private var namedPath: String? {
        switch self {
        case .startSession(let path, _, _, _, _, _, _, _, _, _), .openProject(let path), .closeProject(let path),
             .refreshProjectSummary(let path), .requestIdeas(let path), .dismissProposal(_, let path),
             .sendThreadMessage(let path, _, _), .listConversations(let path),
             .resumeConversation(let path, _, _, _, _, _, _), .gitStatus(.project(let path)),
             .previewGitAction(.project(let path), _), .fetchProjectLogo(let path), .findProjectLogos(let path),
             .setProjectLogo(let path, _, _), .previewProjectSource(let path, _, _), .browseDirectory(let path),
             .addProjectSource(let path, _, _, _, _), .removeProjectSource(let path, _),
             .addSupervisorNote(let path, _, _), .deleteSupervisorNote(let path, _, _), .recordProposalControl(_, let path, _, _),
             .sendProposedReply(_, let path, _, _), .listMcpServers(_, let path?), .previewMcpChange(_, let path?, _),
             .readFolderTrust(_, let path), .trustFolder(_, let path, _):
            path
        case .saveGoal(let goal):
            goal.projectPath
        default:
            nil
        }
    }

    private var namedItem: String? {
        switch self {
        case .decide(let id, _, _, _, _, _, _), .answerQuestion(let id, _), .acceptIdea(let id, _),
             .dismissIdea(let id, _), .dismissProposal(let id, _), .confirmGitAction(let id),
             .readDownloadChunk(let id, _, _), .releaseArtifactDownload(let id), .beginAttachment(let id, _, _, _, _),
             .attachmentChunk(let id, _, _), .endAttachment(let id), .cancelAttachment(let id),
             .searchFiles(_, _, let id), .cancelInput(_, let id), .deleteSupervisorNote(_, let id, _), .runHookTest(let id, _),
             .setStep(let id, _), .removeGoal(let id), .followGoal(let id, _), .actOnProposal(let id, _, _),
             .dismissProposalRecord(let id), .editNote(let id, _, _), .confirmNote(let id, _), .recordProposalControl(let id, _, _, _),
             .sendProposedReply(let id, _, _, _),
             .reviseBrief(let id, _, _), .confirmMcpChange(let id, _), .discardMcpChange(let id):
            id.uuidString
        case .orderGoals(let ids):
            ids.first?.uuidString
        case .saveGoal(let goal):
            goal.id.uuidString
        case .readArtifactChunk(_, let id, _, _), .prepareArtifactDownload(_, let id):
            id
        case .runCommand(_, let command, _, _):
            command.name.rawValue
        case .sendText(_, _, let clientId?, _, _, _):
            clientId.uuidString
        case .beginLogin(let agent, _), .submitLoginCode(let agent, _), .cancelLogin(let agent), .updateAgent(let agent, _, _),
             .openSignInTerminal(let agent, _),
             .resumeConversation(_, let agent, _, _, _, _, _), .readFolderTrust(let agent, _), .trustFolder(let agent, _, _),
             .setMcpServersOff(let agent, _, _, _):
            agent.rawValue
        default:
            nil
        }
    }
}

/// The `ClientMessage.requestName`s a client routes `HostError`s by.
public enum RequestName {
    public static let decide = "decide"
    public static let setSessionMode = "setSessionMode"
    public static let watchTimeline = "watchTimeline"
    public static let unwatchTimeline = "unwatchTimeline"
    public static let runCommand = "runCommand"
    public static let interrupt = "interrupt"
    public static let openInTerminal = "openInTerminal"
    public static let returnFromTerminal = "returnFromTerminal"
    public static let retryLingeringCheck = "retryLingeringCheck"
    public static let skipLingeringCheck = "skipLingeringCheck"
    public static let setSessionModel = "setSessionModel"
    public static let restartSession = "restartSession"
    public static let listConversations = "listConversations"
    public static let beginLogin = "beginLogin"
    public static let submitLoginCode = "submitLoginCode"
    public static let openSignInTerminal = "openSignInTerminal"
    public static let updateAgent = "updateAgent"
    public static let sendText = "sendText"
    public static let sendSupervisorMessage = "sendSupervisorMessage"
    public static let runHookTest = "runHookTest"
    public static let recordProposalControl = "recordProposalControl"
    public static let searchFiles = "searchFiles"
    public static let fetchProjectLogo = "fetchProjectLogo"
    public static let addProjectSource = "addProjectSource"
    public static let removeProjectSource = "removeProjectSource"
    public static let addSupervisorNote = "addSupervisorNote"
    public static let actOnProposal = "actOnProposal"
    public static let saveGoal = "saveGoal"
    public static let editNote = "editNote"
    public static let confirmNote = "confirmNote"
    public static let listMcpServers = "listMcpServers"
    public static let previewMcpChange = "previewMcpChange"
    public static let confirmMcpChange = "confirmMcpChange"
    public static let setMcpServersOff = "setMcpServersOff"
    public static let readFolderTrust = "readFolderTrust"
    public static let trustFolder = "trustFolder"
    public static let startSession = "startSession"
    public static let resumeConversation = "resumeConversation"
    public static let deleteSupervisorNote = "deleteSupervisorNote"
    public static let orderGoals = "orderGoals"
    public static let reviseBrief = "reviseBrief"
    public static let giveGrant = "giveGrant"
    public static let sendProposedReply = "sendProposedReply"
}
