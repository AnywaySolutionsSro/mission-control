import Foundation
import MCProtocol

/// "Approve from phone": when the phone is asked, and how its verified answers are applied.
extension HostEngine {
    /// The hook's message when the phone denies.
    static let phoneDenyReason = "Denied from the phone."

    /// Installs, replaces or (with nil) removes the phone service. A service with the same
    /// settings as the running one is ignored, so saving unrelated settings keeps the
    /// buttons already on the phone working.
    public func setPhone(_ service: PhoneApprovals?) async {
        if let service, let phone, phone.settings == service.settings { return }
        let previous = phone
        phone = service
        await previous?.stop()
        await service?.start { [self] id, verdict, commandHash in
            await decideFromPhone(id: id, verdict: verdict, commandHash: commandHash)
        }
    }

    /// Settings' test push; `.unavailable` while phone approvals are off.
    public func testPhone() async -> PhoneApprovals.TestOutcome {
        await phone?.runTest() ?? .unavailable
    }

    /// Tells the phone about a new pending decision. Without phone approvals this is the
    /// headline-only push, at once, when approvals are a kind the user wants on the phone.
    /// With them the push carries buttons, and goes out at once only when no laptop is
    /// connected; otherwise after the configured delay, and only if the decision is still
    /// pending then. Only a remote client (one that came through `mc-relay`) is a laptop:
    /// the Studio's own window is always connected, and waiting for it would delay every
    /// push while the user is away.
    func notifyPhone(of record: DecisionRecord, tool: String, project: String) {
        // A question is answered in the app only: a push without buttons, nor its text.
        guard tool != QuestionLimits.toolName else {
            notify(.question, sessionId: record.sessionId, headline: Headline.questionNotification(project: project))
            return
        }
        guard let phone else {
            notify(.approval, sessionId: record.sessionId, headline: Headline.notification(toolName: tool, project: project))
            return
        }
        let wait = remoteClientCount == 0 ? Duration.zero : phone.settings.phone.delay
        Task {
            if wait > .zero {
                guard (try? await phone.sleep(wait)) != nil else { return }
            }
            await self.pushToPhone(record.id, project: project, through: phone)
        }
    }

    private func pushToPhone(_ id: UUID, project: String, through service: PhoneApprovals) async {
        guard phone === service, let record = pendingDecision(id) else { return }
        await service.push(record, project: project, hookInProject: hooksInProject.contains(id))
    }

    /// Remembers that the hook of pending decision `id` ran inside the session's checkout
    /// (`root`), the first condition of an approve from the phone.
    func notePhoneScope(of id: UUID, cwd: URL?, root: URL) {
        if Self.hookRanInside(cwd, root: root) { hooksInProject.insert(id) }
    }

    /// The hook's working directory is `root` or below it, judged on the path as given:
    /// `..` is folded first, and no link on the way may lead out (`PathGuard`, which reads
    /// links without following them, so nothing outside is touched). No cwd is outside.
    static func hookRanInside(_ cwd: URL?, root: URL) -> Bool {
        guard let cwd else { return false }
        let path = cwd.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        guard path == rootPath || path.hasPrefix(rootPath + "/") else { return false }
        return PathGuard.staysInside(root: rootPath, relative: String(path.dropFirst(rootPath.count)))
    }

    /// Applies a verdict whose token `PhoneApprovals` has verified. The record is read
    /// again here: only a pending decision can be decided, only when its command is the
    /// one the button was made for (`commandHash`), and an approve only when its hook ran in
    /// the session's checkout and `PhoneScope` still allows it. Recorded as decided by `.phone`.
    func decideFromPhone(id: UUID, verdict: Verdict, commandHash: String) -> PhoneApprovals.Outcome {
        guard let record = pendingDecision(id) else { return .notPending }
        guard record.toolName != QuestionLimits.toolName else { return .notApprovable }
        guard PhoneToken.commandHash(of: record.detail, notes: record.notes) == commandHash else { return .commandChanged }
        guard verdict == .deny || (hooksInProject.contains(id) && PhoneScope.mayApprove(record)) else {
            return .notApprovable
        }
        let errors = decide(id: id, verdict: verdict, message: verdict == .deny ? Self.phoneDenyReason : nil, by: .phone)
        return errors.isEmpty ? .decided : .failed
    }

    /// Nil also when the store cannot be read: nothing is decided then.
    private func pendingDecision(_ id: UUID) -> DecisionRecord? {
        (try? store.pendingDecisions())?.first { $0.id == id }
    }
}
