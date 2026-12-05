# Approvals

> **Being rebuilt.** How sessions run, and so how their requests reach Octopod, is being rebuilt; see the [structured sessions design](../superpowers/specs/2026-11-29-structured-sessions-design.md). This page describes today's behaviour, and this part will change.

When a session wants to do something, Octopod's rules look at the request first. A safe request runs on its own. Everything else waits for you as an **approval card**.

## What the rules allow on their own

In the default mode (**Rules engine**), these run without asking:

- reading files inside the project, or in read-only toolchain folders such as `/usr`, Homebrew and Xcode;
- read-only commands such as `cat`, `head`, `tail`, `wc`, `grep`, `rg`, `find` and `ls`, inside the project;
- `git diff`, `git show` and `git log` at the repository's root, on paths inside the project;
- editing and writing files inside the project;
- common build and test commands, such as `swift test`, `npm test`, `go test`, `cargo build` and `make test`;
- updating the agent's to-do list.

These always need your decision, and the card says so:

- `git push`, `git reset --hard`, `git clean`;
- `rm -r` and `rm -f`, `sudo`;
- `ssh`, `scp`, `rsync`, uploading with `curl`;
- publishing, deploys, database migrations, and more;
- reading secrets such as `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/Library/Keychains` or Octopod's own folder;
- editing files outside the project, or the agent's control files;
- anything the rules can't fully understand.

The rules see through wrappers such as `bash -c`, chained commands and environment tricks. Anything else not covered by a rule (a read outside the project, an MCP tool, a web fetch) also waits for you, as an ordinary request.

Allowed build and test commands run whatever the project defines. Only use Octopod on repositories you trust. The [README](../../README.md#known-residual-risks) explains the remaining risks.

## Permission modes

Each session has a mode, picked in New session (and in the start picker of a supervisor proposal).

| Mode | What it means |
|---|---|
| **Rules engine** | "Safe actions run; risky ones come to your inbox." The default. |
| **Accept edits** | "File edits go through; commands still follow the rules." Sessions show an **edits** badge. |
| **Plan** | "The agent plans first and asks before it changes anything." Sessions show a **plan** badge. |
| **Allow everything** | "Nothing comes to your inbox for this session." Shown in red, with "No approvals: the agent can run any command, push, delete." Sessions show a **bypass** badge. |

Starting a session in **Accept edits** or **Allow everything** from the laptop asks for Touch ID. **Plan** and **Rules engine** don't. Switching a running session to a mode that lets the agent do more without asking asks for Touch ID too.

## The approval card

An approval appears in the Inbox, on Home under **Needs you**, in the menu bar, and inline in the session's conversation.

![An approval card](../../Tests/MCUITests/__Snapshots__/ViewSnapshotTests/inboxTypical.inbox-light.png)

The card shows:

- the project, the session and the tool;
- a headline, and the reason the rules asked ("why it needs you");
- the command, or for a file edit the resolved path it will write and the change. Everything is shown as plain text.
- A command that asks to run outside the sandbox always waits for you, whatever the rules say. Its card says why: "asks to run outside the sandbox".

Its buttons:

| Button | Key | What it does |
|---|---|---|
| **Approve** | `y` | Lets the request run. |
| **Approve for this session** | `a` | Lets it run, and every like request for the rest of the session. Only when the agent offered it; otherwise `a` does nothing. |
| **Deny** | `n`, then Return | `n` opens the note field. Return refuses the request, with the note if you typed one. Escape cancels. |
| **Reply** | `r` | The same field as `n`: type what the agent should do instead (**Tell Claude what to do instead**, **Tell Codex what to do instead**), then Return to send or Escape to cancel. |
| **Open live view** | `o` or Return | Opens the session. |

An answered card fades out and takes no more clicks, so a double-click on **Approve** never answers the next card.

The keys act on the card that has the keyboard:

- in the Inbox and on Home, the selected card;
- in the open session, the front card while it shows the blue focus ring and the keys on its buttons.

### When a card arrives in the session

- **You open a session that already waits**: the composer has the keyboard, as in every session you open. The card shows **⌘↩ to review**.
- **You are not typing** (the composer is empty and has not changed for 1.5 seconds) when a card arrives: the card takes the keyboard. `y`, `n` and `a` work at once.
- **You are typing, or the composer holds unsent text**: the keyboard stays in the composer and nothing you type reaches the card. The card shows **⌘↩ to review** above it. Press ⌘Return to move the keyboard to the card.
- After you decide, the keyboard goes back where it was. If another approval waits behind, it takes the keyboard next, and its keys wait a little over half a second, so a second press of the same key decides nothing.
- When the window comes to the front, a focused card's keys wait the same way. So do the keys in the Inbox and on Home after a key decided a card and the selection moved to the next.
- A letter typed on a focused card that is not one of its keys goes into the composer.
- Escape on a focused card moves the keyboard back to the composer. It never interrupts the agent.
- ⌘Return from any other area opens the next session that needs you, with the keyboard on its card.

VoiceOver announces a new approval. While you type, it waits for speech in progress to finish.

### Nothing is approved unseen

- If a command is cut, runs over several lines, or holds hidden characters, the card shows a chip (**truncated** or **hidden characters**) and no Approve button. Press **Open full command** to read all of it; then Approve appears.
- A request too large for the card shows **too long to review here · answer in the terminal**. It can only be denied in Octopod, or answered in the session's terminal.
- A plan, a question or a form whose text hides something (control characters that a terminal would use to hide or restyle text) can only be denied or skipped: the card could not show all of it.

![A card that needs the full view](../../Tests/MCUITests/__Snapshots__/ViewSnapshotTests/decisionCardFullCommand.card-full-command-light.png)

### Several approvals in a session

In the conversation, a session's pending approvals stack oldest first. The front card has the buttons; the ones behind it read **Then**.

### When something goes wrong

Nothing is ever allowed because of an error.

- If your answer can't reach the agent, a toast says "the answer did not reach the agent" and, when the agent still waits, the request comes back as a new card.
- If the Studio refuses your answer (for example a Touch ID confirmation that is too old, or form values that don't fit), a toast says why and the card comes back at once, on the laptop and on the Studio, so you can answer again or deny.
- If a request changed after its card was drawn (a link on the path of an edit now leads somewhere else), approving it denies it instead. Decided for you shows it with "The request changed after it was shown, so it was denied."
- When you interrupt a turn, or the turn or the agent ends, its open requests are cancelled. A card you answer after that changes nothing.
- If Octopod could not record a request, or a rule's answer did not reach the agent, the conversation shows a notice. A request that could not be recorded is denied.
- An older copy of Octopod on the laptop cannot approve a request that carries a note (how its command runs: in the background, with a timeout, outside the sandbox; or what "for this session" would add). It says "Not approved: this version of Octopod cannot show the whole request. Update it, or deny."

Plans, forms from MCP servers and session-wide approvals have cards of their own: see
[Plans, forms and "for this session"](#plans-forms-and-for-this-session) below.

## Touch ID before approving

On the laptop, **Settings › Security › App lock › Ask again before approving** picks when an approval asks for Touch ID:

- **Never**;
- **Dangerous only** (the default): requests the rules always send to you;
- **Every approval**.

If Octopod locks again while that Touch ID prompt is up (the Mac slept, or sat idle), the approval isn't given and Octopod stays locked. Unlock it and approve again.

With the approval key set up (see [Connecting the laptop](connecting-the-laptop.md#touch-id-confirmations)), a dangerous approval is always confirmed with Touch ID, and the Studio checks that confirmation. The confirmation is for exactly what you approved: this time or for this session, the mode a plan continues in, and the values you typed into a form.

## Asking the supervisor about a request

The supervisor never approves or denies anything. Ask it about a waiting request and it can show you that request as a **Review request** card, with its suggestion and reason. The card holds this page's own approval card, so everything here applies to it, Touch ID included, and you click **Approve** or **Deny** yourself. Approving there is always for this time only. It is never allowed to suggest approving a request the rules always send to you, one that touches secrets, one too long to show, or a question, plan or form. See [Reviewing a request](project-page-and-supervisor.md#reviewing-a-request).

## Trusting a folder

Trusting a folder lets its own hooks and MCP servers run outside Octopod's approvals, so Octopod never answers a trust question for you. Trust questions are answered in a terminal only.

Until you trust a folder, Codex reads only and asks before every change. The session shows the banner **Codex doesn't trust this folder yet**. To trust it, press **Open in terminal** (⌘T) and answer Codex's own question there (see [Open in terminal](sessions.md#open-in-terminal)).

## Approving from the phone

You can answer some requests from a phone push. This is off by default and set up on the Studio.

1. Set up phone push first (see [Notifications](notifications.md#phone-push-ntfy)).
2. In **Settings › Notifications › Approve from phone** on the Studio, turn it on and press **Save**.
3. Press **Send Test Push**, and tap **Verify** on your phone. "Verified: the phone’s tap reached this Mac and its signature checked out." means it works. The test approves nothing.

The push with buttons is sent when no Mac is connected, or after 2 minutes unanswered.

What the phone may do:

- **Can approve**: test runs only (`npm test`, `pnpm test`, `yarn test`, `swift test`, `pytest`, `cargo test`, `go test`, `make test`), plain, with nothing but test names and relative paths after them. The push shows the command in full.
- **Deny only**: everything else, including plans, forms and any command that runs outside the session's own folder. The push names the project and the tool only. Open the laptop to approve it.
- If you approve from the phone and the request has changed since the push, it is denied and the phone gets "not approved from the phone: the request changed, so it was denied".
- **Not at all**: questions. A question is answered in the app.

No setting widens this. Each button is a signed, single-use token for that one command, valid for 10 minutes. Anyone who can read your ntfy topic can press the buttons, so use a private or self-hosted ntfy server. A decision made this way is recorded as decided from the phone. Like your other decisions, it is not listed in Decided for you.

## Plans, forms and "for this session"

If you approve "for this session" a request whose card did not offer it, the request is allowed this time only, and a note says "Allowed this time only: this request can't be allowed for the whole session."

### Approving a plan

When an agent finishes planning, it asks you to approve the plan. The session shows a **plan
card**, headed **Plan · 40s**, with the plan rendered. Links in a plan are shown with their
address, but you can't click them.

![A plan card](../../Tests/MCUITests/__Snapshots__/ApprovalCardSnapshotTests/planCard.plan-card-light.png)

- **Approve:** the agent starts working, in the mode the session had.
- **Approve and accept edits:** the agent starts working, and file edits no longer ask you. If the agent doesn't take the new mode, the plan is still approved, the mode stays as it was, and the conversation says "The plan was approved, but the agent did not switch its mode."
- **Keep planning:** opens a note field. Type what should change and press Return, and the
  agent goes back to planning with your note.

Approve appears only once the plan card has been on screen in the front window with the whole
plan visible. Only plain plans count as shown on the card: headings, lists, quotes, code,
**bold** and plain text. A plan with a link, an image, a table, HTML, special characters, or
anything else the card might not show as written, or a very long plan, offers **Open full
plan** first, which shows its source exactly. A plan too long even for that can only be sent
back.

In the Inbox a plan shows **Review in session**, which opens the session where the plan card is.
The menu bar never approves a plan or a form: it offers **Open**.

### Filling in a form

Sometimes an MCP server needs details from you, such as a name, a choice or a switch. The card
is headed **Asks for details**. Fields marked **required** must be filled in before **Submit**
works. **Decline** answers no. Number fields take plain decimals such as `3` or `-2.5`.

![A form card](../../Tests/MCUITests/__Snapshots__/ApprovalCardSnapshotTests/formCard.form-card-light.png)

If the server wants you to open a page, the card shows its address. Octopod never opens it for
you: copy it into your browser if you trust it.

A form Octopod can't show in full can only be declined: too many fields, a very long message,
address, label or choice, or a field name or choice the card can't send back as is. So can a
form with a required field Octopod can't show yet. The card explains why there is no Submit.

If an answer of yours may not have reached the Studio (the link dropped while sending), a plan
approval, a form, an **Approve for this session** or a question's answer is never sent again
on its own: the card comes back with what you typed (your answers, or the note you wrote to
keep planning), and a message asks you to decide again. The same happens to a decision you
made while reconnecting if the agent changed the request in the meantime.

### This time, or for this session

When the agent offers to remember an answer for the rest of the session, Approve becomes two
buttons:

- **Approve this time:** allows this request only.
- **Approve for this session:** allows this request and every request like it until the session
  ends. Nothing is written to your settings.

The card says exactly what the session would then allow by itself, as a chip under the command:
**for the session: Bash(npm test:\*)**. Read it before you choose it.

- It is offered only for requests the rules don't cover. A request the rules always send to you
  (a push, an edit outside the project) is approved one at a time.
- It is not offered when Octopod can't show the rule in full on the card.
- From the laptop, **Approve for this session** always asks for Touch ID.

![The scope control](../../Tests/MCUITests/__Snapshots__/ApprovalCardSnapshotTests/scopeControl.scope-control-light.png)

### Keys

`y` alone never approves a plan. On a plan you have seen in full, in its session, `y` puts the
keyboard on **Approve** (the button shows the ring and ↩), and Return approves. Any other key
takes the keyboard off the button. On a form, `y` and `a` move the keyboard to its first
field; send it with its own button. `n` opens the note field on a plan, as on any card. A card never takes
the keyboard while you type.

### Secret answers

When an agent asks for a secret, such as a token, the answer field hides what you type. The
conversation then shows **Answered (hidden)** instead of the answer.

### While the Studio reconnects

Approving a plan, submitting a form and **Approve for this session** need a live connection:
they aren't queued. The card says so ("approve once connected"). If the link drops while you confirm with Touch ID, the approval is not sent: approve again once the Studio is back. Sending a plan back,
declining a form and a plain approval are queued as usual and sent when the Studio is back.
