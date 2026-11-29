# Approval cards: plans, forms and scope (client)

> Structured sessions (spec §5, §8, §8a). This page covers the client side that exists
> today. The host does not send plans, forms or scoped requests yet; task I2 wires them.

## Where a pending decision is drawn

`InlineApprovals` (`Sources/MCUI/Views/Session/InlineApprovalCard.swift`) draws the shown
session's oldest pending decision as one of four cards, by what the record carries:

| Record | Card |
|---|---|
| `question` | `QuestionCardView` (`Views/Questions/QuestionCardView.swift`) |
| `plan` | `PlanApprovalCard` (`Views/Session/PlanApprovalCard.swift`) |
| `form` | `FormCard` (`Views/Session/FormCard.swift`) |
| anything else | `InlineApprovalCard` |

Plan and form cards are keyed by the decision id, so state typed into one never carries over
to the next. In the Inbox, `DecisionCard` (`Views/DecisionCard.swift`) shows a plan or a form
with **Review in session** instead of Approve.

## Plans

`PlanCardModel` (`Sources/MCUI/Model/Questions/PlanCardModel.swift`) renders the plan through
`MarkdownRenderer` and then strips every `.link` (and its underline): nothing in a plan can be
clicked. The URL text stays visible.

Approve needs the whole plan to have been on screen (`AppModel.canApprove(id:)`):

- `rendersInFull`: at most 16 KiB, 200 lines, 2 000 characters per line, no table lines and no
  hidden characters. The card calls `notePlanShown(id:)` when it appears, which marks it seen.
- Otherwise the card offers **Open full plan** (the source, revealed line by line), and opening
  it marks it seen.
- A plan the host cut (`detailTruncated`), or whose source is cut even in the opened well
  (`sourceFits`), is deny-only.

So the menu bar cannot approve a plan that no card has shown. The actions are
`approvePlan(id:acceptingEdits:)` (`switchMode` `nil` or `.acceptEdits`) and Keep planning,
which opens `ReplyField` and sends `decide(.deny, message: note)`.

## Forms

`FormCardModel` (`Sources/MCUI/Model/Questions/FormCardModel.swift`) is a value. Labels and
choices are sanitized for display, but keys and choice values are kept exactly as the server
sent them. A form is complete (`isComplete`) only when it has at most 24 fields, no duplicate
keys, and between 1 and 24 choices per choice field. Otherwise it can only be declined.

A field of a kind this version does not know (`FormField.Kind.unknown`) is shown as
unsupported and never filled in or sent. If it is required (`FormPrompt.canBeAccepted` is
false), the form is decline-only: there is no Submit, `canApprove` is false, `validates` refuses
any values, and the card's chip explains why (`FormCard.declineOnlyReason`). An optional one is
left out of the answers.

`answers` is `nil` while a required field is empty or a number is not finite. A switch always
has a value, and an empty optional field is left out. The card holds the model as `@State`.
`submitForm(id:_:)` sends `decide(.allow, form: answers)`.

## What `decide` admits

`AppModel.decide(id:verdict:message:scope:form:switchMode:)` (`Model/AppModel+Intents.swift`)
checks the extras against the record (`AppModel.admitted`, `Model/Questions/AppModel+Approvals.swift`)
and refuses the verdict on any mismatch:

- A deny carries no extras; any extras passed are dropped.
- `scope: .session` is sent only when `offersSessionScope` is set.
- An allow on a form must carry values that `FormCardModel.validates`: only the form's keys,
  each of its field's kind, and every required field. Values on a record without a form are
  refused.
- `switchMode` is accepted only on a plan, and only `.acceptEdits` or `.rules` (never `bypass`).

While the link is coming back, a verdict that carries extras is not queued. A toast asks the
user to wait for the reconnect. The offline queue keeps only plain verdicts.

## Resolving

`decide` sets `inFlight` and removes the card in the same call that sends the message.
`isResolving(_:)` reads it. A `decisionResolved` that still says pending brings the card back.

## Keys

`ApprovalIntent` (`.allow` `y`, `.deny` `n`, `.allowForSession` `a`) names what each card action
does. Cards expose their intents (`PlanApprovalCard.approveIntent`, `ScopeControl.sessionIntent`,
and so on), so the key hints can come from one table. `performApproval(_:)` acts on the card the
decision keys target:

- `n` opens the note field.
- `a` allows for the session only where that is offered. Elsewhere it does nothing, and it never
  falls back to a plain allow.
- On a plan or a form, `a` only focuses the card. On a form, `y` does too.
- Today's `a` key (`KeyIntent.approve`) also only focuses a plan or a form.

The key router (task U6) binds `y`, `n` and `a` to `performApproval`. `focusCard(id:)` selects the
decision. A focused form moves the keyboard to its first typed field (`firstTypedKey`).

## Secrets

`QuestionItem.secret` becomes `QuestionCardModel.Section.secret`:

- **While answering:** the answer is typed into a `SecureField` (`QuestionOtherField`).
- **In the conversation:** the answer reads "Answered (hidden)".
- **In logs and debugging:** `QuestionDraft`'s `description`, `debugDescription` and
  `customMirror` show whether each section has text, never the text itself.
