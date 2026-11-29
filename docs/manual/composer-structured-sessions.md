# The composer in structured sessions

> This section replaces "Queued" and "Send now" in
> [Conversation and composer](conversation-and-composer.md) for sessions that Octopod drives
> directly (structured sessions).

## Sending while the agent works

**Return** always sends, whether or not the agent is working. The message goes to the agent
at once. Under the conversation it shows dimmed, with one line saying what became of it:

| The line says | What it means | What you can do |
|---|---|---|
| Sending to Claude (or Codex) | On its way. | Nothing needed. |
| Claude reads it after the current step | The agent is holding it for its next step. | **Take back**: the message is cancelled, and its text comes back into the composer if the composer is empty. |
| Delivered into the current step | The agent took it into what it is doing now. | Nothing needed. It joins the conversation shortly. |
| Not delivered: the turn was stopped | You interrupted before the agent read it. | **Send again**. |

There is no **Send now** any more, and **Control-Return** inserts a line break.

## Changing the permission mode

- Press **⇧⇥** (Shift-Tab) in the composer, or click the mode chip, to move to the next mode
  the session offers: for example Rules engine, Accept edits, then Plan, and around again.
  The chip changes at once. If the host refuses the change, the chip goes back and a message
  says why.
- **Allow everything** always asks first. A red bar above the chips asks "Switch to Allow
  everything?". Choose **Allow everything** to switch, or **Keep current mode** to stay.
  Pressing ⇧⇥ again skips it.

## Models

The **MODEL** menu lists the models the session itself reports. A change applies at once and
keeps the conversation.

## What the conversation shows

- **Thin centred lines** mark what happened to the session rather than what was said: for
  example "Interrupted", "Compacted", "Resumed", or "Handed to the terminal".
- **Subagent work** shows under the step that started it, indented behind a line. The newest
  24 steps show; older ones are counted ("3 earlier steps").
- **"edited"** on a step means you changed what the tool would run before it ran.
