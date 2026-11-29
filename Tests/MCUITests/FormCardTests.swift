import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// U4: an MCP server's elicitation as a form card: filled in, validated, sent with
/// `decide(.allow, form:)`, or declined.
@MainActor
struct FormCardTests {
    let sent = SentMessages()

    func view(_ model: AppModel) -> FormCard {
        let card = model.sessionDecisions(for: ApprovalCardFixtures.session)[0]
        return FormCard(model: model, card: card, form: model.formCard(for: card.id)!)
    }

    // MARK: The model

    @Test func theFormIsSanitizedAndKeepsTheServersKeys() {
        let prompt = FormPrompt(
            message: "Fill in\u{202E} this", fields: [
                FormField(key: "na\u{200B}me", label: "Name\u{0007}", kind: .text, required: true),
                FormField(key: "pick", label: "Pick", kind: .choice(["a\u{202E}b"]), required: false),
            ], url: "  ")
        let form = FormCardModel(prompt)
        #expect(!form.message.contains("\u{202E}"))
        #expect(form.fields[0].key == "na\u{200B}me")
        #expect(form.fields[0].label == "Name")
        guard case .choice(let choices) = form.fields[1].kind else {
            Issue.record("not a choice")
            return
        }
        #expect(choices[0].value == "a\u{202E}b")
        #expect(!choices[0].label.contains("\u{202E}"))
        #expect(form.url == nil)
        #expect(form.isComplete)
        let rich = FormCardModel(ApprovalCardFixtures.richPrompt)
        #expect(rich.url == "https://example.com/authorize?client=octopod")
        // A field with no label is named by its key.
        #expect(rich.fields[2].label == "notes")
    }

    @Test func aRequiredFieldMustBeFilledIn() {
        let form = FormCardModel(ApprovalCardFixtures.prompt)
        #expect(form.answers == nil)
        #expect(!form.canSubmit)
        #expect(form.setting("name", text: "   ").answers == nil)
        let filled = form.setting("name", text: "x")
        #expect(filled.answers == ["name": .string("x"), "ok": .bool(false)])
        #expect(filled.setting("ok", flag: true).answers == ["name": .string("x"), "ok": .bool(true)])
        // The model is a value: the original is untouched.
        #expect(form.text("name").isEmpty)
    }

    @Test func numbersChoicesAndOptionalFields() {
        let form = FormCardModel(ApprovalCardFixtures.richPrompt)
        #expect(form.answers == nil)
        let picked = form.setting("region", choice: 1)
        #expect(picked.answers == ["region": .string("us-east-1")])
        #expect(picked.choice("region") == 1)
        #expect(picked.setting("replicas", text: " 3 ").answers == ["region": .string("us-east-1"), "replicas": .number(3)])
        #expect(picked.setting("replicas", text: "three").answers == nil)
        #expect(picked.setting("replicas", text: "inf").answers == nil)
        #expect(picked.setting("notes", text: "ship it").answers?["notes"] == .string("ship it"))
        #expect(picked.setting("region", choice: nil).choice("region") == nil)
        // What does not fit a field is ignored.
        #expect(picked.setting("region", choice: 9) == picked)
        #expect(picked.setting("region", text: "eu") == picked)
        #expect(picked.setting("region", flag: true) == picked)
        #expect(picked.setting("nope", text: "x") == picked)
        #expect(picked.setting("replicas", choice: 0) == picked)
        #expect(picked.flag("region") == false)
        #expect(picked.setting("notes", text: String(repeating: "a", count: 5_000)).text("notes").count
            == FormCardModel.Limits.value)
    }

    @Test func aFormThatCannotBeShownInFullCannotBeSubmitted() {
        let many = FormPrompt(
            message: "", fields: (0...FormCardModel.Limits.fields).map {
                FormField(key: "f\($0)", label: "F", kind: .boolean, required: false)
            }, url: nil)
        let twice = FormPrompt(message: "", fields: [
            FormField(key: "a", label: "A", kind: .boolean, required: false),
            FormField(key: "a", label: "A", kind: .boolean, required: false),
        ], url: nil)
        let empty = FormPrompt(message: "", fields: [FormField(key: "c", label: "C", kind: .choice([]), required: false)], url: nil)
        let long = FormPrompt(message: "", fields: [FormField(
            key: "c", label: "C", kind: .choice((0...FormCardModel.Limits.choices).map(String.init)), required: false)], url: nil)
        let noKey = FormPrompt(message: "", fields: [FormField(key: "", label: "A", kind: .boolean, required: false)], url: nil)
        let longKey = FormPrompt(message: "", fields: [FormField(
            key: String(repeating: "k", count: FormCardModel.Limits.key + 1), label: "A", kind: .boolean, required: false)], url: nil)
        let longValue = FormPrompt(message: "", fields: [FormField(
            key: "c", label: "C", kind: .choice([String(repeating: "v", count: FormCardModel.Limits.choiceValue + 1)]),
            required: false)], url: nil)
        for prompt in [many, twice, empty, long, noKey, longKey, longValue] {
            let form = FormCardModel(prompt)
            #expect(!form.isComplete)
            #expect(form.answers == nil)
            #expect(!FormCardModel.validates([:], against: prompt))
        }
        #expect(FormCardModel(many).fields.count == FormCardModel.Limits.fields)
    }

    @Test func aRequiredFieldOfAnUnknownKindMakesTheFormDeclineOnly() {
        let prompt = FormPrompt(message: "Sign", fields: [
            FormField(key: "name", label: "Name", kind: .text, required: true),
            FormField(key: "sig", label: "Signature", kind: .unknown, required: true),
        ], url: nil)
        #expect(!prompt.canBeAccepted)
        let form = FormCardModel(prompt).setting("name", text: "x").setting("sig", text: "y")
        #expect(form.isComplete)
        #expect(!form.canBeAccepted)
        #expect(form.fields[1].kind == .unsupported)
        #expect(form.answers == nil)
        #expect(!FormCardModel.validates(["name": .string("x")], against: prompt))
        #expect(FormCard.declineOnlyReason(form, hostTruncated: false) == FormCard.unsupportedReason)
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1, prompt)], sent: sent)
        #expect(!model.canApprove(id: Fixtures.id(1)))
        model.decide(id: Fixtures.id(1), verdict: .allow, form: ["name": .string("x")])
        #expect(sent.all.isEmpty)
        view(model).decline()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: nil)])
    }

    @Test func anOptionalFieldOfAnUnknownKindIsLeftOut() {
        let prompt = FormPrompt(message: "", fields: [
            FormField(key: "name", label: "Name", kind: .text, required: true),
            FormField(key: "extra", label: "Extra", kind: .unknown, required: false),
        ], url: nil)
        let form = FormCardModel(prompt)
        #expect(form.canBeAccepted)
        #expect(form.setting("name", text: "x").answers == ["name": .string("x")])
        #expect(!FormCardModel.validates(["name": .string("x"), "extra": .string("y")], against: prompt))
        #expect(FormCardModel.validates(["name": .string("x")], against: prompt))
        #expect(FormCard.declineOnlyReason(form, hostTruncated: false) == nil)
        #expect(FormCard.declineOnlyReason(form, hostTruncated: true) == FormCard.cutReason)
    }

    @Test func validationChecksEveryKeyAndKind() {
        let prompt = ApprovalCardFixtures.richPrompt
        #expect(FormCardModel.validates(["region": .string("eu-west-1")], against: prompt))
        #expect(!FormCardModel.validates([:], against: prompt))
        #expect(!FormCardModel.validates(["region": .string("ap-south-1")], against: prompt))
        #expect(!FormCardModel.validates(["region": .string("eu-west-1"), "extra": .bool(true)], against: prompt))
        #expect(!FormCardModel.validates(["region": .string("eu-west-1"), "replicas": .string("3")], against: prompt))
        #expect(!FormCardModel.validates(["region": .string("eu-west-1"), "replicas": .number(.nan)], against: prompt))
        #expect(FormCardModel.validates(["region": .string("eu-west-1"), "replicas": .number(2)], against: prompt))
        #expect(!FormCardModel.validates(
            ["region": .string("eu-west-1"), "notes": .string(String(repeating: "a", count: 5_000))], against: prompt))
        #expect(FormCardModel.validates(["name": .string("x"), "ok": .bool(true)], against: ApprovalCardFixtures.prompt))
    }

    @Test func theFirstTypedFieldTakesTheKeyboard() {
        #expect(FormCardModel(ApprovalCardFixtures.prompt).firstTypedKey == "name")
        #expect(FormCardModel(ApprovalCardFixtures.richPrompt).firstTypedKey == "replicas")
        let flags = FormPrompt(message: "", fields: [FormField(key: "b", label: "B", kind: .boolean, required: false)], url: nil)
        #expect(FormCardModel(flags).firstTypedKey == nil)
    }

    // MARK: Sending

    @Test func submitRefusesAnEmptyRequiredFieldThenSendsTheValues() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1)], sent: sent)
        model.submitForm(id: Fixtures.id(1))
        #expect(sent.all.isEmpty)
        model.updateForm(id: Fixtures.id(1)) { $0.setting("name", text: "x").setting("ok", flag: true) }
        model.submitForm(id: Fixtures.id(1))
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil, form: ["name": .string("x"), "ok": .bool(true)])])
        #expect(model.isResolving(Fixtures.id(1)))
    }

    @Test func anAllowOnAFormAlwaysCarriesValuesThatFitIt() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1), ApprovalCardFixtures.scoped(2)], sent: sent)
        model.decide(id: Fixtures.id(1), verdict: .allow)
        model.decide(id: Fixtures.id(1), verdict: .allow, form: ["name": .bool(true)])
        model.decide(id: Fixtures.id(1), verdict: .allow, form: ["other": .string("x"), "name": .string("x")])
        model.decide(id: Fixtures.id(2), verdict: .allow, form: [:])
        #expect(sent.all.isEmpty)
    }

    @Test func declineSendsADenyWithoutValues() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1)], sent: sent)
        model.decide(id: Fixtures.id(1), verdict: .deny, form: ["name": .string("x")])
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: nil)])
    }

    @Test func aFormTheHostCutCanOnlyBeDeclined() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1, hostCut: true)], sent: sent)
        #expect(!model.canApprove(id: Fixtures.id(1)))
        model.updateForm(id: Fixtures.id(1)) { $0.setting("name", text: "x") }
        model.submitForm(id: Fixtures.id(1))
        #expect(sent.all.isEmpty)
    }

    // MARK: The view

    @Test func theViewsFieldsWriteTheModelsDraftAndSubmitIt() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1, ApprovalCardFixtures.richPrompt)], sent: sent)
        let card = view(model)
        card.text("replicas").wrappedValue = "2"
        card.flag("region").wrappedValue = true
        card.choice("region").wrappedValue = 1
        #expect(card.text("replicas").wrappedValue == "2")
        #expect(!card.flag("region").wrappedValue)
        #expect(card.choice("region").wrappedValue == 1)
        // The draft lives in the model: a new card for the same decision shows it.
        #expect(view(model).text("replicas").wrappedValue == "2")
        card.submit()
        #expect(sent.all == [.decide(
            id: Fixtures.id(1), verdict: .allow, message: nil,
            form: ["region": .string("us-east-1"), "replicas": .number(2)])])
        // Kept while the verdict is on its way (a lost one brings the card back as it was).
        #expect(model.formDrafts[Fixtures.id(1)] != nil)
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(ApprovalCardFixtures.form(1, ApprovalCardFixtures.richPrompt), .allowed))))
        #expect(model.formDrafts.isEmpty)
    }

    @Test func aDraftIsForgottenWhenItsFormLeavesAndUnknownIdsAreIgnored() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1), ApprovalCardFixtures.scoped(2)], sent: sent)
        model.updateForm(id: Fixtures.id(1)) { $0.setting("name", text: "x") }
        model.updateForm(id: Fixtures.id(2)) { $0.setting("name", text: "x") }
        #expect(model.formDrafts.keys.sorted() == [Fixtures.id(1)])
        let view = view(model)
        #expect(view.text("name").wrappedValue == "x")
        view.decline()
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(ApprovalCardFixtures.form(1), .denied))))
        #expect(model.formDrafts.isEmpty)
        #expect(view.text("name").wrappedValue == "")
        #expect(!view.flag("ok").wrappedValue)
        #expect(view.choice("ok").wrappedValue == nil)
    }

    @Test func theCardTakesTheKeyboardOnlyWhenAskedOnce() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1)], sent: sent)
        let card = view(model)
        card.takeFocusIfAsked()
        #expect(model.cardFocusRequest == nil)
        model.focusCard(id: Fixtures.id(1))
        #expect(model.cardFocusRequest == Fixtures.id(1))
        #expect(!model.takeCardFocus(id: Fixtures.id(9)))
        card.takeFocusIfAsked()
        #expect(model.cardFocusRequest == nil)
        card.reportFocus()
        #expect(!model.editingFields.contains(.formField))
        model.setEditing(.formField, true)
        card.endEditing()
        #expect(!model.editingFields.contains(.formField))
        #expect(FormCard.submitKey(nil) == nil)
        #expect(FormCard.submitKey("name") == "↩")
    }

    @Test func aFormNeverTakesTheKeyboardWhileTheUserTypesInTheComposer() {
        let model = ApprovalCardFixtures.model(
            [ApprovalCardFixtures.scoped(1), ApprovalCardFixtures.form(2)], sent: sent)
        model.select(decision: Fixtures.id(1))
        #expect(model.focusComposer())
        // The scoped card is decided elsewhere: the selection clamps onto the form.
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(ApprovalCardFixtures.scoped(1), .allowed))))
        #expect(model.selection.decisionId == Fixtures.id(2))
        #expect(model.cardFocusRequest == nil)
        // Even asked by a key, the card waits while the composer has the keyboard.
        model.focusCard(id: Fixtures.id(2))
        #expect(model.cardFocusRequest == nil)
        let card = FormCard(model: model, card: model.pendingCards[0], form: model.formCard(for: Fixtures.id(2))!)
        card.takeFocusIfAsked()
        #expect(model.isComposerFocused)
        // A request made before the user started typing is dropped once they do.
        model.isComposerFocused = false
        model.focusCard(id: Fixtures.id(2))
        model.focusComposer()
        #expect(!model.takeCardFocus(id: Fixtures.id(2)))
        #expect(model.cardFocusRequest == nil)
        #expect(sent.all.isEmpty)
    }

    @Test func labelsKeepEmojiAndCombiningMarksButLoseControls() {
        let prompt = FormPrompt(message: "Pick \u{1B}[31mred\u{1B}[0m", fields: [FormField(
            key: "café", label: "Cafe\u{0301} ☕️\u{202E}", kind: .choice(["🚀 ship", "e\u{0301}"]), required: true)], url: nil)
        let form = FormCardModel(prompt)
        #expect(!form.message.contains("\u{1B}"))
        #expect(form.fields[0].label.contains("☕"))
        #expect(form.fields[0].label.hasPrefix("Caf"))
        #expect(!form.fields[0].label.contains("\u{202E}"))
        #expect(form.setting("café", choice: 0).answers == ["café": .string("🚀 ship")])
    }

    @Test func aDraftIsDroppedWhenTheAgentChangesTheForm() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1)], sent: sent)
        model.updateForm(id: Fixtures.id(1)) { $0.setting("name", text: "x").setting("ok", flag: true) }
        let changed = FormPrompt(message: "Now something else", fields: [
            FormField(key: "name", label: "Team name", kind: .text, required: true),
        ], url: nil)
        model.apply(.event(seq: 2, .decisionCreated(ApprovalCardFixtures.form(1, changed))))
        #expect(model.formDrafts.isEmpty)
        #expect(model.formCard(for: Fixtures.id(1))?.text("name") == "")
        model.submitForm(id: Fixtures.id(1))
        #expect(sent.all.isEmpty)
    }

    @Test func textTheCardWouldCutMakesTheFormDeclineOnly() {
        let field = FormField(key: "a", label: "A", kind: .boolean, required: false)
        let prompts = [
            FormPrompt(message: String(repeating: "m", count: FormCardModel.Limits.message + 1), fields: [field], url: nil),
            FormPrompt(message: "", fields: [field], url: "https://example.com/" + String(repeating: "u", count: FormCardModel.Limits.url)),
            FormPrompt(message: "", fields: [FormField(
                key: "a", label: String(repeating: "l", count: FormCardModel.Limits.label + 1), kind: .boolean, required: false)],
                url: nil),
            FormPrompt(message: "", fields: [FormField(
                key: "c", label: "C", kind: .choice([String(repeating: "c", count: FormCardModel.Limits.label + 1)]),
                required: false)], url: nil),
        ]
        for prompt in prompts {
            #expect(!FormCardModel(prompt).isComplete)
            #expect(FormCardModel(prompt).answers == nil)
            #expect(!FormCardModel.validates(["a": .bool(true)], against: prompt))
        }
        let edge = FormPrompt(
            message: String(repeating: "m", count: FormCardModel.Limits.message), fields: [field],
            url: String(repeating: "u", count: FormCardModel.Limits.url))
        #expect(FormCardModel(edge).isComplete)
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1, prompts[0])], sent: sent)
        #expect(!model.canApprove(id: Fixtures.id(1)))
    }

    @Test func fitsTrustsTheSanitizerNotTheCount() {
        func prompt(label: String = "L", choice: String = "c", message: String = "") -> FormPrompt {
            FormPrompt(message: message, fields: [FormField(key: "k", label: label, kind: .choice([choice]), required: true)],
                       url: nil)
        }
        let limit = FormCardModel.Limits.label
        // 120 Thai characters of two scalars each: 120 Characters, but past the byte cap.
        let thai = String(repeating: "กิ", count: limit)
        #expect(thai.count == limit)
        let flags = String(repeating: "🇸🇰", count: 100) + "x"
        let zwnj = "Name" + String(repeating: "\u{200C}", count: 1_000)
        for bad in [prompt(label: thai), prompt(label: flags), prompt(label: zwnj), prompt(choice: thai), prompt(choice: zwnj),
                    prompt(message: "Hi" + String(repeating: "\u{200C}", count: 4_000)),
                    prompt(label: String(repeating: "a", count: limit + 1)),
                    prompt(choice: String(repeating: "a", count: limit + 1))] {
            #expect(!FormCardModel(bad).isComplete)
        }
        let edge = prompt(label: String(repeating: "a", count: limit), choice: String(repeating: "b", count: limit),
                          message: String(repeating: "m", count: FormCardModel.Limits.message))
        #expect(FormCardModel(edge).isComplete)
        #expect(CardText.plainFits("ok", maxLength: 2))
        #expect(!CardText.plainFits("ok!", maxLength: 2))
        #expect(CardText.plainResult(zwnj, maxLength: 120).text.hasSuffix("…"))
        // A bounded read that cut only hidden scalars still reads as cut, within the limits.
        let padded = String(repeating: "a", count: 120) + String(repeating: "\u{200C}", count: 600)
        let cut = CardText.plainResult(padded, maxLength: 120)
        #expect(cut.truncated)
        #expect(cut.text == String(repeating: "a", count: 119) + "…")
        #expect(CardText.reveal(padded, maxLength: 120).truncated)
    }

    @Test func numbersArePlainDecimalsOnly() {
        #expect(FormCardModel.number("-12") == -12)
        #expect(FormCardModel.number("3.5") == 3.5)
        #expect(FormCardModel.number("9007199254740992") == 9_007_199_254_740_992)
        #expect(FormCardModel.number("9007199254740992.0") == 9_007_199_254_740_992)
        #expect(FormCardModel.number("2.50") == 2.5)
        // Leading zeros are digits like any other: the value, not the length, is checked.
        #expect(FormCardModel.number(String(repeating: "0", count: 40) + "7") == 7)
        for text in ["0x10", "1e3", "inf", "nan", "+1", "1.", ".5", "1 2", "", "-", "١٢", String(repeating: "9", count: 65),
                     "9007199254740993", "-9999999999999999", "9007199254740993.0", "9007199254740993.00"] {
            #expect(FormCardModel.number(text) == nil)
        }
    }

    @Test func choicesThatCleanUpAlikeAreToldApart() {
        let prompt = FormPrompt(message: "", fields: [FormField(
            key: "b", label: "Branch", kind: .choice(["main", "ma\u{200B}in", "dev"]), required: true)], url: nil)
        guard case .choice(let choices) = FormCardModel(prompt).fields[0].kind else {
            Issue.record("not a choice")
            return
        }
        #expect(choices.map(\.label) == ["main · 1", "main · 2", "dev"])
        // A real label that reads like a generated one is never repeated.
        let tricky = FormPrompt(message: "", fields: [FormField(
            key: "b", label: "B", kind: .choice(["main", "main · 1", "ma\u{200B}in"]), required: true)], url: nil)
        guard case .choice(let labelled) = FormCardModel(tricky).fields[0].kind else { return }
        #expect(labelled.map(\.label) == ["main · 2", "main · 1", "main · 3"])
        #expect(Set(labelled.map(\.label)).count == 3)
        #expect(choices.map(\.value) == ["main", "ma\u{200B}in", "dev"])
    }

    @Test func labels() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1)], sent: sent)
        let card = model.sessionDecisions(for: ApprovalCardFixtures.session)[0]
        #expect(FormCard.accessibilityLabel(for: card) == "Asks for details: GitHub asks for details")
        #expect(FormCard.waitingText(since: Fixtures.ago(30), now: Fixtures.now) == "Asks for details · 30s")
        let form = FormCardModel(ApprovalCardFixtures.prompt)
        #expect(FormCard.labelText(form.fields[0]) == "Repository name · required")
        #expect(FormCard.labelText(form.fields[1]) == "Create it as private")
        #expect(FormCard.submitIntent == .allow)
        #expect(FormCard.declineIntent == .deny)
    }

    // MARK: Keys

    @Test func theApproveKeysFocusAFormAndNeverSendIt() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1)], sent: sent)
        #expect(model.perform(.approvalAllow))
        #expect(model.selection.decisionId == Fixtures.id(1))
        model.select(decision: Fixtures.id(9))
        #expect(model.performApproval(.allow))
        #expect(model.selection.decisionId == Fixtures.id(1))
        #expect(model.performApproval(.allowForSession))
        #expect(sent.all.isEmpty)
    }
}
