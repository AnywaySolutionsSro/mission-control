# Approval broker

> This area is being rebuilt (spec `docs/superpowers/specs/2026-11-29-structured-sessions-design.md`, §5).
> The broker exists and is tested; `HostEngine` does not call it yet. Until it does, approvals
> still run through the hook path described in `rules-and-decisions.md`.

The broker decides what happens to a request a structured agent sends before it goes on
(`ApprovalRequest`, see `session-engine-structured.md`). It is three pure value types in
`Sources/MCHost/Drive/`. None of them touches the store, the clock or a session.

| File | Types | Job |
|---|---|---|
| `ApprovalBroker.swift` | `ApprovalBroker`, `ApprovalDisposition`, `DecisionDraft` | Answer a request at once or ask the user; say what a resolved decision sends back |
| `PendingApprovals.swift` | `PendingApprovals` | Hold the requests the live agents wait on |
| `FormSchema.swift` | `FormSchema` | Read an MCP form's schema; check a filled-in form |

The rule that binds all three: nothing produces an allow that the rules engine or the user did
not give. Anything unreadable, unknown or ill-fitting is asked, denied, or left unanswered (the
agent then waits until its turn ends).

## When a request arrives: `ApprovalBroker.dispose`

`dispose(_:session:checkout:rules:)` returns an `ApprovalDisposition`:

- `.answer(answer, rule:)`: decided now. The engine records it in "Decided for you" under `rule`.
- `.ask(DecisionDraft)`: pending for the user. The draft holds the parts of a `DecisionRecord`
  the broker decides. The engine adds the ids and dates.

| Request | Disposition |
|---|---|
| A tool the rules allow (`RuleEngine.evaluate`) | `.answer(.allow(scope: .once, switchMode: nil), rule:)` with the engine's own rule name, for example `read-only-tool` |
| A tool the rules escalate | `.ask`, `ruleReason` is the escalate rule (`git push`) |
| A tool no rule covers | `.ask`, `ruleReason` is `HostEngine.undecidedReason` |
| A tool named `mcp__…` in a Codex session in `bypass` | `.answer(.allow(.once), rule: "bypass-mode")` |
| A request with `alwaysEscalate` (Codex asking for more permissions) | `.ask`, `ruleReason` is `ApprovalBroker.escalationReason`. Neither the rules nor bypass are consulted |
| A question | `.ask` with `question` set, in every mode |
| A plan | `.ask` with `plan` set, in every mode |
| A form (`elicitation` with a `FormPrompt`) | `.ask` with `form` set, in every mode |
| An elicitation without a form (its schema was not flat) | `.answer(.form(accepted: false, values: [:]), rule: "form not supported")`: declined |
| Anything that cannot be shown in full | `.ask` with `denyOnly` |

Details that matter:

- **The mode never widens the rules.** `acceptEdits`, `plan` and Claude's `bypass` change what
  the agent asks, not what Octopod allows. The only mode the broker reads is Codex `bypass`,
  and only for a tool whose name starts with `mcp__`.
- **Order of the tool checks:** unreadable, then `alwaysEscalate`, then Codex bypass, then the
  rules. An unreadable or always-escalate request is asked even when a rule would allow it.
- **Deny only.** One function, `ApprovalBroker.shown(_:)`, computes from the request alone the
  tool name and detail of its card and whether it can be read in full. `dispose` builds the
  draft from it, and `answer` computes it again from the live request. A request is deny-only
  when:
  - the driver marked it unreadable (`ApprovalRequest.readable == false`);
  - the tool name is empty, longer than `ApprovalBroker.maxToolName` or changed by
    `TextSanitizer.plain` (a name with hidden characters would be shown as another tool than
    the one that runs);
  - the detail or the plan was cut to `Headline.maxDetailBytes`;
  - a question could not be parsed;
  - a form is not one `FormSchema.prompt` could have made (`isShownInFull`), or its message
    or page differ from the request's own (`carries`).
- **Session scope.** `DecisionDraft.offersSessionScope` is true only for a tool the agent
  offered it for, that is shown in full and is not always-escalate.
- **Working directory.** `ApprovalRequest.cwd` reaches the rules only when it is absolute.
- **Rule allows are once.** A rule's allow never carries session scope or a mode switch.

## When a decision is resolved: `ApprovalBroker.answer`

`answer(for:request:scope:form:switchMode:)` takes the resolved `DecisionRecord`, the live
request from `PendingApprovals.take`, and what the client asked for. It returns the
`ApprovalAnswer` to send, or `nil` when nothing may be sent.

| Record | Request | Answer |
|---|---|---|
| pending or expired | any | `nil` |
| denied | tool, plan | `.deny(message: record.reason)` |
| denied | question | `.skipQuestion` |
| denied | elicitation | `.form(accepted: false, values: [:])` |
| allowed, but the request is deny-only (judged again by `shown`; `record.detailTruncated` is not trusted) | any | `nil` |
| allowed, but `record.toolName` or `record.detail` differ from what `shown` gives for the request | any | `nil` |
| allowed with `decidedBy` `nil` or `.rule` | any | `nil`. A rule's allow is the answer `dispose` returned and is sent as that, never through a record |
| allowed by the phone, request is always-escalate | any | `nil` |
| allowed by the user or the phone | tool | `.allow`. The scope is `.session` only when the user at the laptop chose it, the agent offered it and the request is not always-escalate; otherwise `.once`. `switchMode` is always `nil` |
| allowed by the user | question | `.answers`, only when `record.question.answers` fit the question the agent asked (`QuestionPrompt.validated`); otherwise `nil`. An approve without answers answers nothing |
| allowed by the user | plan | `.allow(scope: .once, switchMode:)`. The mode is kept only when it is `rules` or `acceptEdits`; `bypass` and `plan` are dropped and the plan is still approved |
| allowed by the user | elicitation | `.form(accepted: true, values:)`, only when the values fit the form (`FormSchema.validated`); otherwise `nil` |
| allowed by the phone | question, plan, elicitation | `nil` |

The engine must store `DecisionDraft.toolName` and `DecisionDraft.detail` unchanged in the
record: `answer` compares them with the live request, so a record of another request (for
example after an agent reused a request id) allows nothing.

A deny is always possible, also for a request that could not be shown.

## The requests in flight: `PendingApprovals`

`HostEngine` will own one `PendingApprovals`. It maps a decision id to the live request and
its session, and a session's request id back to the decision.

- `add(_:decision:sessionId:)` remembers a request and returns `PendingApprovals.Added`:
  - `.kept`: held as a new pending decision.
  - `.replaced(decision)`: held; the agent reused a request id that was still pending, and the
    earlier decision was removed. The caller expires it: what the user read under it must not
    be answered into the new request.
  - `.alreadyHeld`: not held. A decision id is never rebound to another request.
  - `.full`: not held. The session already has `PendingApprovals.maxPerSession` (64) pending.
  After `.alreadyHeld` or `.full` the request must not be shown as decidable; the engine denies
  it or leaves it unanswered.
- `holds(_:sessionId:)` says whether a request id of a session is pending. The engine checks
  it before sending an immediate answer (a rule's allow), so nothing answers an id the user
  is being asked about.
- `take(decision:)` removes and returns the request. This is what makes an answer go out once.
  A second `take`, or one after a cancel, returns `nil` ("unknown decision").
- `cancel(_:sessionId:)` removes one request the agent withdrew and returns its decision.
  It only reaches the session named.
- `cancelAll(sessionId:)` removes every request of a session (turn ended, process ended) and
  returns the decisions, oldest first.
- `cwdInside(decision:checkout:)` is the phone's first condition for an approve: the request's
  working directory is the checkout or below it. The checkout is resolved with `realpath`
  first. The working directory must be absolute and have no `.` or `..` part, and
  `PathGuard.staysInside` refuses a symlink that leads out. It may be named through the real
  path or through the checkout's own path. No known directory or checkout means outside.

## Forms: `FormSchema`

`prompt(message:schema:url:)` turns an MCP elicitation into a `FormPrompt`, or `nil` when it
cannot be shown in full. The schema comes from an MCP server and is untrusted.

- A form is an object schema (`"type": "object"`) with at most 12 properties. No schema, or no
  `properties`, is a form without fields.
- The schema itself must not have `oneOf`, `anyOf`, `allOf`, `not`, `$ref`, `if`, `then`,
  `else`, `patternProperties`, `dependentSchemas` or `dependentRequired`, and
  `additionalProperties` must be absent or `false`.
- A property is `string` (text), `number` or `integer` (number), `boolean`, or an `enum` of up
  to 50 distinct strings (choice). Anything else is not a form: a nested object, an array, a
  missing or list-valued `type`, or one of `oneOf`, `anyOf`, `allOf`, `not`, `const`, `$ref`,
  `items`, `properties`, `pattern`.
- Limits on a value that the form does not show (`format`, `minimum`, `maximum`, `minLength`,
  `maxLength`, `default`) are accepted and left to the server to enforce. What is sent is
  always exactly what the user typed or picked. An `integer` property is a number field: the
  wire's `FormField.Kind` has no integer kind, so a fraction is not refused here.
- Keys and choices must be non-empty, within their length limits, and unchanged by
  `TextSanitizer.plain`, because they are sent back exactly as shown. A `title` becomes the
  label, cleaned; without one the key is the label.
- `required` must be a list of names of these properties.
- Fields come in key order.
- A `url` must be an `http` or `https` address with a host and no user part, at most 2048
  characters, with no spaces or hidden characters. It is shown, never opened by the host.

`validated(_:for:)` checks a filled-in form: no key the form did not show, every required
field present (a required text not empty), every value of its field's kind, text at most
10 000 characters. It returns the values unchanged or `nil`.

`isShownInFull(_:)` is true only for a form `prompt` could have made: at most 12 fields, plain
and distinct keys, no field of an unknown kind, valid choices, and a page that is a web
address. `carries(_:message:url:)` is true when the form's message and page are those of the
request (an elicitation names both twice). A form that fails either is deny-only and is never
accepted.

`plainText(_:)` is the form as lines of text, used as the `detail` of the decision.

## Tests

`Tests/MCHostTests/Drive/ApprovalBrokerTests.swift`, `ApprovalAnswerTests.swift`,
`PendingApprovalsTests.swift` and `FormSchemaTests.swift`. They use a
throwaway project folder and a `RuleEngine` whose home is inside it.
