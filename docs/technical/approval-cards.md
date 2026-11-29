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

- `rendersInFull`: at most 16 KiB, 200 lines, 2 000 characters per line, no hidden characters,
  and nothing the renderer draws with less than it holds: no `|` anywhere (it reads tables
  without outer pipes too, and cuts cells), no image, no link or URL longer than
  `MarkdownRenderer.Limits.url` (`PlanCardModel.isLossy`).
- The card marks the plan seen (`notePlanShown(id:)`) only while its window is the key window
  (`controlActiveState == .key`, checked on appear and on every change). Mounting the card in
  a background window marks nothing.
- Otherwise the card offers **Open full plan** (the source, revealed line by line), and opening
  it marks it seen.
- A plan the host cut (`detailTruncated`), or whose source is cut even in the opened well
  (`sourceFits`), is deny-only.

The menu bar never approves a plan or a form: `DecisionCardModel.decidedOnItsCard` makes
`canApproveInline` false, so it offers Open instead. The actions are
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

`answers` is `nil` while a required field is empty or a number is not a plain decimal
(`FormCardModel.number`: digits, an optional leading `-` and fraction; no hex, exponent, `inf`
or `+`). A switch always has a value, and an empty optional field is left out. Choices whose
labels clean up to the same text get their position appended ("main · 2").

What the user enters is kept in the model per decision (`AppModel.formDrafts`, through
`updateForm(id:_:)`), so a rebuilt card keeps it; drafts of decisions that left are dropped in
`rebuild`. `submitForm(id:)` sends `decide(.allow, form: answers)`. Form fields report editing
as `TextInput.formField`. Fields are laid out by position, so a decline-only form that repeats
a key still draws.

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

While the link is coming back, a verdict that carries extras, or an allow on a plan or a
form, is not queued. A toast asks the user to wait for the reconnect. The offline queue keeps
only plain verdicts. The cards' offline chip (`ApprovalOfflineChip`) says which action needs a
connection instead of promising to send it later.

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

The key router (task U6) binds `y`, `n` and `a` to `performApproval`.

`focusCard(id:)` selects the decision and, only when no text input has the keyboard
(`isTextInputFocused`: the composer, any field, the supervisor panel), sets the one-shot
`cardFocusRequest`. The form card consumes it (`takeCardFocus(id:)`, which refuses again if the
user started typing since) and moves the keyboard to its first typed field (`firstTypedKey`). A
card never takes the keyboard because the selection moved onto it. The Submit pill shows "↩" only
while a form field has the keyboard, which is when Return submits.

## Secrets

`QuestionItem.secret` becomes `QuestionCardModel.Section.secret`:

- **While answering:** the answer is typed into a `SecureField` (`QuestionOtherField`).
- **In the conversation:** the answer reads "Answered (hidden)".
- **In logs and debugging:** `QuestionDraft`'s `description`, `debugDescription` and
  `customMirror` show whether each section has text, never the text itself.
