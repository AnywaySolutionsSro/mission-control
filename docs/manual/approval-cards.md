# Plans, forms and "for this session"

> **Being rebuilt.** Sessions are moving to structured drivers. These cards appear once the
> Studio sends plans, forms and session-wide approvals.

## Approving a plan

When an agent finishes planning, it asks you to approve the plan. The session shows a **plan
card**, headed **Plan · 40s**, with the plan rendered. Links in a plan are shown with their
address, but you can't click them.

![A plan card](../../Tests/MCUITests/__Snapshots__/ApprovalCardSnapshotTests/planCard.plan-card-light.png)

- **Approve:** the agent starts working, in the mode the session had.
- **Approve and accept edits:** the agent starts working, and file edits no longer ask you.
- **Keep planning:** opens a note field. Type what should change and press Return, and the
  agent goes back to planning with your note.

Approve appears only once you can see the whole plan. A plan the card can't show in full (a
table, or a very long plan) offers **Open full plan** first. A plan too long even for that can
only be sent back.

In the Inbox a plan shows **Review in session**, which opens the session where the plan card is.

## Filling in a form

Sometimes an MCP server needs details from you, such as a name, a choice or a switch. The card
is headed **Asks for details**. Fields marked **required** must be filled in before **Submit**
works. **Decline** answers no.

![A form card](../../Tests/MCUITests/__Snapshots__/ApprovalCardSnapshotTests/formCard.form-card-light.png)

If the server wants you to open a page, the card shows its address. Octopod never opens it for
you: copy it into your browser if you trust it.

A form too large to show in full can only be declined. So can a form with a required field
Octopod can't show yet: the card marks the field and explains why there is no Submit.

## This time, or for this session

When the agent offers to remember an answer for the rest of the session, Approve becomes two
buttons:

- **Approve this time:** allows this request only.
- **Approve for this session:** allows this request and every request like it until the session
  ends. Nothing is written to your settings.

![The scope control](../../Tests/MCUITests/__Snapshots__/ApprovalCardSnapshotTests/scopeControl.scope-control-light.png)

## Keys

The plan and form cards are never approved by a single key. Pressing `a` moves you to the card
instead. The `y`, `n` and `a` keys for focused cards come with the keyboard update.

## Secret answers

When an agent asks for a secret, such as a token, the answer field hides what you type. The
conversation then shows **Answered (hidden)** instead of the answer.

While the link is reconnecting, a session-wide approval, a plan's mode switch and a form aren't
queued. Wait for the Studio to reconnect, then decide.
