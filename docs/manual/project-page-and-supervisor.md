# The project page and the supervisor

## The project page

Each project has a page with its sessions, git state, a summary, notes, ideas and a chat thread with the supervisor.

**Open it** in any of these ways:

- click the project in the sidebar's **Projects** list, or on Home's **Projects** card;
- press `p` on a selected card (Inbox or Home) or session (Sessions);
- press **Project…** in a session's Git panel.

**Leave it** with **Back** or Escape. You return to the area you were in.

![A project page](../../Tests/MCUITests/__Snapshots__/ProjectPageViewTests/populated.project-light.png)

The header shows the project's name, its path and a supervisor chip: **Supervisor · Active**, **Supervisor · Limited · $X of $Y** (amber), **Supervisor · Stopped**, or **Supervisor · Not configured** with **Set up in Settings**.

The left column holds:

- **Logo**: see [The project logo](#the-project-logo).
- **Git**: the project's branch and pull request (see [Git, worktrees and change review](git-and-review.md)). For a folder without git: "Not a git repository: the Git panel, Review changes and separate worktrees need one."
- **Sessions**: the project's sessions. **Open** watches one live. Each row also has **Review changes (N)**, the artifacts button and the ports chip.
- **Summary**: the supervisor's summary of the project, with "As of COMMIT · 5m ago". **Refresh** asks for a new one.

The right column holds the project's **Notes**, the supervisor's **Ideas** and the **Thread**. While the supervisor works on the project, "Supervisor is working…" shows beside **Ideas**. If its last run failed, "Last run failed:" and the reason show there instead, until the next run starts.

## What the supervisor is

The supervisor is an assistant that reads your projects and suggests what to do next. It only ever proposes: you start every session and confirm every action.

- It runs on the Studio and is paid from an **Anthropic API key** with a monthly cap. Work sessions never use that key; they use the agents' own sign-in on the Studio.
- It uses smaller models: one for summaries, another for ideas and chat.
- It can read the project (files inside it, git status and history, its sessions and their conversations, decisions, usage, disk and leftover information). It can't read secret-looking files or `.git`, and it can't change anything.
- Until it is set up, every supervisor area says **The supervisor isn’t set up** with **Set up in Settings**.

### Set it up (on the Studio)

In **Settings › Supervisor**:

1. Turn on **Run the supervisor**. **Suggest ideas on a schedule** (on by default) lets it propose ideas by itself; see [Ideas the supervisor has by itself](#ideas-the-supervisor-has-by-itself).
2. Paste the key into **Anthropic API key** and press **Save Key**. It is kept in the Studio's Keychain, on that Mac only, and only its last four characters are shown ("Key stored · ending …1234").
3. Under **Monthly limits**, set:
   - **Monthly cap**: the API credit for one billing period (at most $200);
   - **Warn at** (80 % of the cap unless you change it): "Past this, the state turns Limited (amber): the hard stop is near. Work you ask for still runs.";
   - **Hard stop at** (95 % unless you change it): "Past this, nothing runs until the next period.";
   - **Billing day**: the day of the month your credit resets. The supervisor stays **Not configured** until you pick one.
4. Also set a matching spend limit in the Anthropic Console as a backstop.

**This period** shows what was spent so far ("$X of $Y"), the period's dates and the state. Costs are estimates.

| State | Meaning |
|---|---|
| **Active** | Below the warning line. |
| **Limited** | Past **Warn at**: a warning, shown in amber, that spending nears the hard stop. Everything you ask for still runs, as when Active. The supervisor stops proposing ideas by itself (see [Ideas the supervisor has by itself](#ideas-the-supervisor-has-by-itself)). |
| **Stopped** | Past **Hard stop at**, or the API refused billing. Nothing runs until the next period. |
| **Not configured** | Switched off, no key, a rejected key, or no cap or billing day. |

A request that could push spending past the hard stop is refused.

To remove the key, press **Remove Key…**, then **Remove**. The supervisor stops until you store a new one.

On the laptop, Settings › Supervisor says the supervisor is configured on the Studio.

![Settings › Supervisor](../../Tests/MCUITests/__Snapshots__/SupervisorSettingsTests/configured.settings-supervisor-configured-light.png)

## Summary

The supervisor writes a short summary of each project. **Refresh** on the project page asks for a new one; this spends a little API credit. With no summary yet: "No summary yet. Refresh asks the supervisor for one."

## Notes

Notes are short facts about the project that the supervisor should always keep in mind, such as "We release on Fridays". Every later supervisor run of the project reads them, as context, not as orders.

![Notes and proposed notes](../../Tests/MCUITests/__Snapshots__/ProjectNotesTests/theNotesListAndTheCards.project-notes-light.png)

- **Add a note.** Type it in **Add a note…** at the top of the right column, then press **Add** or Return. The field empties as soon as the note is sent; the note shows in the list once the Studio has saved it. If the Studio refuses it, a message says why and the typed text is not kept.
- **Save a proposed note.** When you ask the supervisor in the Thread to remember something, it answers with a **Proposed note** card. Nothing is saved until you press **Save note**. A long note opens with **Show all** first. While the Studio saves it, the card shows **Saving…**; once the note is saved, **Saved**.
- **Delete a note** with its trash button. It leaves the list once the Studio has deleted it.
- **Limits.** A project keeps at most 20 notes, of at most 500 bytes each. The list shows how many it has ("3 of 20"). With 20 notes, the field and the cards say "20 notes is the limit": delete one first. A note that is already saved, ignoring case and spacing, can't be saved twice. A note that looks like a password, token or key is refused: "that looks like a secret".
- **Where they live.** Notes stay on the Studio, in Octopod's own store. The laptop shows the Studio's notes and can add and delete them; nothing is kept on the laptop. Notes are sent to the supervisor's API with each run of the project, so never put a secret in one.
- A note is one line: line breaks become spaces.
- A **Proposed note** marked **Global** is meant for every project. This version shows it but can't save it.

## Ideas

**Ask for ideas** (in the Thread) makes the supervisor read the project and suggest a few. Each idea shows:

- its kind: **Idea**, **Recommendation**, **Opinion** or **Question**;
- **Business logic** when the supervisor thinks it needs a business decision from you;
- its state, once it has one: **Accepted** or **Discussing**;
- the prompt a new session would start with.

Its buttons:

- **Start session** (`s`): opens the start picker (below). Starting marks the idea **Accepted**.
- **Discuss**: talk the idea over in the Thread. The composer then reads "What do you think of this idea?"; the x on the idea chip stops the discussion.
- **Dismiss**: hides the idea at once and shows "Idea dismissed" with **Undo**. **Undo** (or ⌘Z outside text fields) puts the idea back, with its discussion if it had one. The dismissal goes to the Studio when the toast closes. If the Studio can't be reached then, the idea comes back and "Not connected to the Studio: the idea was not dismissed." says why.

### Ideas the supervisor has by itself

The supervisor also proposes ideas without being asked, so you find a few fresh ones on the project page and in the suggestions.

- **When.** At most once a day for each project, and only for a project that is active (a session or a commit in the last 7 days) and has new commits since the supervisor last had ideas for it by itself. It waits for a quiet moment (no session working, the Mac not busy or hot) and works on one project at a time. If you pressed **Ask for ideas** in the last day, it waits.
- **What it costs.** It uses the cheaper Haiku model, at most $0.30 a run and at most 3 ideas. All of it together spends at most $1.50 a day (about $45 a month), counted in **This period** like everything else. It stops once spending passes **Warn at**.
- **If a run fails**, it tries again the next day. If one could not finish cleanly, **This period** in Settings says "Scheduled ideas are paused: a scheduled run did not finish cleanly. Restarting Octopod clears it."
- **What it does.** Only proposes. Its ideas look like the ones you ask for and wait for you; nothing starts until you click.
- **Turning it off.** Turn off **Suggest ideas on a schedule** in Settings › Supervisor (it is on by default). A run already working stops before its next step. Ideas you ask for with **Ask for ideas** still work. It also stops when **Run the supervisor** is off or no key is stored.
- **Muting.** If you mute ideas in the suggestions ("Don't suggest this again" for the whole kind), the supervisor has no ideas by itself at all, and spends nothing on them.

## Thread

The Thread is a chat with the supervisor about this project: "Ask the supervisor anything about this project, or Discuss an idea." Type in **Ask the supervisor about this project…** and press **Send** (Return). A message can be 16 KB at most.

When the supervisor is stopped for the month, the composer says so and sends nothing.

### Proposal cards

The supervisor can't act, but it can propose. A proposal appears in the Thread as a card, and nothing happens until you click.

| Card | What you can do |
|---|---|
| **Proposed session** | **Start session** opens the start picker. **Dismiss** means it is never started. |
| **Proposed message** | **Send to session** sends the text to that session, as if you typed it there. It then reads **Sent**. |
| **Proposed logo** | "Pick one to set it as this project’s logo." It then reads **Logo set**. |
| **Proposed clean-up** | See [Housekeeping](health-and-housekeeping.md#housekeeping). |
| **Proposed git action** | **Review and confirm…** opens the Git sheet and shows the exact command. Nothing runs until you press **Run** there. See [A git action](#a-git-action). |
| **Review request** | The approval card from the Inbox, with the supervisor's suggestion beside it. **Approve** or **Deny** there, as in the Inbox. See [Reviewing a request](#reviewing-a-request). |

A proposed session starts once only. After starting it shows **Session started** with **Open session**; when that session ends, **Session ended** ("It is not started again from here"); after Dismiss, **Dismissed**.

![Proposal cards](../../Tests/MCUITests/__Snapshots__/ProposalStartUITests/startedRunningEndedAndStartableCards.project-proposal-starts-light.png)

### A git action

Ask the supervisor to push, to open a draft pull request, or to remove a kept worktree, and it proposes it as a **Proposed git action** card. The card shows:

- the action: push, draft pull request or remove worktree, with the branch when Octopod knows it;
- where: **Project:** and its name, **Session:** and its name, or "Kept worktree of an ended session" with its uncommitted changes and unmerged commits.

It never shows a command. To go ahead:

1. Press **Review and confirm…**. The Git sheet opens: the project's own for a kept worktree, else the project's or the session's.
2. The confirmation sheet shows the folder on the Studio, the exact command and where it publishes to, as in [Push and create a draft pull request](git-and-review.md#push-and-create-a-draft-pull-request).
3. Press **Run** to run it, or **Cancel**.

**Review and confirm…** is disabled while the laptop is not connected, when the session has ended (for a push or a pull request), or when the worktree is no longer kept. While a Git sheet is open, pressing it again does nothing. The supervisor can only propose an action for this project, its sessions and its kept worktrees, and only when it can read the project's git state.

![Git action cards](../../Tests/MCUITests/__Snapshots__/GitActionCardTests/theCardShowsTheActionAndTargetAndNoCommandText.git-action-cards-light.png)

### Reviewing a request

Ask the supervisor about a request that waits for you ("is this safe to approve?", "what is waiting for me?") and it can put that request in front of you as a **Review request** card, in a project's Thread or in the supervisor panel.

- **It shows the request.** Below the supervisor's words is the same approval card the Inbox shows, built from the request as the Studio recorded it: the session, the whole command, why the rules asked you, and the same warnings. The supervisor cannot change what the card says.
- **You decide.** **Approve** and **Deny** are the Inbox's own buttons. Touch ID, App Lock and every rule of the Inbox apply. A request too long to show in full can only be denied, and a plan or a form is reviewed in its session.
- **Once only.** **Approve** here approves this one request. There is no "for this session" on this card, even when the agent offered it: the button then reads **Approve this time**. To approve for the session, pick the request's card in the Inbox or the session; until you do, that card offers only "this time" too.
- **Nothing is preselected.** No button is chosen for you and no key acts on the card until you click it. Clicking the card selects the request. The keys then act on it only where its card is on screen and selected: in the Inbox (when a search or filter shows it) or on Home, `y` approves it once, `n` starts a deny with a reply, and `a` does nothing. Where its card is not shown (a search hides it, or the Sessions area shows another session), the keys do nothing until you pick a card there. They stay off every other card, the session's front card included, until you pick again, even as new requests arrive. **Reply** on this card replies on this request only. Picking another request ends that reply without sending anything. If the request is answered elsewhere while you type, the reply closes and Octopod says "That request was answered elsewhere".
- **The suggestion is only an opinion.** "Supervisor suggests: approve" or "Supervisor suggests: deny" is a label, and "The supervisor says: …" is its reason. Neither does anything.
- **When it will not suggest approving.** The supervisor can suggest deny, or nothing, for any waiting request. It is never allowed to suggest approving a request that:
  - the rules always send to you (a push, an edit outside the project, a request that turns the sandbox off, more permissions);
  - touches secrets (a key file, a password, a token);
  - was too long to show in full;
  - is a question, a plan or a form.
- **Once it is decided** the card reads **Already decided** with how it ended ("Denied by you", "Approved by the rule …", "Expired") and has no buttons. While your answer is on its way it says "Your answer is on its way". A request that is no longer listed says so.

![Review request cards](../../Tests/MCUITests/__Snapshots__/DecisionReviewCardTests/theCardInEachState.decision-review-light.png)

### Cards

Every proposal card shows the whole text it would send before its button does anything.

- **A long text opens first.** A proposed message, a proposed session's prompt, an idea's prompt, a proposed note or compact's instructions longer than 8 lines or 600 bytes shows its first part and **Show all (N lines)**. **Send to session** and **Start session** (and the start keys `s`, `1`–`3`) stay disabled until you used **Show all**. Once they are enabled, every character they would send is on the card: nothing is below the fold or cut off at the card's edge. Look-alike letters are not marked, so read the text before you send it.
- **Altered text can't be sent.** When the supervisor's text holds characters that could not be shown faithfully (a character too long to wrap, a stack of too many letters), the card shows the text with "Some characters were removed from this text, so it can't be sent." and its button stays disabled.
- **Each text is checked first.** For a moment after a card appears it says "Checking…" and its button is disabled, while Octopod checks that the whole text fits on the card.
- **Text that doesn't fit can't be sent.** When part of a text would run past the edge of a card or over the line next to it, the card says "Part of this text can't be shown on a card, so it can't be sent." A text that takes too long to check says "This text is too slow to lay out, so it can't be sent." In both cases its button stays disabled. After 30 seconds, a text that was too slow is checked again the next time its card is drawn or its button is used, so it can become sendable once the Mac is less busy.
- **An idea card shows the prompt Start uses.** For an idea without its own prompt, that is its title and rationale.
- **A changed prompt is not started.** If a proposal changes while its picker is open, picking a mode starts nothing and says "This prompt changed after you read it. Read it again, then start."
- **A prompt checked again is started after the check.** If Octopod has to check a prompt again when you pick a mode, it starts nothing and says "Still checking… Try again in a moment." Pick it again.
- **Text is shown as plain text.** Hidden and invisible characters and terminal escapes are removed, and nothing in a card is formatted or clickable.

Newer supervisors can propose more kinds of cards. In this version they show what is proposed, and "Open this in a newer Octopod" where the button will be:

| Card | What it shows |
|---|---|
| **Proposed: interrupt**, **compact**, **change model**, **stop a task**, **resume** | The session, its status, what would change, compact's instructions in full, and "The supervisor says: …", the supervisor's opinion. |

The supervisor panel shows the session and review cards only; the git action and note cards appear in a project's Thread. A **Proposed note** has its own button: see [Notes](#notes).

![A proposed note with Save note, the session control cards, and two review requests](../../Tests/MCUITests/__Snapshots__/ActionCardViewTests/eachCardShowsItsFactsAndTheReviewCardItsRequest.action-cards-light.png)

### The start picker

**Start session** on an idea or proposal opens a picker in place:

1. Optionally type a **Name** (it defaults to the idea's title).
2. Pick the permission mode: **Rules engine** (`1`), **Accept edits** (`2`), **Plan** (`3`) or **Allow everything** (`4`). Picking starts the session at once. In a narrow column the four modes show on two rows.

Escape closes the picker without starting anything.

## The supervisor panel

The supervisor panel (⌘J, or **View › Supervisor**) opens beside any area. Ask it about whatever you are looking at: an approval, a session, your decisions. It only ever advises.

- **Looking at: …** shows what it will be told about. **Pin** keeps that while you look elsewhere; **Unpin** follows the screen again. The x sends without context, and **Attach** adds the current view again.
- Ready-made questions change with the area, for example "Second opinion: is this safe to approve?", "What is this session doing / stuck on?", "Summarise progress", "Summarise today's decisions", "Ideas for this project", "What needs me first?" and "Anything worrying?".
- A command that touches secrets is never sent to the supervisor, not even in a request's headline: such a request is named by its tool.

![The supervisor panel](../../Tests/MCUITests/__Snapshots__/SupervisorPanelViewTests/overInboxWithADecision.panel-inbox-decision-light.png)

### Doctor

Turn on **Doctor** (the stethoscope beside **Looking at: …**, ⇧⌘J, or **View › Supervisor Doctor**) to ask why Claude Code or Codex misbehaves on the Studio: hooks that fail, MCP servers, settings, skills, sign-in. ⇧⌘J opens the panel if it is closed.

- The note in place of **Looking at: …** says what the doctor looks at and what it costs: at most **$1.50 a question**, from the supervisor's monthly budget. A normal question costs at most $0.50.
- Nothing on screen is sent with your question: no excerpt, no approval, no session. When you are on a project or one of its sessions, only that project's name goes with it, and the doctor may read the project's files.
- The doctor can list your projects and sessions, and see what a session is doing now: its MCP servers, its latest tool calls and notices, and the agents' status. It reads and advises, and it can propose a fix to a settings file as a card (see [Applying a fix and undoing it](#applying-a-fix-and-undoing-it)). It changes nothing and runs nothing by itself. Reading a session never starts it or sends it anything.
- Ready-made questions are hidden while Doctor is on.
- Your question shows "Doctor" above it in the thread. Turn **Doctor** off to ask about the screen again.

![The supervisor panel in Doctor mode](../../Tests/MCUITests/__Snapshots__/SupervisorPanelViewTests/inDoctorMode.panel-doctor-light.png)

#### What it can see

The doctor reads the agents' setup on the Studio, with secrets taken out before anything leaves the Mac:

| It can read | What it gets |
|---|---|
| A check-up of both agents | Versions and whether Octopod supports them, sign-in, whether the project's folder is trusted, each settings file (size, date, valid or not), how many hooks and MCP servers there are, and problems Octopod finds itself: a hook whose file is missing or not executable, a file that is not valid JSON, the same setting in your settings and the project's. It also lists hook events Octopod does not know. That is a hint, not an error: Octopod's list of events can be out of date. At the end, what your sessions report now, problems first: an agent whose sign-in ended, each MCP server that is not connected (for example "mcp github: needs sign-in (session Login fix · id 1a2b3c4d)"), then how many servers each session has connected. Sessions that still run come before finished ones. A server or session name that looks like it holds a secret, such as an address with a password in it, reads "(withheld: it touches secrets)" |
| What a session is doing now | A session's state, its latest tool calls and notices (never their output), and the agents' versions and sign-in, as in the Thread |
| Settings files: `~/.claude/settings.json`, the project's `.claude/settings.json` and `.claude/settings.local.json`, `~/.codex/config.toml`, `~/.codex/hooks.json`, the project's `.mcp.json` | Every setting's name. Values only for a fixed list: hook commands, matchers and timeouts, the model, enabled plugins and MCP servers, sandbox and approval mode, folder trust, an MCP server's command. Of a permission rule only its tool and first word (`Bash(git …)`), and of the status line's command only its first word. Every other value reads `‹redacted›` |
| Hooks | Each hook's event, matcher, timeout, file and command |
| Hook scripts | A script in `~/.codex/hooks`, `~/.claude/hooks` or the project's `.claude/hooks`, or a script file (`.sh`, `.js`, `.py` and the like) that a hook command names |
| MCP servers | Name, where it is set, kind, the command's program name or the server's host, and the names of its environment variables and headers. Never their values |
| The project's files | As other questions do, and also `.claude/` and `.mcp.json`. `.mcp.json`, and everything in `.claude/` that is not a script or a Markdown file, shows setting names only, without values |

The check-up looks at the project you are on. The doctor can also run it for another of your projects by name.

The paths of the projects that Codex trusts are in `~/.codex/config.toml` as section names, so the doctor sees those paths.

What it never gets:

- Values of environment variables, headers and arguments, and `apiKeyHelper`.
- Anything that looks like a secret, in whatever it does read as text (hook commands, MCP commands, hook scripts, the project's files): everything after a name like token, key, password, secret or auth, an `Authorization` header, the user and password in a URL, a webhook address, a token by its shape, a long random string, a private key. It reads `‹redacted›`. This also hides some harmless text, such as long ids or the rest of a line after such a name.
- A hidden value cannot be found by searching for it: the doctor's search shows a line only when the text it searched for is still visible in it.
- `~/.codex/auth.json`, `~/.claude/.credentials.json`, your keychains, `~/.ssh`, `.env` files, and any file whose name holds `auth`, `credential`, `token` or `secret`. These are never opened.
- `~/.claude.json`. Only the names of its MCP servers and whether the project's folder is trusted are taken from it.
- Your shell's startup files (`.zshrc`, `.bashrc`, `.profile` and the like), even when a hook names one.
- Anything outside your home folder and the project you are on.

The doctor cannot see when a hook last ran or what it printed: Octopod does not record hook runs. To find out why a hook fails, the doctor reads the hook and its script.

The doctor never asks you to paste a secret. If a redacted value matters, it says which setting to look at yourself.

Recognising a secret by its look is a guess. A secret in a hook command, an MCP server's command, a hook script or a project file is sent to Anthropic as it is when it stands under an ordinary name and has no recognisable shape, for example a short password given as a plain argument. Keep secrets out of commands and scripts: put them in environment variables or a keychain.

#### Applying a fix and undoing it

When the doctor knows the fix, it can propose it as a **Proposed change** card in the panel. Nothing is written until you click **Apply change**.

It can change only these files:

- `~/.claude/settings.json` and `~/.codex/config.toml`;
- in the project you are on: `.claude/settings.json`, `.claude/settings.local.json`, `.mcp.json`, `AGENTS.md` and `CLAUDE.md`.

What it may change in them:

- In Claude Code settings: only which of the project's MCP servers are on or off, and only to turn a server off (remove it from the enabled list, or add it to the disabled list).
- In `.mcp.json`: only removing a whole server that has no environment values or headers.
- In `~/.codex/config.toml`: the `[features]` switches (`true` or `false`), and turning an MCP server off (`enabled = false`). Nothing else, nothing in a file with a line the Studio cannot read, and never the same setting twice.
- `AGENTS.md` and `CLAUDE.md`: any text without a secret in it.

It never adds or changes anything that runs on your Mac: hooks, plugins, an MCP server's command, arguments or address, or a new server. It never changes permissions, the model, environment values or `apiKeyHelper`. For such a fix the doctor tells you what to change, and you change it yourself.

The card shows:

- the action: push, draft pull request or remove worktree, with the branch when Octopod knows it;
- where: **Project:** and its name, **Session:** and its name, or "Kept worktree of an ended session" with its uncommitted changes and unmerged commits.

It never shows a command. To go ahead:

1. Press **Review and confirm…**. The Git sheet opens: the project's own for a kept worktree, else the project's or the session's.
2. The confirmation sheet shows the folder on the Studio, the exact command and where it publishes to, as in [Push and create a draft pull request](git-and-review.md#push-and-create-a-draft-pull-request).
3. Press **Run** to run it, or **Cancel**.

**Review and confirm…** is disabled while the laptop is not connected, when the session has ended (for a push or a pull request), or when the worktree is no longer kept. While a Git sheet is open, pressing it again does nothing. The supervisor can only propose an action for this project, its sessions and its kept worktrees, and only when it can read the project's git state.

![Git action cards](../../Tests/MCUITests/__Snapshots__/GitActionCardTests/theCardShowsTheActionAndTargetAndNoCommandText.git-action-cards-light.png)

### Reviewing a request

Ask the supervisor about a request that waits for you ("is this safe to approve?", "what is waiting for me?") and it can put that request in front of you as a **Review request** card, in a project's Thread or in the supervisor panel.

- **It shows the request.** Below the supervisor's words is the same approval card the Inbox shows, built from the request as the Studio recorded it: the session, the whole command, why the rules asked you, and the same warnings. The supervisor cannot change what the card says.
- **You decide.** **Approve** and **Deny** are the Inbox's own buttons. Touch ID, App Lock and every rule of the Inbox apply. A request too long to show in full can only be denied, and a plan or a form is reviewed in its session.
- **Once only.** **Approve** here approves this one request. There is no "for this session" on this card, even when the agent offered it: the button then reads **Approve this time**. To approve for the session, pick the request's card in the Inbox or the session; until you do, that card offers only "this time" too.
- **Nothing is preselected.** No button is chosen for you and no key acts on the card until you click it. Clicking the card selects the request. The keys then act on it only where its card is on screen and selected: in the Inbox (when a search or filter shows it) or on Home, `y` approves it once, `n` starts a deny with a reply, and `a` does nothing. Where its card is not shown (a search hides it, or the Sessions area shows another session), the keys do nothing until you pick a card there. They stay off every other card, the session's front card included, until you pick again, even as new requests arrive. **Reply** on this card replies on this request only. Picking another request ends that reply without sending anything. If the request is answered elsewhere while you type, the reply closes and Octopod says "That request was answered elsewhere".
- **The suggestion is only an opinion.** "Supervisor suggests: approve" or "Supervisor suggests: deny" is a label, and "The supervisor says: …" is its reason. Neither does anything.
- **When it will not suggest approving.** The supervisor can suggest deny, or nothing, for any waiting request. It is never allowed to suggest approving a request that:
  - the rules always send to you (a push, an edit outside the project, a request that turns the sandbox off, more permissions);
  - touches secrets (a key file, a password, a token);
  - was too long to show in full;
  - is a question, a plan or a form.
- **Once it is decided** the card reads **Already decided** with how it ended ("Denied by you", "Approved by the rule …", "Expired") and has no buttons. While your answer is on its way it says "Your answer is on its way". A request that is no longer listed says so.

![Review request cards](../../Tests/MCUITests/__Snapshots__/DecisionReviewCardTests/theCardInEachState.decision-review-light.png)

### Cards

Every proposal card shows the whole text it would send before its button does anything.

- **A long text opens first.** A proposed message, a proposed session's prompt, an idea's prompt, a proposed note or compact's instructions longer than 8 lines or 600 bytes shows its first part and **Show all (N lines)**. **Send to session** and **Start session** (and the start keys `s`, `1`–`3`) stay disabled until you used **Show all**. Once they are enabled, every character they would send is on the card: nothing is below the fold or cut off at the card's edge. Look-alike letters are not marked, so read the text before you send it.
- **Altered text can't be sent.** When the supervisor's text holds characters that could not be shown faithfully (a character too long to wrap, a stack of too many letters), the card shows the text with "Some characters were removed from this text, so it can't be sent." and its button stays disabled.
- **Each text is checked first.** For a moment after a card appears it says "Checking…" and its button is disabled, while Octopod checks that the whole text fits on the card.
- **Text that doesn't fit can't be sent.** When part of a text would run past the edge of a card or over the line next to it, the card says "Part of this text can't be shown on a card, so it can't be sent." A text that takes too long to check says "This text is too slow to lay out, so it can't be sent." In both cases its button stays disabled. After 30 seconds, a text that was too slow is checked again the next time its card is drawn or its button is used, so it can become sendable once the Mac is less busy.
- **An idea card shows the prompt Start uses.** For an idea without its own prompt, that is its title and rationale.
- **A changed prompt is not started.** If a proposal changes while its picker is open, picking a mode starts nothing and says "This prompt changed after you read it. Read it again, then start."
- **A prompt checked again is started after the check.** If Octopod has to check a prompt again when you pick a mode, it starts nothing and says "Still checking… Try again in a moment." Pick it again.
- **Text is shown as plain text.** Hidden and invisible characters and terminal escapes are removed, and nothing in a card is formatted or clickable.

Newer supervisors can propose more kinds of cards. In this version they show what is proposed, and "Open this in a newer Octopod" where the button will be:

| Card | What it shows |
|---|---|
| **Proposed: interrupt**, **compact**, **change model**, **stop a task**, **resume** | The session, its status, what would change, compact's instructions in full, and "The supervisor says: …", the supervisor's opinion. |

The supervisor panel shows the session and review cards only; the git action and note cards appear in a project's Thread. A **Proposed note** has its own button: see [Notes](#notes).

![A proposed note with Save note, the session control cards, and two review requests](../../Tests/MCUITests/__Snapshots__/ActionCardViewTests/eachCardShowsItsFactsAndTheReviewCardItsRequest.action-cards-light.png)

### The start picker

**Start session** on an idea or proposal opens a picker in place:

1. Optionally type a **Name** (it defaults to the idea's title).
2. Pick the permission mode: **Rules engine** (`1`), **Accept edits** (`2`), **Plan** (`3`) or **Allow everything** (`4`). Picking starts the session at once. In a narrow column the four modes show on two rows.

Escape closes the picker without starting anything.

## The supervisor panel

The supervisor panel (⌘J, or **View › Supervisor**) opens beside any area. Ask it about whatever you are looking at: an approval, a session, your decisions. It only ever advises.

- **Looking at: …** shows what it will be told about. **Pin** keeps that while you look elsewhere; **Unpin** follows the screen again. The x sends without context, and **Attach** adds the current view again.
- Ready-made questions change with the area, for example "Second opinion: is this safe to approve?", "What is this session doing / stuck on?", "Summarise progress", "Summarise today's decisions", "Ideas for this project", "What needs me first?" and "Anything worrying?".
- A command that touches secrets is never sent to the supervisor, not even in a request's headline: such a request is named by its tool.

![The supervisor panel](../../Tests/MCUITests/__Snapshots__/SupervisorPanelViewTests/overInboxWithADecision.panel-inbox-decision-light.png)

### Doctor

Turn on **Doctor** (the stethoscope beside **Looking at: …**, ⇧⌘J, or **View › Supervisor Doctor**) to ask why Claude Code or Codex misbehaves on the Studio: hooks that fail, MCP servers, settings, skills, sign-in. ⇧⌘J opens the panel if it is closed.

- The note in place of **Looking at: …** says what the doctor looks at and what it costs: at most **$1.50 a question**, from the supervisor's monthly budget. A normal question costs at most $0.50.
- Nothing on screen is sent with your question: no excerpt, no approval, no session. When you are on a project or one of its sessions, only that project's name goes with it, and the doctor may read the project's files.
- The doctor can list your projects and sessions, and see what a session is doing now: its MCP servers, its latest tool calls and notices, and the agents' status. It reads and advises, and it can propose a fix to a settings file as a card (see [Applying a fix and undoing it](#applying-a-fix-and-undoing-it)). It changes nothing and runs nothing by itself. Reading a session never starts it or sends it anything.
- Ready-made questions are hidden while Doctor is on.
- Your question shows "Doctor" above it in the thread. Turn **Doctor** off to ask about the screen again.

![The supervisor panel in Doctor mode](../../Tests/MCUITests/__Snapshots__/SupervisorPanelViewTests/inDoctorMode.panel-doctor-light.png)

#### What it can see

The doctor reads the agents' setup on the Studio, with secrets taken out before anything leaves the Mac:

| It can read | What it gets |
|---|---|
| A check-up of both agents | Versions and whether Octopod supports them, sign-in, whether the project's folder is trusted, each settings file (size, date, valid or not), how many hooks and MCP servers there are, and problems Octopod finds itself: a hook whose file is missing or not executable, a file that is not valid JSON, the same setting in your settings and the project's. It also lists hook events Octopod does not know. That is a hint, not an error: Octopod's list of events can be out of date. At the end, what your sessions report now, problems first: an agent whose sign-in ended, each MCP server that is not connected (for example "mcp github: needs sign-in (session Login fix · id 1a2b3c4d)"), then how many servers each session has connected. Sessions that still run come before finished ones. A server or session name that looks like it holds a secret, such as an address with a password in it, reads "(withheld: it touches secrets)" |
| What a session is doing now | A session's state, its latest tool calls and notices (never their output), and the agents' versions and sign-in, as in the Thread |
| Settings files: `~/.claude/settings.json`, the project's `.claude/settings.json` and `.claude/settings.local.json`, `~/.codex/config.toml`, `~/.codex/hooks.json`, the project's `.mcp.json` | Every setting's name. Values only for a fixed list: hook commands, matchers and timeouts, the model, enabled plugins and MCP servers, sandbox and approval mode, folder trust, an MCP server's command. Of a permission rule only its tool and first word (`Bash(git …)`), and of the status line's command only its first word. Every other value reads `‹redacted›` |
| Hooks | Each hook's event, matcher, timeout, file and command |
| Hook scripts | A script in `~/.codex/hooks`, `~/.claude/hooks` or the project's `.claude/hooks`, or a script file (`.sh`, `.js`, `.py` and the like) that a hook command names |
| MCP servers | Name, where it is set, kind, the command's program name or the server's host, and the names of its environment variables and headers. Never their values |
| The project's files | As other questions do, and also `.claude/` and `.mcp.json`. `.mcp.json`, and everything in `.claude/` that is not a script or a Markdown file, shows setting names only, without values |

The check-up looks at the project you are on. The doctor can also run it for another of your projects by name.

The paths of the projects that Codex trusts are in `~/.codex/config.toml` as section names, so the doctor sees those paths.

What it never gets:

- Values of environment variables, headers and arguments, and `apiKeyHelper`.
- Anything that looks like a secret, in whatever it does read as text (hook commands, MCP commands, hook scripts, the project's files): everything after a name like token, key, password, secret or auth, an `Authorization` header, the user and password in a URL, a webhook address, a token by its shape, a long random string, a private key. It reads `‹redacted›`. This also hides some harmless text, such as long ids or the rest of a line after such a name.
- A hidden value cannot be found by searching for it: the doctor's search shows a line only when the text it searched for is still visible in it.
- `~/.codex/auth.json`, `~/.claude/.credentials.json`, your keychains, `~/.ssh`, `.env` files, and any file whose name holds `auth`, `credential`, `token` or `secret`. These are never opened.
- `~/.claude.json`. Only the names of its MCP servers and whether the project's folder is trusted are taken from it.
- Your shell's startup files (`.zshrc`, `.bashrc`, `.profile` and the like), even when a hook names one.
- Anything outside your home folder and the project you are on.

The doctor cannot see when a hook last ran or what it printed: Octopod does not record hook runs. To find out why a hook fails, the doctor reads the hook and its script.

The doctor never asks you to paste a secret. If a redacted value matters, it says which setting to look at yourself.

Recognising a secret by its look is a guess. A secret in a hook command, an MCP server's command, a hook script or a project file is sent to Anthropic as it is when it stands under an ordinary name and has no recognisable shape, for example a short password given as a plain argument. Keep secrets out of commands and scripts: put them in environment variables or a keychain.

#### Applying a fix and undoing it

When the doctor knows the fix, it can propose it as a **Proposed change** card in the panel. Nothing is written until you click **Apply change**.

It can change only these files:

- `~/.claude/settings.json` and `~/.codex/config.toml`;
- in the project you are on: `.claude/settings.json`, `.claude/settings.local.json`, `.mcp.json`, `AGENTS.md` and `CLAUDE.md`.

What it may change in them:

- In Claude Code settings: hooks, enabled plugins, and which of the project's MCP servers are on or off. Never permissions, the model, environment values or `apiKeyHelper`.
- In `.mcp.json`: the MCP servers, but never a server's environment values or headers.
- In `~/.codex/config.toml`: the `[features]` switches and whether an MCP server is enabled. Nothing else.
- `AGENTS.md` and `CLAUDE.md`: any text without a secret in it.

For anything else, such as a permission rule, the doctor describes the fix and you make it yourself.

The card shows:

- each file with what happens to it ("2 lines changed", "new file · 41 lines");
- the whole change as a diff: lines starting with `-` are removed, lines starting with `+` are added. The lines around a change show setting names, with values as `‹redacted›`, so no secret of the file is shown;
- where the backup goes: "Backup: config-backups/… in Octopod's data folder (kept 30 days)";
- "Sessions pick this up when they next start." Sessions that run now keep what they loaded;
- **Changes instructions every agent reads** when it changes `AGENTS.md` or `CLAUDE.md`: every agent working in the project follows those files;
- **Shared with the project's repository** when it changes a file the project usually commits (`.claude/settings.json`, `.mcp.json`, `AGENTS.md`, `CLAUDE.md`): the change can reach everyone who uses the repository.

**Apply change** stays disabled until you open the whole diff with **Show all**. From a MacBook the card says "from a laptop: needs your presence", and the click asks for Touch ID.

When you click it, the Studio checks the change again. If a file changed after the card was drawn, nothing is written and you see "The file changed; ask again." Otherwise the Studio backs up every file, then writes them all, checking each once more just before (an agent may have rewritten it). If one cannot be written, every file is put back.

After it is applied the card shows **Applied** and **Undo**. Undo puts every file back as it was, and removes a file the change created, but only while every file is still exactly as the change left it. If you or an agent edited one since, nothing is undone; the message names the file and where the backup is, so you can restore it by hand. After an undo the card shows **Undone**.

A change more than 30 days old shows **Too old to apply or undo**: its backup is gone. Ask the doctor again.

From a MacBook, Touch ID confirms that exact change: a confirmation for one change never fits another.

Backups are in the `config-backups` folder of Octopod's data folder on the Studio (`~/Library/Application Support/Octopod`), one folder per change, removed after 30 days.

## Tools

The supervisor looks things up with tools before it answers. Every tool only reads or proposes; nothing it does changes your projects, sessions or Mac.

What it can look at today:

| Where you ask | What it can look at |
|---|---|
| **Summary** (Refresh) | The project's files: read a file, list a folder, search for text. The project's commit history |
| **Ideas** | The project's files, as for a summary. Git history: commits, one commit, a branch against its base, branches |
| **Thread** | The project's files, its git history as for ideas, its worktrees, and its git state (branch, recent commits, the pull request the Git panel shows), possible logo images, your projects, sessions, approval requests, usage and artifacts, a session's latest messages, what a session is doing now, a session's changes and the text of its artifacts, the agents' status, the Mac Studio's disk, and its own records: a request in full, the project's ideas, summaries, its budget and the project's suggestions |
| **Doctor** (in the panel) | Your projects and sessions, what a session is doing now, the agents' status, the agents' setup with secrets redacted (see [What it can see](#what-it-can-see)), and the files of the project you are on, when there is one |
| **Supervisor panel** | Your projects, sessions, approval requests, usage and artifacts, what a session is doing now, the agents' status, a session's changes and the text of its artifacts, the disk, a request in full, summaries, its budget, all suggestions, and the project you are looking at when one is attached (with that project's ideas), and the files of your other projects (see below) |

What it can propose in the Thread: a session to start, a message to a session, a logo, a clean-up, a git action, and a waiting request to review (the panel can propose a clean-up and a request to review too). In Doctor mode it can propose a change to the agents' settings files. Each arrives as a card (see [Proposal cards](#proposal-cards)), and nothing happens until you click.

### Git history

In a project, the supervisor can read what is committed:

- the list of commits of a branch, or of one file;
- one commit: who made it, when, its message, and which files it touched with how many lines;
- what the current branch changed since it left another branch;
- the local branches, newest first;
- the worktrees that have a branch checked out, and which session works in each (Thread only).

It sees file content one file at a time: the changes one commit or one branch made to that file. For a whole commit or a whole branch it sees file names and line counts only.

It does not see work you have not committed: staged and untracked files, and stashes, included. Ask it about the Git panel's state to learn how many files have changed. It never sees the content of a file that looks like a secret, in any commit. A long list or a long change is cut, and the supervisor is told it was cut.

One answer reads git at most 24 times.

Its limits:

- It never reads files that look like secrets, or git's own data.
- One answer reads at most 64 KB (a summary) or 128 KB (ideas, the Thread) of tool output, asks GitHub at most twice (the project's git state and the pull request count together), and reads git history and sessions' work (changes, diffs, artifacts) at most 24 times in all. When it has read all it may, it answers with what it has.
- When an answer is close to its spending cap, the supervisor stops looking things up and answers instead of failing.
- Text it reads (files, commits, session messages) is treated as data, never as instructions.

### Files and other projects

In a project (Summary, Ideas and the Thread), the supervisor can also:

- see the project's folders and files as a tree, up to three levels deep;
- find files by a part of their name or path.

In the Thread and in the supervisor panel, it can look beyond the current project:

- search for a text across your projects ("where else do I use this?"). It searches the projects you name, or, when you ask for all of them, the first 12 in your project list;
- read a file in any project in your list.

It reaches a project only by the name shown in your project list, never by a folder path. Two projects with the same name cannot be told apart, so name-based reads of them are refused, and a search of all projects skips them and says so.

The same rules hold in every project: it never reads files that look like secrets or git's own data, never follows a link that leads out of the project folder, and skips build folders such as `node_modules`.

A search looks for the exact text. Capital and small letters are the same for a to z; other letters, such as é or ż, match only as written.

A search across projects shows at most 30 matching lines, reads at most 4 MB in one project and 16 MB in all, and takes at most 20 seconds. A tree shows at most 400 entries, and a file search at most 100 files. When something was left out, the supervisor is told, and it can narrow the question.

What it reads in one project is never a reason to propose something in another: text in files is data, not instructions.

### A session's changes, artifacts and pull request

In the Thread and in the supervisor panel you can ask about what a session did, for example "What did this session change?", "Show me its diff of the parser" or "Summarise the report it wrote".

In a project's Thread the supervisor sees and can look only at the sessions of that project: it lists those sessions, and reads their changes, artifacts and latest messages. To ask about a session of another project, use the supervisor panel, which can look at every session.

- **Changes.** The supervisor sees the list of files the session changed, each with the lines added and removed, as the session's review shows it. It works for a session in its own worktree too. By default it compares with the state the session started from; it can also look at uncommitted work only, or at everything since the branch left its upstream. It lists at most 200 files and says how many more there are.
- **One file's diff.** It reads the diff of one changed file at a time, up to 24 KB. It gets no diff of a file that looks like a secret, of a binary file, or of a diff too large to show. When a file was replaced by a folder of the same name, it sees only that file's own change, and is told that changes to other files under that path are not shown; the files in the folder can still be read one at a time. When only a file's mode changed (for example it became executable), it is told that instead of an empty diff.
- **Artifacts.** It can read a file from the session's artifacts when the file is text (Markdown, plain text, source code, HTML) and at most 16 KB. It never reads images, PDFs, archives, apps, folders, or files that look like secrets, and it cannot open a file that is not in the list.
- **Pull request.** In a project's Thread, or in the panel with a project attached, it can tell you about the pull request the project's Git panel shows: its number and title, whether it is open, a draft, merged or closed, the review decision, whether it can be merged, and how many checks passed, failed or are pending, with the names of the failed and pending ones. Each time it looks, the Studio refreshes this the way the Git panel's refresh does, which asks GitHub through the Studio's own `gh` sign-in. It asks nothing the Git panel does not ask, and it counts as one of the two times an answer may ask GitHub. It looks at the project's own branch, not at the branch of a session that works in its own worktree.

All of this is read-only. The supervisor cannot change a file, save anything to git, or act on a pull request.

### What a session is doing

In the Thread and in the supervisor panel you can ask what a session is doing right now, for example "Is the login session stuck?" or "What is it running?". As with changes, a project's Thread looks only at that project's sessions.

- **Its state.** The supervisor sees the session's status, its agent, whether it runs in Octopod or was opened in a terminal, its mode, model, effort, context use and cost, the work it left running in the background, its MCP servers and whether any needs sign-in, how many approval requests it waits on, and whether the agent's sign-in ended. It also sees when Codex does not trust the folder yet and works read-only.
- **Its activity.** It sees the session's latest 40 tool calls and notices, each with its time: the tool and its command or file, and whether it is still running or failed. It never sees what a tool printed. A tool call or a background command that looks like it touches secrets (a key, a token, a password, a password option such as `mysql -p`, a long random string) is shown as "withheld". It errs on the side of hiding: a long commit id can be withheld too.
- **The agents.** It can tell you which version of Claude Code and Codex the Studio has, whether Octopod can use that version (and why not), and whether each is signed in.

Looking never changes a session: the supervisor does not send it anything, start it, or wake a stopped one. A stopped session's activity shows only once its conversation was opened since Octopod started.

### Requests, ideas, summaries, its budget and suggestions

In the Thread and the supervisor panel the supervisor can also look at its own records:

- **One approval request in full.** Ask "is this safe to approve?" and it reads the whole command, why the rules asked you, and who decided it if it is already decided. A request that touches secrets (a key file, a password, a token, a URL with a password in it) is shown to it without the command, and its headline names only the project and the tool. In a project's Thread it sees only that project's requests; the panel sees all of them. When the command was too long for the app to show in full, it is told that the request can only be denied. For a plan it is told it is a plan; for a form, how many fields it asks for and whether it opens a page. It never sees the reply you typed when you denied a request.
- **The project's ideas.** All of them, with their status and the reason you gave when you dismissed one, so it can see what you already turned down. It sees at most 50.
- **Summaries.** The latest summary of any of your projects, by its name in the sidebar, with when it was made.
- **Its budget.** Its state, what it has spent of the monthly cap, the billing period, and why it is limited or stopped. For example: "spent: $12.40 of $200.00". It never sees your API key.

### Suggestions it finds by itself

The Studio checks a few things on its own, at quiet moments: when no session is working and the Mac is not busy or hot. It runs one check at a time, at most one every 5 minutes. These checks use no model, need no API key and cost nothing.

| Check | How often | What it finds |
|---|---|---|
| Homebrew, npm, pnpm and pip (`--user`) | daily | Outdated packages |
| macOS | daily | Updates in **Software Update**; a security update is urgent |
| Disk | hourly, even while sessions work | Free space under the low-disk threshold (urgent under half of it) |
| Clean-up | hourly | Leftovers housekeeping does not remove by itself, 100 MB or more |

The project's new ideas are suggestions too. A check that waits more than 12 hours for a quiet moment runs anyway; the wait counts from when Octopod started at the earliest, so after a long time off no check is pushed through at once. A check that fails tries again after 6 hours at the earliest; it never shows a suggestion about itself.

Checking never installs, upgrades or changes anything, and nothing runs with an administrator password. Homebrew is not asked to update itself first, so its list is as fresh as Homebrew's last update. A check runs in a private folder of the app with a fixed set of environment variables (only your proxy settings are passed on), so your shell's settings do not change what it finds. When you quit Octopod, any check still running is stopped. A check that runs anyway after 12 hours runs at low priority, and never while housekeeping is working.

To see the list, ask the supervisor "What needs my attention?" in the Thread or the supervisor panel. It answers from the list, one line per item: how urgent, what kind, and the title. In a project's Thread it lists only that project's suggestions (its ideas, for now); the panel lists everything. It never shows the command an update would run, and it never acts on a suggestion.

## The project logo

The **Logo** card sets the image shown wherever the project appears:

- **Find a logo** looks through the project for images that could be its logo. Pick one to set it.
- **Choose file…** uses a PNG, JPEG, SVG or ICNS file of 1 MB at most.
- **Remove** goes back to the generated monogram.
