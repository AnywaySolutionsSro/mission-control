import Foundation
import MCProtocol

/// "Approve from phone": when the phone is asked, and how its verified answers are applied.
extension HostEngine {
    /// What the agent is told when the phone denies.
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
    func notifyPhone(of record: DecisionRecord, project: String) {
        // A question is answered in the app only: a push without buttons, nor its text.
        guard record.toolName != QuestionLimits.toolName else {
            notify(.question, sessionId: record.sessionId, headline: Headline.questionNotification(project: project))
            return
        }
        guard let phone else {
            let headline = Headline.notification(toolName: record.toolName, project: project)
            notify(.approval, sessionId: record.sessionId, headline: headline)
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
        await service.push(record, project: project, hookInProject: runsInCheckout(record))
    }

    /// The request behind pending decision `record` runs in its session's checkout or below
    /// it, the first condition of an approve from the phone. Judged from the live request
    /// each time (`PendingApprovals.cwdInside`): Codex names the working directory, Claude's
    /// is its session's last reported one. No request, session or working directory is outside.
    func runsInCheckout(_ record: DecisionRecord) -> Bool {
        guard let session = try? session(record.sessionId) else { return false }
        return pending.cwdInside(decision: record.id, checkout: checkoutRoot(of: session))
    }

    /// Applies a verdict whose token `PhoneApprovals` has verified. The record is read
    /// again here: only a pending decision can be decided, never a question, only when its
    /// command is the one the button was made for (`commandHash`), and an approve only when
    /// its request runs in the session's checkout and `PhoneScope` still allows it.
    /// Recorded as decided by `.phone`; `decide` then holds it to what any allow is held to.
    func decideFromPhone(id: UUID, verdict: Verdict, commandHash: String) async -> PhoneApprovals.Outcome {
        guard let record = pendingDecision(id) else { return .notPending }
        guard record.toolName != QuestionLimits.toolName else { return .notApprovable }
        guard PhoneToken.commandHash(of: record.detail, notes: record.notes) == commandHash else { return .commandChanged }
        guard verdict == .deny || (runsInCheckout(record) && PhoneScope.mayApprove(record)) else {
            return .notApprovable
        }
        let wish = DecisionWish(verdict: verdict, message: verdict == .deny ? Self.phoneDenyReason : nil, decider: .phone)
        guard await decide(id: id, wish).isEmpty else { return .failed }
        // An approve of a request that changed since its push was denied: the phone is told.
        guard verdict == .allow, (try? store.decision(id: id))?.status == .denied else { return .decided }
        // The project is the record's own: its headline starts with it.
        notifyAlways(headline: record.headline.components(separatedBy: " · ")[0] + Self.phoneChangedNotice)
        return .changed
    }
}
