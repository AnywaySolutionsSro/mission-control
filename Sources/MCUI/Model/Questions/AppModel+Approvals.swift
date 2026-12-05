import Foundation
import MCProtocol

/// What a verdict carries beyond allow or deny (protocol version 3): how far an allow
/// reaches, a form's values, the mode to continue a plan in.
struct DecisionExtras: Equatable, Sendable {
    var scope: DecisionScope?
    var form: [String: JSONValue]?
    var switchMode: PermissionMode?

    static let empty = DecisionExtras()

    var isEmpty: Bool { self == .empty }
}

/// The three decision keys on a focused approval card (spec §8a.3, R17): `y` allows, `n`
/// denies (it opens the note field; Return sends), `a` allows for the session, and only
/// when the agent offered that. Every card action names its intent, so the hint drawn next
/// to it comes from the same table the key router reads.
public enum ApprovalIntent: Equatable, Sendable, CaseIterable {
    case allow, deny, allowForSession

    public var key: Character {
        switch self {
        case .allow: "y"
        case .deny: "n"
        case .allowForSession: "a"
        }
    }
}

/// Plans, forms and scoped approvals. Each of their verdicts goes through `decide`, which
/// re-checks what each one carries against its record (`admitted(_:for:verdict:)`).
extension AppModel {
    /// The modes a plan may be approved into. Never `bypass`: a plan approval only ever
    /// narrows to edits the user accepts, or back to asking.
    static let planModes: Set<PermissionMode> = [.acceptEdits, .rules]

    /// The extras to send with `verdict` on `record`, or `nil` to refuse the verdict: a deny
    /// carries none; `.session` only where the agent offered it; a form's values only on its
    /// form, and always (an allow without them would accept nothing the user filled in); a mode
    /// switch only on a plan, and never into `bypass`.
    static func admitted(_ extras: DecisionExtras, for record: DecisionRecord, verdict: Verdict) -> DecisionExtras? {
        guard verdict == .allow else { return .empty }
        if extras.scope == .session, !record.offersSessionScope { return nil }
        switch (record.form, extras.form) {
        case (nil, nil): break
        case (let prompt?, let values?): guard FormCardModel.validates(values, against: prompt) else { return nil }
        default: return nil
        }
        if let mode = extras.switchMode, record.plan == nil || !planModes.contains(mode) { return nil }
        return extras
    }

    // MARK: Cards

    /// The pending plan of a decision, for its card; `nil` when it is not a plan.
    public func planCard(for id: UUID) -> PlanCardModel? {
        sanitized[id]?.record.plan.map { PlanCardModel($0) }
    }

    /// The pending form of a decision with what the user entered so far, for its card;
    /// `nil` when it is not a form. Kept per decision, so a rebuild of the card keeps it.
    public func formCard(for id: UUID) -> FormCardModel? {
        guard let prompt = sanitized[id]?.record.form else { return nil }
        guard let draft = formDrafts[id], draft.prompt == prompt else { return FormCardModel(prompt) }
        return draft
    }

    /// Drafts of forms still on screen with the same prompt, or whose verdict is in flight
    /// (a lost one brings the card back as the user left it). A draft for a form the agent
    /// changed is dropped: its values answered other questions.
    func keptFormDrafts() -> [UUID: FormCardModel] {
        formDrafts.filter { id, draft in
            inFlight[id] != nil || sanitized[id]?.record.form == draft.prompt
        }
    }

    /// Changes what the user entered on a pending form card.
    public func updateForm(id: UUID, _ change: (FormCardModel) -> FormCardModel) {
        guard let form = formCard(for: id) else { return }
        formDrafts[id] = change(form)
    }

    /// Whether the agent offered "for this session" on this decision, and the user did not
    /// pick it on a supervisor's review card, which approves once only.
    public func offersSessionScope(_ id: UUID) -> Bool {
        guard selection.onceOnlyDecisionId != id || selection.decisionId != id else { return false }
        return sanitized[id]?.record.offersSessionScope == true
    }

    /// A plan or a form: decided on its own card only, never by a bare key.
    func requiresTheCard(_ id: UUID) -> Bool {
        guard let record = sanitized[id]?.record else { return false }
        return record.plan != nil || record.form != nil
    }

    /// The verdict is on its way: the card left the moment `decide` sent it.
    public func isResolving(_ id: UUID) -> Bool {
        inFlight[id] != nil
    }

    /// Moves the keyboard to a card: it becomes the selected decision and, unless the user
    /// is typing elsewhere (the composer or any field has the keyboard), asks the card once to
    /// take focus (`cardFocusRequest`): a form's first field. A card never takes the keyboard
    /// just because it became selected. The focus coordinator (spec §8a.4) builds on this.
    public func focusCard(id: UUID) {
        select(decision: id)
        guard !isTextInputFocused else { return }
        cardFocusRequest = id
    }

    /// The card took the keyboard it was asked to: the request is spent. True when `id` was
    /// the card asked.
    @discardableResult
    public func takeCardFocus(id: UUID) -> Bool {
        guard cardFocusRequest == id else { return false }
        cardFocusRequest = nil
        return !isTextInputFocused
    }

    // MARK: Plans

    /// The plan card is visible in the key window with the whole plan rendered: Approve may
    /// be offered. A plan the card cannot render in full must have its source opened instead.
    public func notePlanShown(id: UUID) {
        guard let plan = sanitized[id]?.record.plan, PlanCardModel.rendersInFull(plan) else { return }
        openedDetails.insert(id)
    }

    /// Approve (go on in the mode the session had), or Approve and accept edits.
    public func approvePlan(id: UUID, acceptingEdits: Bool) {
        decide(id: id, verdict: .allow, switchMode: acceptingEdits ? .acceptEdits : nil)
    }

    // MARK: Forms

    /// Sends the form as the user filled it in (`formDrafts`); nothing while it cannot be
    /// sent (`answers` is nil).
    public func submitForm(id: UUID) {
        guard let answers = formCard(for: id)?.answers else { return }
        decide(id: id, verdict: .allow, form: answers)
    }

    // MARK: Scope

    /// Allows this request and every like one for the rest of the session; nothing when
    /// the agent did not offer that.
    public func approveForSession(id: UUID) {
        guard offersSessionScope(id) else { return }
        decide(id: id, verdict: .allow, scope: .session)
    }

    // MARK: Keys

    /// `y`, `n` or `a` on the card the decision keys act on. A plan or a form is focused, never
    /// approved, by `a`; a form by `y` too (it needs its values). `y` approves a plan only in
    /// the Sessions area, on the card that shows it, once it was seen in full. `a` where the session scope is
    /// not offered does nothing: it never falls back to a plain allow. False when the key
    /// did nothing.
    public func performApproval(_ intent: ApprovalIntent) -> Bool {
        guard let card = decidableCard, card.question == nil else { return false }
        switch intent {
        case .deny:
            beginReply()
        case .allow where sanitized[card.id]?.record.form != nil, .allowForSession where requiresTheCard(card.id):
            focusCard(id: card.id)
        case .allow where requiresTheCard(card.id) && selection.area != .sessions:
            // A plan is approved by `y` only on its card in the session, where it is shown.
            return false
        case .allow:
            guard canApprove(id: card.id) else { return false }
            decide(id: card.id, verdict: .allow)
        case .allowForSession:
            guard offersSessionScope(card.id), canApprove(id: card.id) else { return false }
            approveForSession(id: card.id)
        }
        return true
    }
}
