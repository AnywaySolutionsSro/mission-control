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
| **Allow everything** | "Nothing comes to your inbox for this session." Shown in red, with "No approvals: the agent can run any command, push, delete." Sessions show a **bypass** badge. |

Starting a session in **Accept edits** or **Allow everything** from the laptop asks for Touch ID.

## The approval card

An approval appears in the Inbox, on Home under **Needs you**, in the menu bar, and inline in the session's conversation.

![An approval card](../../Tests/MCUITests/__Snapshots__/ViewSnapshotTests/inboxTypical.inbox-light.png)

The card shows:

- the project, the session and the tool;
- a headline, and the reason the rules asked ("why it needs you");
- the command, or for a file edit the resolved path it will write and the change. Everything is shown as plain text.
- after a command, on the same line, a note for each thing that changes how it runs, as in `npm test  · in background · timeout 600 s`: **· in background**, **· timeout** with the time (in seconds, or in milliseconds when it is not whole seconds), **· sandbox disabled**. A command that asks to run outside the sandbox always waits for you, whatever the rules say.

Its buttons:

| Button | Key | What it does |
|---|---|---|
| **Approve** | `a` | Lets the request run. |
| **Deny** | `d` | Refuses it. |
| **Reply** | `r` | Refuses it with a message telling the agent what to do instead. Type in the field, which names the session's agent (**Tell Claude what to do instead**, **Tell Codex what to do instead**), then Return to send or Escape to cancel. |
| **Open live view** | `o` or Return | Opens the session. |

The keys act on the selected card in the Inbox or on Home, and on the front card of the open session.

### Nothing is approved unseen

- If a command is cut, runs over several lines, or holds hidden characters, the card shows a chip (**truncated** or **hidden characters**) and no Approve button. Press **Open full command** to read all of it; then Approve appears.
- A request too large for the card shows **too long to review here · answer in the terminal**. It can only be denied in Octopod, or answered in the session's terminal.

![A card that needs the full view](../../Tests/MCUITests/__Snapshots__/ViewSnapshotTests/decisionCardFullCommand.card-full-command-light.png)

### Several approvals in a session

In the conversation, a session's pending approvals stack oldest first. The front card has the buttons; the ones behind it read **Then**.

### When something goes wrong

If the decision can't reach the session (an error, a timeout), Octopod decides nothing. The agent then shows its own prompt in the terminal. Nothing is ever allowed because of an error.

## Touch ID before approving

On the laptop, **Settings › Security › App lock › Ask again before approving** picks when an approval asks for Touch ID:

- **Never**;
- **Dangerous only** (the default): requests the rules always send to you;
- **Every approval**.

With the approval key set up (see [Connecting the laptop](connecting-the-laptop.md#touch-id-confirmations)), a dangerous approval is always confirmed with Touch ID, and the Studio checks that confirmation.

## Trusting a folder

The first time an agent opens a new project, it asks whether you trust the folder. Trusting lets the folder's own hooks and MCP servers run outside Octopod's approvals, so Octopod never answers for you. The question appears as a **Trust this folder?** card in Needs you. **Trust Folder** answers yes; from the laptop it asks for Touch ID. You can also answer in the session's terminal.

Codex asks its trust question, and asks before it runs new hooks (**Review new hooks**). Those cards are answered in the terminal only ("Answer in the terminal: trusting is saved in your Codex settings").

![Trust cards](../../Tests/MCUITests/__Snapshots__/TrustCardTests/trustCards.trust-cards-light.png)

## Approving from the phone

You can answer some requests from a phone push. This is off by default and set up on the Studio.

1. Set up phone push first (see [Notifications](notifications.md#phone-push-ntfy)).
2. In **Settings › Notifications › Approve from phone** on the Studio, turn it on and press **Save**.
3. Press **Send Test Push**, and tap **Verify** on your phone. "Verified: the phone’s tap reached this Mac and its signature checked out." means it works. The test approves nothing.

The push with buttons is sent when no Mac is connected, or after 2 minutes unanswered.

What the phone may do:

- **Can approve**: test runs only (`npm test`, `pnpm test`, `yarn test`, `swift test`, `pytest`, `cargo test`, `go test`, `make test`), plain, with nothing but test names and relative paths after them. The push shows the command in full.
- **Deny only**: everything else. The push names the project and the tool only. Open the laptop to approve it.

No setting widens this. Each button is a signed, single-use token for that one command, valid for 10 minutes. Anyone who can read your ntfy topic can press the buttons, so use a private or self-hosted ntfy server. A decision made this way is recorded as decided from the phone. Like your other decisions, it is not listed in Decided for you.
