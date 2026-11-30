import Foundation
import MCProtocol

/// How the host's errors reach a client. Request handlers keep returning
/// `ServerMessage.error(text)`; the connection gives each one its subject (the request it
/// answers, `ClientMessage.errorSubject`) and its code (`HostErrorCode(hostText:)`), and its
/// writer sends the structured form only to a client that announced
/// `ClientFeature.structuredErrors` (`ServerMessage.forClient`).
extension ServerMessage {
    /// This reply as an answer to `request`: an `error` becomes a `failure` naming the
    /// request's subject, and a `failure` without a subject gets it. Every other message is
    /// unchanged.
    func answering(_ request: ClientMessage) -> ServerMessage {
        switch self {
        case .error(let text):
            .failure(HostError(HostErrorCode(hostText: text), message: text, subject: request.errorSubject))
        case .failure(let error) where error.subject == nil:
            .failure(HostError(error.code, message: error.message, subject: request.errorSubject))
        default:
            self
        }
    }

    /// The message as a client with or without structured errors reads it. A client that
    /// reads them gets every error as a `failure` (one no request caused has no subject);
    /// any other client gets every `failure` as its plain text.
    func forClient(structuredErrors: Bool) -> ServerMessage {
        switch self {
        case .error(let text) where structuredErrors:
            .failure(HostError(HostErrorCode(hostText: text), message: text))
        case .failure(let error) where !structuredErrors:
            .error(error.message)
        default:
            self
        }
    }
}

/// The host's error texts that a client acts on, shared by the handlers that send them and
/// the code table (`HostErrorCode(hostText:)`). An older client matches them as text.
enum HostErrorText {
    static let unknownSession = "unknown session"
    static let unknownProject = "unknown project"
    static let storeFailure = "store failure"
    /// Followed by ": " and the project's path.
    static let noLogo = "the project has no logo"
}

extension HostErrorCode {
    /// The code of one of the host's own error texts: the fixed texts its handlers return.
    /// A text it does not list (a refusal's own reason) is `refused`.
    init(hostText text: String) {
        if let code = Self.fixedTexts[text] {
            self = code
        } else if let code = Self.prefixes.first(where: { text.hasPrefix($0.prefix) })?.code {
            self = code
        } else {
            self = .refused
        }
    }

    static let fixedTexts: [String: HostErrorCode] = [
        HostErrorText.unknownSession: .unknownSession,
        HostEngine.timelineUnknownSession: .unknownSession,
        HostErrorText.unknownProject: .unknownProject,
        "unknown decision": .unknownItem,
        "unknown idea": .unknownItem,
        "unknown proposal": .unknownItem,
        "unknown note": .unknownItem,
        "unknown conversation": .unknownItem,
        "unknown agent": .invalid,
        HostEngine.notAQuestionError: .unknownItem,
        HostErrorText.storeFailure: .storeFailure,
        HostEngine.timelineStoreFailure: .storeFailure,
        HostEngine.timelineUnavailable: .unavailable,
        HostEngine.structuredUnavailable: .unavailable,
        HostEngine.housekeepingUnavailable: .unavailable,
        HealthWatch.unavailable: .unavailable,
        PortWatcher.tooManyWatches: .busy,
        "ports not available": .unavailable,
        "supervisor not available": .unavailable,
        "agent management not available": .unavailable,
        ControlServer.tooManyRequests: .busy,
        "session is busy": .busy,
        SupervisorService.replyAlreadySent: .refused,
        HostEngine.inTerminalReason: .refused,
        HandoffRefusal.working.reason: .busy,
        HandoffRefusal.busy.reason: .busy,
        HandoffRefusal.notDriven.reason: .unavailable,
        HandoffRefusal.noConversation.reason: .refused,
        HandoffRefusal.agentMissing.reason: .unavailable,
        HandoffRefusal.stillDriven.reason: .busy,
        HandoffRefusal.notStopped.reason: .failed,
        HandoffRefusal.alreadyOpen.reason: .busy,
        HandoffRefusal.ended.reason: .unknownSession,
        HandoffRefusal.terminal.reason: .failed,
        HandoffRefusal.stillRunning.reason: .failed,
        HandoffRefusal.launch.reason: .storeFailure,
        "update already running": .busy,
        "Software Update could not be opened": .failed,
        "the supervisor is still answering": .busy,
        ControlServer.unsupportedMessage: .unsupported,
        HostEngine.unsupportedCommand: .unsupported,
        "invalid message": .invalid,
        "invalid characters": .invalid,
        "text too long": .invalid,
        "message too long": .invalid,
        "empty message": .invalid,
        "invalid conversation": .invalid,
        "unknown model or effort": .invalid,
        HostEngine.tooManyMentions: .invalid,
        HostEngine.invalidMention: .invalid,
        HostEngine.slowDown: .busy,
        HostEngine.mayNotHaveBeenSent: .failed,
        HostEngine.exportFailed: .failed,
        HostEngine.codexForkUnavailable: .unavailable,
        HostEngine.onceOnlyNotice: .unsupported,
        HostEngine.noTerminalSignIn: .invalid,
        "tmux failed": .failed,
        HostEngine.lingeringUnknown: .unknownItem,
        HostEngine.lingeringChanged: .failed,
        HostEngine.lingeringNotEnded: .failed,
        HostEngine.lingeringNotStopped: .failed,
        HostEngine.lingeringChecking: .busy,
        "could not resume the conversation": .failed,
    ]

    private static let prefixes: [(prefix: String, code: HostErrorCode)] = [
        (HostErrorText.noLogo, .notFound),
        ("supervisor: ", .failed),
        ("could not start session", .failed),
        ("logo: ", .failed),
        // A conversation a terminal session from before the update holds (`lingeringText`).
        (HostEngine.lingeringTextPrefix, .busy),
    ]
}
