import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// F5: what is sent to the agent once a decision is resolved. An allow needs a resolved,
/// record of this very request, shown in full, that the user or the phone allowed; everything
/// else sends less.
struct ApprovalAnswerTests {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static func record(
        _ status: DecisionStatus = .allowed, by: DecidedBy? = .user, reason: String? = nil, truncated: Bool = false,
        question: QuestionPrompt? = nil
    ) -> DecisionRecord {
        DecisionRecord(
            id: UUID(), sessionId: "s1", requestId: "f1", toolName: "Bash", headline: "h", detail: "d", status: status,
            decidedBy: by, reason: reason, createdAt: date, decidedAt: date, ruleReason: nil, detailTruncated: truncated,
            question: question)
    }

    static func request(
        _ kind: ApprovalRequest.Kind = BrokerFixtures.bash("make deploy"), offers: Bool = false, escalate: Bool = false,
        readable: Bool = true
    ) -> ApprovalRequest {
        ApprovalRequest(
            id: AgentRequestID(raw: "f1"), kind: kind, toolUseId: nil, cwd: nil, offersSessionScope: offers,
            alwaysEscalate: escalate, readable: readable, sessionRule: offers ? "Bash(make deploy)" : nil)
    }

    /// `record` as the engine would have stored it for `request` when no rule covered it:
    /// with the tool name and detail the user was shown, and, where the session is the
    /// request's to offer, the offer and its note.
    static func bound(_ record: DecisionRecord, to request: ApprovalRequest) -> DecisionRecord {
        let shown = ApprovalBroker.shown(request)
        return DecisionRecord(
            id: record.id, sessionId: record.sessionId, requestId: record.requestId, toolName: shown.toolName,
            headline: record.headline, detail: shown.detail, status: record.status, decidedBy: record.decidedBy,
            reason: record.reason, createdAt: record.createdAt, decidedAt: record.decidedAt, ruleReason: nil,
            detailTruncated: record.detailTruncated, question: record.question,
            offersSessionScope: ApprovalBroker.sessionNote(request) != nil,
            notes: shown.notes + [ApprovalBroker.sessionNote(request)].compactMap { $0 })
    }

    /// The broker's answer; unless `asStored`, the record is first bound to `request`.
    static func answer(
        _ record: DecisionRecord, request: ApprovalRequest = request(), scope: DecisionScope? = nil,
        form: [String: JSONValue]? = nil, switchMode: PermissionMode? = nil, asStored: Bool = false
    ) -> ApprovalAnswer? {
        ApprovalBroker.answer(
            for: asStored ? record : bound(record, to: request), request: request, scope: scope, form: form,
            switchMode: switchMode)
    }

    static let question = request(.question(BrokerFixtures.colourPrompt, raw: BrokerFixtures.colourInput))
    static let plan = request(.plan(text: "p", raw: .null))
    static let form = request(.elicitation(server: "zoo", message: "Who?", form: FormSchemaTests.prompt, url: nil))
    static let everyKind = [request(), question, plan, form]

    // MARK: Nothing unresolved is answered

    @Test func aPendingOrExpiredDecisionAnswersNothing() {
        for request in Self.everyKind {
            for status in [DecisionStatus.pending, .expired] {
                #expect(Self.answer(Self.record(status), request: request, scope: .session, form: ["name": .string("a")]) == nil)
                #expect(Self.answer(Self.record(status, by: nil), request: request) == nil)
            }
        }
    }

    @Test func anAllowNobodyGaveAnswersNothing() {
        for request in Self.everyKind {
            #expect(Self.answer(Self.record(.allowed, by: nil), request: request, form: ["name": .string("a")]) == nil)
        }
    }

    @Test func anAllowOfWhatCouldNotBeShownAnswersNothing() {
        let answered = Self.record(question: BrokerFixtures.colourPrompt.answered([QuestionAnswer(selected: [0])]))
        for by in [DecidedBy.user, .phone] {
            for request in Self.everyKind {
                let unreadable = Self.request(request.kind, offers: true, readable: false)
                #expect(Self.answer(Self.record(by: by), request: unreadable, form: ["name": .string("a")]) == nil)
            }
            #expect(Self.answer(answered, request: Self.request(Self.question.kind, readable: false)) == nil)
        }
    }

    /// `answer` holds an allow to what `dispose` declared deny-only, judged from the live
    /// request: the record's own `detailTruncated` is not what decides.
    @Test func denyOnlyIsJudgedFromTheLiveRequest() {
        let hidden = Self.request(.tool(name: "Read\u{200B}", input: .object(["file_path": .string("/p/a.swift")])))
        #expect(Self.answer(Self.record(), request: hidden) == nil)
        #expect(Self.answer(Self.record(), request: Self.request(.tool(name: "", input: .null))) == nil)

        let long = Self.request(BrokerFixtures.bash("echo " + String(repeating: "a", count: Headline.maxDetailBytes)))
        #expect(Self.record().detailTruncated == false)
        #expect(Self.answer(Self.record(), request: long) == nil)
        #expect(Self.answer(Self.record(by: .phone), request: long) == nil)
        #expect(Self.answer(Self.record(), request: Self.request(.plan(text: String(repeating: "p", count: 20_000), raw: .null))) == nil)
        // A record that says "truncated" of a request that is not: the flag alone refuses nothing.
        #expect(Self.answer(Self.record(truncated: true)) == BrokerFixtures.once)

        let odd = FormPrompt(message: "m", fields: [FormField(key: "a", label: "a", kind: .unknown, required: false)], url: nil)
        #expect(Self.answer(Self.record(), request: Self.request(.elicitation(server: "z", message: "m", form: odd, url: nil)), form: [:]) == nil)
        // A form that is not the form of its own request.
        let form = FormSchemaTests.prompt
        let values: [String: JSONValue] = ["name": .string("a")]
        #expect(Self.answer(Self.record(), request: Self.request(.elicitation(server: "z", message: "Other", form: form, url: nil)), form: values) == nil)
        #expect(Self.answer(
            Self.record(), request: Self.request(.elicitation(server: "z", message: "Who?", form: form, url: "https://example.com")),
            form: values) == nil)
    }

    /// The record must be of the request it answers: the tool name and detail the user read.
    @Test func aRecordOfAnotherRequestAnswersNothing() {
        let deploy = Self.request()
        #expect(ApprovalBroker.shown(deploy) == ApprovalBroker.Shown(
            toolName: "Bash", detail: "make deploy", detailTruncated: false, denyOnly: false))
        let stored = Self.bound(Self.record(), to: deploy)
        #expect(Self.answer(stored, request: deploy, asStored: true) == BrokerFixtures.once)
        // The same id, another command; the same command under another tool.
        #expect(Self.answer(stored, request: Self.request(BrokerFixtures.bash("rm -rf /")), asStored: true) == nil)
        #expect(Self.answer(stored, request: Self.request(.tool(name: "shell", input: .object(["command": .string("make deploy")]))), asStored: true) == nil)
        // A record made by hand, of no request at all.
        #expect(Self.answer(Self.record(), request: deploy, asStored: true) == nil)
        for request in [Self.plan, Self.question, Self.form] {
            #expect(Self.answer(stored, request: request, form: ["name": .string("a")], asStored: true) == nil)
        }
        #expect(Self.answer(Self.bound(Self.record(), to: Self.plan), request: Self.request(.plan(text: "q", raw: .null)), asStored: true) == nil)
        // A deny needs no such match: it is always possible.
        #expect(Self.answer(Self.record(.denied), request: deploy, asStored: true) == .deny(message: nil))
    }

    // MARK: Tools

    @Test func anAllowIsOnceForTheUserAndThePhone() {
        for by in [DecidedBy.user, .phone] {
            #expect(Self.answer(Self.record(by: by)) == BrokerFixtures.once)
        }
    }

    /// A rule's allow is the answer `dispose` gave and is sent as that. A record that claims
    /// a rule allowed it gets nothing here, whatever the request.
    @Test func aRuleNeverAllowsThroughARecord() {
        for rule in ["read-only-tool", "bypass-mode", ""] {
            for request in Self.everyKind + [Self.request(offers: true), Self.request(escalate: true)] {
                #expect(Self.answer(Self.record(by: .rule(rule)), request: request, scope: .session, form: ["name": .string("a")]) == nil)
            }
        }
    }

    /// A request for more permissions is the user's at the laptop alone.
    @Test func aRequestForMorePermissionsIsAllowedOnlyByTheUser() {
        let more = Self.request(.tool(name: "permissions", input: .object([:])), offers: true, escalate: true)
        #expect(Self.answer(Self.record(by: .user), request: more, scope: .session) == BrokerFixtures.once)
        #expect(Self.answer(Self.record(by: .phone), request: more) == nil)
        #expect(Self.answer(Self.record(by: .rule("r")), request: more) == nil)
        #expect(Self.answer(Self.record(by: nil), request: more) == nil)
        #expect(Self.answer(Self.record(.denied, by: .phone), request: more) == .deny(message: nil))
    }

    @Test func sessionScopeIsOnlyUsedWhenOffered() {
        let allowed = Self.record()
        #expect(Self.answer(allowed, request: Self.request(offers: false), scope: .session) == BrokerFixtures.once)
        #expect(Self.answer(allowed, request: Self.request(offers: true), scope: .session) == .allow(scope: .session, switchMode: nil))
        #expect(Self.answer(allowed, request: Self.request(offers: true), scope: .once) == BrokerFixtures.once)
        #expect(Self.answer(allowed, request: Self.request(offers: true), scope: nil) == BrokerFixtures.once)
    }

    @Test func sessionScopeIsTheUsersAtTheLaptopOnly() {
        let offering = Self.request(offers: true)
        #expect(Self.answer(Self.record(by: .phone), request: offering, scope: .session) == BrokerFixtures.once)
        // A request for more permissions is granted once, whatever it offers.
        #expect(Self.answer(Self.record(), request: Self.request(offers: true, escalate: true), scope: .session) == BrokerFixtures.once)
    }

    @Test func aToolAllowNeverSwitchesTheModeOrCarriesAForm() {
        for mode in PermissionMode.allCases {
            #expect(Self.answer(Self.record(), switchMode: mode) == BrokerFixtures.once)
        }
        #expect(Self.answer(Self.record(), form: ["a": .bool(true)]) == BrokerFixtures.once)
    }

    @Test func aDenyCarriesTheUsersNote() {
        #expect(Self.answer(Self.record(.denied, reason: "not now")) == .deny(message: "not now"))
        #expect(Self.answer(Self.record(.denied), scope: .session, switchMode: .bypass) == .deny(message: nil))
        #expect(Self.answer(Self.record(.denied, by: nil)) == .deny(message: nil))
        // A deny is always possible: for what could not be shown too.
        #expect(Self.answer(Self.record(.denied), request: Self.request(readable: false)) == .deny(message: nil))
        #expect(Self.answer(Self.record(.denied, reason: "no"), request: Self.plan) == .deny(message: "no"))
    }

    // MARK: Questions

    @Test func approvingAQuestionAnswersNothing() {
        let allowedQuestionWithoutAnswers = Self.record(question: BrokerFixtures.colourPrompt)
        #expect(ApprovalBroker.answer(for: allowedQuestionWithoutAnswers, request: Self.question, scope: nil, form: nil, switchMode: nil) == nil)
        #expect(Self.answer(Self.record(), request: Self.question, scope: .session, switchMode: .acceptEdits) == nil)
        #expect(Self.answer(Self.record(by: .rule("r")), request: Self.question) == nil)
    }

    @Test func anAnsweredQuestionSendsItsAnswers() {
        let answered = Self.record(question: BrokerFixtures.colourPrompt.answered([QuestionAnswer(selected: [1], other: nil)]))
        #expect(Self.answer(answered, request: Self.question) == .answers([QuestionAnswer(selected: [1])]))
    }

    @Test func answersMustFitTheQuestionTheAgentAsked() {
        // An option that does not exist, and two answers to one question.
        let wrong = Self.record(question: BrokerFixtures.colourPrompt.answered([QuestionAnswer(selected: [7])]))
        #expect(Self.answer(wrong, request: Self.question) == nil)
        let two = Self.record(question: BrokerFixtures.colourPrompt.answered([QuestionAnswer(selected: [0]), QuestionAnswer(selected: [1])]))
        #expect(Self.answer(two, request: Self.question) == nil)
        // The record's own question does not count: only the live request's does.
        let other = QuestionPrompt(items: [QuestionItem(question: "Sure?", header: "", options: [], multiSelect: false)])
        let typed = Self.record(question: other.answered([QuestionAnswer(selected: [], other: "yes")]))
        #expect(Self.answer(typed, request: Self.request(.question(other, raw: .null))) == .answers([QuestionAnswer(selected: [], other: "yes")]))
        #expect(Self.answer(typed, request: Self.question) == .answers([QuestionAnswer(selected: [], other: "yes")]))
        let picked = Self.record(question: BrokerFixtures.colourPrompt.answered([QuestionAnswer(selected: [1])]))
        #expect(Self.answer(picked, request: Self.request(.question(other, raw: .null))) == nil)
        // A question the app could not read has nothing to answer.
        #expect(Self.answer(picked, request: Self.request(.question(nil, raw: BrokerFixtures.colourInput))) == nil)
    }

    @Test func aDeniedQuestionIsSkipped() {
        #expect(Self.answer(Self.record(.denied, reason: QuestionLimits.skippedReason), request: Self.question) == .skipQuestion)
        #expect(Self.answer(Self.record(.denied, reason: "no"), request: Self.request(.question(nil, raw: .null), readable: false)) == .skipQuestion)
    }

    // MARK: Plans

    @Test func approvingAPlanMaySwitchToAModeThatAsksMore() {
        #expect(Self.answer(Self.record(), request: Self.plan) == BrokerFixtures.once)
        #expect(Self.answer(Self.record(), request: Self.plan, switchMode: .acceptEdits) == .allow(scope: .once, switchMode: .acceptEdits))
        #expect(Self.answer(Self.record(), request: Self.plan, switchMode: .rules) == .allow(scope: .once, switchMode: .rules))
        // Never into bypass (that needs a presence proof and a restart), nor back into plan:
        // the plan is approved as the user said, and the mode stays.
        #expect(Self.answer(Self.record(), request: Self.plan, switchMode: .bypass) == BrokerFixtures.once)
        #expect(Self.answer(Self.record(), request: Self.plan, switchMode: .plan) == BrokerFixtures.once)
    }

    @Test func aPlanIsApprovedOnceAndOnlyByTheUserAtTheLaptop() {
        let offering = Self.request(Self.plan.kind, offers: true)
        #expect(Self.answer(Self.record(), request: offering, scope: .session, switchMode: .acceptEdits)
            == .allow(scope: .once, switchMode: .acceptEdits))
        #expect(Self.answer(Self.record(by: .phone), request: Self.plan) == nil)
        #expect(Self.answer(Self.record(by: .rule("r")), request: Self.plan) == nil)
    }

    // MARK: Forms

    @Test func anAcceptedFormSendsValuesThatFit() {
        let values: [String: JSONValue] = ["name": .string("Ann"), "ok": .bool(true)]
        #expect(Self.answer(Self.record(), request: Self.form, form: values) == .form(accepted: true, values: values))
        #expect(Self.answer(Self.record(), request: Self.form, scope: .session, form: values, switchMode: .bypass)
            == .form(accepted: true, values: values))
    }

    @Test func aFormThatDoesNotFitOrNobodyFilledInAnswersNothing() {
        #expect(Self.answer(Self.record(), request: Self.form, form: nil) == nil)
        // All fields optional, and the client sent no form at all.
        let optional = FormPrompt(message: "m", fields: [FormField(key: "a", label: "a", kind: .text, required: false)], url: nil)
        let asked = Self.request(.elicitation(server: "zoo", message: "m", form: optional, url: nil))
        #expect(Self.answer(Self.record(), request: asked, form: nil) == nil)
        #expect(Self.answer(Self.record(), request: asked, form: [:]) == .form(accepted: true, values: [:]))
        // A message cut in the form: never accepted.
        let long = String(repeating: "m", count: FormSchema.maxMessage + 1)
        let cut = Self.request(.elicitation(
            server: "zoo", message: long, form: FormSchema.prompt(message: long, schema: nil, url: nil), url: nil))
        #expect(Self.answer(Self.record(), request: cut, form: [:]) == nil)
        // Cut by bytes, under the character limit.
        for wide in FormSchemaTests.wideMessages {
            let request = Self.request(.elicitation(
                server: "zoo", message: wide, form: FormSchema.prompt(message: wide, schema: nil, url: nil), url: nil))
            #expect(Self.answer(Self.record(), request: request, form: [:]) == nil)
            #expect(Self.answer(Self.record(.denied), request: request) == .form(accepted: false, values: [:]))
        }
        #expect(Self.answer(Self.record(), request: Self.form, form: ["name": .number(1)]) == nil)
        #expect(Self.answer(Self.record(), request: Self.form, form: ["name": .string("a"), "x": .null]) == nil)
        #expect(Self.answer(Self.record(by: .phone), request: Self.form, form: ["name": .string("a")]) == nil)
        #expect(Self.answer(Self.record(by: .rule("r")), request: Self.form, form: ["name": .string("a")]) == nil)
        let odd = FormPrompt(message: "m", fields: [FormField(key: "a", label: "a", kind: .unknown, required: false)], url: nil)
        #expect(Self.answer(Self.record(), request: Self.request(.elicitation(server: "z", message: "m", form: odd, url: nil)), form: [:]) == nil)
        let shapeless = Self.request(.elicitation(server: "zoo", message: "m", form: nil, url: nil))
        #expect(Self.answer(Self.record(), request: shapeless, form: [:]) == nil)
    }

    @Test func aDeniedFormIsDeclined() {
        let declined = ApprovalAnswer.form(accepted: false, values: [:])
        #expect(Self.answer(Self.record(.denied, reason: "no"), request: Self.form, form: ["name": .string("a")]) == declined)
        #expect(Self.answer(Self.record(.denied, by: .rule(ApprovalBroker.unsupportedFormRule)),
                            request: Self.request(.elicitation(server: "zoo", message: "m", form: nil, url: nil))) == declined)
    }

    @Test func aPageOnlyFormIsAcceptedEmpty() {
        let page = Self.request(.elicitation(
            server: "zoo", message: "Sign in", form: FormPrompt(message: "Sign in", fields: [], url: "https://example.com"),
            url: "https://example.com"))
        #expect(Self.answer(Self.record(), request: page) == .form(accepted: true, values: [:]))
    }
}
