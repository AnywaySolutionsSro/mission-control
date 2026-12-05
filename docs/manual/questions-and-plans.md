# Questions and plans

> **Being rebuilt.** How sessions run is being rebuilt; see the [structured sessions design](../superpowers/specs/2026-11-29-structured-sessions-design.md). This page describes today's behaviour, and this part will change.

## Questions

Claude Code sometimes stops to ask you something, with a few options to pick from. Octopod shows that as a **question card**: in the Inbox, on Home under **Needs you**, in the menu bar (**Answer**) and inline in the conversation.

The card is headed with the session's agent and how long it has waited, for example **Claude asks · 40s** or **Codex asks · 40s**, then each question:

- an optional header chip, then the question;
- up to four options, each with an optional description; the one Claude suggests is tagged **Recommended**;
- **Pick any** when several options may be picked;
- **Other…**, a field for your own answer.

![A question card](../../Tests/MCUITests/__Snapshots__/QuestionCardTests/singleChoice.question-single-light.png)

### Answer a question

- **One question, one choice:** click an option, or press its number (`1` to `4`). That answers it at once.
- **Several questions, or "Pick any":** pick the options (the number keys pick in the current question, then move on to the next), type in **Other…** if you want, then press **Submit** (Return).
- **Skip** (Escape) lets Claude carry on without an answer.

Typing in **Other…** replaces the pick of a single-choice question.

Questions are answered live only. While the link is down the card shows **offline · answer when connected**, and nothing is queued.

In the conversation the question stays as an exchange: **Claude asked** (or the session's other agent), the question and your answer, or **Skipped** or **No answer**.

## Plans

When Claude Code works from a to-do list, Octopod shows it as the session's **plan**, in the **Now** card at the top of the conversation:

- a progress ring with how many steps are done;
- the active step as the card's title;
- one chip per step: done (green, ✓), active (blue, ●), or pending.

The plan updates as Claude ticks steps off. The session header's status shows the current step ("working · Fix layout shifts on /pricing"), and the inspector's **Plan** part shows how many steps are done and each step: done ones with ✓, the current one with ●. Without a plan (Codex, or Claude before its first plan) the status says what the session does: **idle**, **working**, **waiting on you** and so on.

**Interrupt** in the session header stops the agent's current turn (⌘.).

![The plan in the inspector](../../Tests/MCUITests/__Snapshots__/SessionInspectorTests/theSessionAtEachWidth-window.session-1700-light.png)

### Plan mode

A session can start in **Plan** mode: pick **Plan** (`3`) in New session, or in the start picker of a supervisor proposal. The agent plans first and asks before it changes anything. Shift-Tab in the composer moves a running session in and out of it.

Octopod has no separate card for approving a plan. When Claude asks to leave plan mode and start work, the request arrives as an ordinary [approval card](approvals.md), and its detail shows the request as plain text. Approve lets Claude go ahead; Reply sends it your changes.
