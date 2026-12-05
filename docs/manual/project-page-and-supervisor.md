# The project page and the supervisor

## The project page

Each project has a page with its sessions, git state, a summary, notes, ideas and a chat thread with the supervisor.

**Open it** in any of these ways:

- click the project in the sidebar's **Projects** list, or on Home's **Projects** card;
- press `p` on a selected card (Inbox or Home) or session (Sessions);
- press **Project…** in a session's Git panel.

**Leave it** with **Back** or Escape. You return to the area you were in.

![A project page](../../Tests/MCUITests/__Snapshots__/ProjectPageViewTests/populated.project-light.png)

The header shows the project's name, its path and a supervisor chip: **Supervisor · Active**, **Supervisor · Limited · $X of $Y** (amber), **Supervisor · Stopped**, or **Supervisor · Not configured** with **Set up in Settings**. Beside **Back**, **MCP servers** opens the project's MCP servers (see [MCP servers](mcp-servers.md)).

The left column holds:

- **Logo**: see [The project logo](#the-project-logo).
- **Git**: the project's branch and pull request (see [Git, worktrees and change review](git-and-review.md)). For a folder without git: "Not a git repository: the Git panel, Review changes and separate worktrees need one."
- **Sessions**: the project's sessions. **Open** watches one live. Each row also has **Review changes (N)**, the artifacts button and the ports chip.
- **Summary**: the supervisor's summary of the project, with "As of COMMIT · 5m ago". **Refresh** asks for a new one.

The right column holds the project's **Notes**, its **Goals** (see [Goals and plans](#goals-and-plans)), the supervisor's **Ideas** and the **Thread**. While the supervisor works on the project, "Supervisor is working…" shows beside **Ideas**. If its last run failed, "Last run failed:" and the reason show there instead, until the next run starts.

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
- **Save a proposed note.** When you ask the supervisor in the Thread to remember something, it answers with a **Proposed note** card. Nothing is saved until you press **Save note**; on a laptop, Touch ID (or your password) confirms exactly that note, as it does for retiring one. A long note opens with **Show all** first. While the Studio saves it, the card shows **Saving…**; once the note is saved, **Saved**.
- **Delete a note** with its trash button. It leaves the list once the Studio has deleted it.
- **On a laptop**, adding and deleting a note ask for Touch ID (or your password) for exactly that note. If you cancel, nothing is sent.
- **Limits.** A project keeps at most 20 notes, of at most 500 bytes each. The list shows how many it has ("3 of 20"). With 20 notes, the field and the cards say "20 notes is the limit": delete one first. A note that is already saved, ignoring case and spacing, can't be saved twice. A note that looks like a password, token or key is refused: "that looks like a secret".
- **Where they live.** Notes stay on the Studio, in Octopod's own store. The laptop shows the Studio's notes and can add and delete them; nothing is kept on the laptop. Notes are sent to the supervisor's API with each run of the project, so never put a secret in one.
- A note is one line: line breaks become spaces.
- A **Proposed note** marked **Global** is meant for every project. With a current Studio, **Save note** saves it for every project, with its kind and reason. An older Studio shows it but can't save it.
- The supervisor may propose to **retire** or **replace** a saved note that is wrong or old: see [Proposal cards](#proposal-cards).

## Goals and plans

A **goal** is one line of what you want done in the project, such as "Ship the login" or "Cut cold start under a second". Its **plan** is a list of steps. The **Goals** board on the project page shows each goal of the project with its steps. It appears only with a Studio that serves it.

![The goals board](../../Tests/MCUITests/__Snapshots__/SupervisorCardTests/theBoardShowsGoalsStepsAndTheNextStep.goals-board-light.png)

- **A goal row** shows its title, **Follow** or **Following**, and how many steps are done ("2 / 5"). A paused goal says **Paused**.
- **A step row** shows its number, title, workflow (implement, review, research and so on) and status:
  - **to do**, or **next** for the first step whose steps before it are done;
  - **brief proposed** while a proposal for it waits in the Thread;
  - **running**, **needs you** or **failed**, from the session started for it;
  - **done**, when you marked it or its session finished with nothing left to review;
  - **skipped**.
  The supervisor never sets a status: it comes from the step's session, or from you.
- **You edit directly.** **New goal** adds one: type its title and press Return (Escape cancels). Click a row, then use the keys: `n` new goal, `e` edit the goal's title, `x` done (again: to do), `f` follow, ⌫ remove, ⌥↑/⌥↓ move an open goal up or down (done goals stay where they are), ← / → (or the chevron) fold or unfold its steps, `j`/`k` move, Escape leaves. A folded goal stays folded while the page is open. Moving goals needs a current Studio. See [Keyboard shortcuts](keyboard-shortcuts.md#goals-board).
- **Edits show at once.** If the Studio refuses one, that edit goes back to what the Studio has, and a message says why. If the connection drops, edits not yet confirmed are dropped and the board shows the Studio's state when it is back.
- **Removing a goal** (⌫ on a goal's row) hides it with "Goal removed" and **Undo**; it is removed on the Studio when the message goes. ⌫ on a step does nothing.
- **Return on a step** opens its brief: the keyboard moves to its **Proposed session** card in the Thread, and Escape there brings you back to the board. When there is none, Octopod sends "Write the brief for step N" to the Thread for you, and the supervisor answers with a card. Return on a step that has a session opens that session.
- **The supervisor writes plans only as proposals.** Ask it for a plan in the Thread; it answers with a **Proposed goal** or **Proposed plan** card. The board changes only when you press **Save plan**; on a laptop, Touch ID confirms exactly that plan, since a plan changes what a goal's grant may start.
- A goal of no project shows on the [Supervisor page](#the-supervisor-page), not on a project page; Return on its step asks in the supervisor panel.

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

**Open Idea** on an idea's row in **Suggestions** (Home or the Supervisor page) opens this page on that idea: its card scrolls into view with an accent outline, its rationale shows in full, and the keyboard is on it. The outline goes when you move the keyboard to another idea card or start a discussion. If the idea arrives after you moved to another field or list, the keyboard stays where you put it. See [Suggestions](suggestions.md#each-row).

### Ideas the supervisor has by itself

The supervisor also proposes ideas without being asked, so you find a few fresh ones on the project page and in the suggestions.

- **When.** At most once a day for each project, and only for a project that is active (a session or a commit in the last 7 days) and has new commits since the supervisor last had ideas for it by itself. It waits for a quiet moment (no session working, the Mac not busy or hot) and works on one project at a time. If you pressed **Ask for ideas** in the last day, it waits.
- **What it costs.** It uses the cheaper Haiku model, at most $0.30 a run and at most 3 ideas. All of it together spends at most $1.50 a day (about $45 a month), counted in **This period** like everything else. It stops once spending passes **Warn at**.
- **If a run fails**, it tries again the next day. If one could not finish cleanly, **This period** in Settings says "Scheduled ideas are paused: a scheduled run did not finish cleanly. Restarting Octopod clears it."
- **What it does.** Only proposes. Its ideas look like the ones you ask for and wait for you; nothing starts until you click.
- **Turning it off.** Turn off **Suggest ideas on a schedule** in Settings › Supervisor (it is on by default). A run already working stops before its next step. Ideas you ask for with **Ask for ideas** still work. It also stops when **Run the supervisor** is off or no key is stored.
- **Muting.** If you mute ideas in the suggestions (**Don't suggest any ideas**), the supervisor has no ideas by itself at all, and spends nothing on them. **Don't suggest ideas for this project** on one of a project's ideas stops them for that project only, and snoozing one of its ideas pauses them while the snooze lasts. Both are on the idea's row in Home's **Suggestions**, not on the project page. See [Suggestions](suggestions.md).

## Thread

The Thread is a chat with the supervisor about this project: "Ask the supervisor anything about this project, or Discuss an idea." Type in **Ask the supervisor about this project…** and press **Send** (Return). A message can be 16 KB at most.

When the supervisor is stopped for the month, the composer says so and sends nothing.

### Answers as they are written

The supervisor's answer shows while it is written, below your message, with a line such as "Read file…" while it reads something. The finished answer then takes its place, with its formatting and cards. This works the same in the supervisor panel.

Links in the supervisor's answers and summaries are never clickable. A link shows as its words with the address beside it in brackets, as plain text you can select and copy: open it yourself only if you trust it. Images show as **[image: …]** and are never loaded.

- **If the link drops** while you wait for an answer, the wait ends: once the link is back you can send again or start a new conversation. What you had typed stays. Esc with nothing to stop is answered by the Studio at once.
- **Esc** while it answers your message stops it (the hint under the answer shows the key). What it had written goes away at once, and the keyboard stays in the composer, so you can type the next message. Esc only stops the answer to a message: a summary, ideas, a briefing or a followed goal's check is never stopped from the composer. With nothing to stop, Esc does what it did before.
- **New conversation** (the pencil-on-square button beside **Thread**, and in the panel's header) starts the thread afresh. Earlier messages are no longer shown or sent to the supervisor, which makes its answers quicker and cheaper; your notes, goals and plans stay. The button is off while the supervisor answers.
- Answers the supervisor writes by itself (summaries, ideas, briefings, followed goals) do not stream.
- An answer that stops arriving for 30 seconds, or takes more than 5 minutes, ends with an error. It is counted as if it had written its whole answer, never more than the most that request could cost, because the API does not say how much it had written. When the API is busy, the supervisor waits a minute or more before it tries again, as it does for a whole answer.
- With an older Studio or laptop you see the whole answer at the end, and neither Esc nor **New conversation** is offered.

### Proposal cards

The supervisor can't act, but it can propose. A proposal appears in the Thread as a card, and nothing happens until you click.

| Card | What you can do |
|---|---|
| **Proposed session** | **Start session** opens the start picker. **Dismiss** means it is never started. |
| **Proposed message** | **Send to session** sends the text to that session, as if you typed it there. It then reads **Sent**. |
| **Proposed logo** | "Pick one to set it as this project’s logo." It then reads **Logo set**. |
| **Proposed clean-up** | See [Housekeeping](health-and-housekeeping.md#housekeeping). |
| **Proposed git action** | **Review and confirm…** opens the Git sheet and shows the exact command. Nothing runs until you press **Run** there. See [A git action](#a-git-action). |
| **Proposed: interrupt**, **compact**, **change model**, **stop a task**, **resume** | One button that does that to the session, once. See [Interrupt, compact, model, stop a task, resume](#interrupt-compact-model-stop-a-task-resume). |
| **Review request** | The approval card from the Inbox, with the supervisor's suggestion beside it. **Approve** or **Deny** there, as in the Inbox. See [Reviewing a request](#reviewing-a-request). |
| **Proposed goal** / **Proposed plan** | Every step of a plan, with its workflow and the steps it waits for ("after 1, 2"). For a goal you have, the card first reads that goal ("Reading the goal's current plan, so the changes can be shown…"); **Save plan** waits for it. For a goal you have, each step says **New**, **Changed** or **Was N** (moved), and the steps it leaves out show struck through as **Removed**. **Save plan** saves it to the board. A plan of more than 8 steps shows **Show all (N)** first. If the goal changed since, the card says **Out of date: ask the Supervisor again**. |
| **Proposed session** | A session in full: its workflow, how its prompt opens (a skill such as `/superpowers:writing-plans`, or **plain prompt**), the agent, model, effort, mode (plan or rules, never more) and where it works (**own worktree** or **same checkout**), then the whole prompt. **Start session** starts exactly that, at once. **Edit before starting…** opens the start sheet first (below). It then reads **Started**, and its step on the board shows the session. |
| **Proposed sessions · N** | Two to four sessions for steps that do not wait for each other, one row each with its tick and its own **Show all**. **Start selected (n)** starts the ticked rows, each as its own session, after one Touch ID for all of them. |
| **Retire a note** / **Replace a note** | The saved note beside its replacement (if any), with the supervisor's reason. **Retire note** or **Replace note** changes it. A note this page does not show ("This note is not shown here. Open its project to retire it.") can't be changed from here. |

What happens to these four cards, and to a **Proposed note** from a current Studio:

- **Each acts once.** The click asks the Studio to carry out what it stored; the card's text is never what is sent. While the Studio answers, the button is disabled. Then the card reads **Saved to the board**, **Started**, **Retired**, **Replaced** or **Saved**; **Dismiss** reads **Dismissed**. If what it proposed no longer holds (the plan changed, the step was started, the note is gone), it reads **Out of date: ask the Supervisor again**.
- **On a laptop**, **Start session** asks for Touch ID (or your password) for exactly that brief, and **Start selected (n)** asks once for exactly the ticked briefs, in their order. Declining starts nothing.
- **The start sheet.** **Edit before starting…** (enabled once the whole prompt is shown) opens a sheet with the brief filled in. You can change its title, its prompt, its mode (**Plan** or **Rules engine**) and where it works (**Own worktree** or **Same checkout**); its workflow, step, agent, model and effort stay as proposed. **Start session** (⌘↩) starts it. Unchanged ("Unchanged: starts as proposed."), it starts as the card would. Changed ("Edited: the Studio checks it before it starts."), the Studio first checks your version by the same rules as the supervisor's and keeps it, then that version starts, and Touch ID is for that version. If the Studio refuses it, a message says why and nothing starts. **Cancel** (Escape) closes the sheet. While the Studio checks your version the sheet says "The Studio is checking your version…" and waits; if it refuses, your text stays and the reason shows (for example "an edited brief keeps its agent, model and effort"). An edited brief keeps the skill its prompt opened with, and cannot hold hidden characters. An older Studio has no sheet.
- **Without a link** to the Studio a card reads **Waiting for the Studio** and does nothing. An older Studio's card reads "Open this in a newer Octopod".
- **Keys.** ⌥↑ in the composer moves the keyboard to the newest card, Return presses its button and `x` dismisses it; see [Keyboard shortcuts](keyboard-shortcuts.md#supervisor-cards). A card never takes the keyboard by itself.

![A plan to save, and a plan with its changes](../../Tests/MCUITests/__Snapshots__/SupervisorCardTests/thePlanCardsShowEveryStepOrTheDifference.plan-cards-light.png)

![Proposed sessions](../../Tests/MCUITests/__Snapshots__/SupervisorCardTests/aBriefCardShowsTheHostsFacts.brief-cards-light.png)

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

### Interrupt, compact, model, stop a task, resume

Ask the supervisor to stop a session, to compact it, to switch its model or effort, to stop one of its background tasks, or to resume a session the Studio's restart interrupted, and it proposes it as a card, in a project's Thread or in the supervisor panel. It proposes these only when you ask, and only after looking at what the session is doing now.

| Card | What it shows | The button | Ready while |
|---|---|---|---|
| **Proposed: interrupt** | The session and its status (not how long it has been working) | **Interrupt session** | the session is working or waiting on you |
| **Proposed: compact** | The session, how full its context is, and the instructions for the summary in full | **Compact** | the session runs in Octopod (not in a terminal) |
| **Proposed: change model** | The session, and its model and effort now → proposed | **Change model** | the session lists that model and effort and can change now |
| **Proposed: stop a task** | The session, and the task's kind and summary as the session reports them | **Stop task** | the session still lists that task |
| **Proposed: resume** | The session, "Interrupted", and when it was last active | **Resume session** | the session is still interrupted |

- **The button does what the session's own control does.** Interrupt is the session's Interrupt, Compact is the palette's compact, Change model is the composer's model menu, Stop task is Stop in its background work, and Resume session is Resume. Every check applies as there. None of these asks for Touch ID.
- **Each card works once.** After you press it, the card reads **Sent** and its button is gone, on every Mac connected to the Studio and after Octopod restarts.
- **It checks again when you press it.** When the session is no longer in that state, the card says why instead of showing its button, and nothing is sent. For example: "The session is not working any more.", "That task has finished.", "The session is open in a terminal.", "The session has ended." When the session already runs the proposed model, it reads "Already on this model."
- **Long instructions open first.** Compact's instructions longer than 8 lines or 600 bytes show **Show all**; **Compact** stays disabled until you used it.
- **What you read is Octopod's.** The session's name, status, model and task come from what the Studio reports, not from the supervisor. "The supervisor says: …" is its reason, an opinion.
- The supervisor can't propose to end a session or to change its permission mode, and a session open in a terminal gets no proposal.

![Session control cards](../../Tests/MCUITests/__Snapshots__/SessionControlCardTests/theCardInEachState.session-control-light.png)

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

  Octopod checks this again on the request as your Mac knows it. If the supervisor suggested approving one of these anyway, the card shows no suggestion and says "The supervisor suggested approving this, but it needs your own judgement, so the suggestion is not shown." A request that is no longer waiting shows no "approve" either.
- **Once it is decided** the card reads **Already decided** with how it ended ("Denied by you", "Approved by the rule …", "Expired") and has no buttons. While your answer is on its way it says "Your answer is on its way". A request that is no longer listed says so.

![Review request cards](../../Tests/MCUITests/__Snapshots__/DecisionReviewCardTests/theCardInEachState.decision-review-light.png)

### Cards

Every proposal card shows the whole text it would send before its button does anything.

- **A long text opens first.** A proposed message, a proposed session's prompt, an idea's prompt, a proposed note or compact's instructions longer than 8 lines or 600 bytes shows its first part and **Show all (N lines)**. **Send to session**, **Start session**, **Save note** and **Compact** (and the start keys `s`, `1`–`3`) stay disabled until you used **Show all**. Once they are enabled, every character they would send is on the card: nothing is below the fold or cut off at the card's edge. Look-alike letters are not marked, so read the text before you send it.
- **Altered text can't be sent.** When the supervisor's text holds characters that could not be shown faithfully (a character too long to wrap, a stack of too many letters), the card shows the text with "Some characters were removed from this text, so it can't be sent." and its button stays disabled.
- **Each text is checked first.** For a moment after a card appears it says "Checking…" and its button is disabled, while Octopod checks that the whole text fits on the card.
- **Text that doesn't fit can't be sent.** When part of a text would run past the edge of a card or over the line next to it, the card says "Part of this text can't be shown on a card, so it can't be sent." A text that takes too long to check says "This text is too slow to lay out, so it can't be sent." In both cases its button stays disabled. After 30 seconds, a text that was too slow is checked again the next time its card is drawn or its button is used, so it can become sendable once the Mac is less busy.
- **An idea card shows the prompt Start uses.** For an idea without its own prompt, that is its title and rationale.
- **A changed prompt is not started.** If a proposal changes while its picker is open, picking a mode starts nothing and says "This prompt changed after you read it. Read it again, then start."
- **A prompt checked again is started after the check.** If Octopod has to check a prompt again when you pick a mode, it starts nothing and says "Still checking… Try again in a moment." Pick it again.
- **Text is shown as plain text.** Hidden and invisible characters and terminal escapes are removed, and nothing in a card is formatted or clickable.

The supervisor panel shows the clean-up, session control, review, plan, note and retire cards, and in Doctor mode the hook test and change cards; the git action and session cards appear only in a project's Thread. In the panel the supervisor proposes only global notes. A **Proposed note** has its own button: see [Notes](#notes).

![A proposed note with Save note, the session control cards with their buttons, and two review requests](../../Tests/MCUITests/__Snapshots__/ActionCardViewTests/eachCardShowsItsFactsAndTheReviewCardItsRequest.action-cards-light.png)

### The start picker

**Start session** on an idea or proposal opens a picker in place:

1. Optionally type a **Name** (it defaults to the idea's title).
2. Pick the permission mode: **Rules engine** (`1`), **Accept edits** (`2`), **Plan** (`3`) or **Allow everything** (`4`). Picking starts the session at once. In a narrow column the four modes show on two rows.

Escape closes the picker without starting anything.

## The Supervisor page

The **Supervisor** area (⌘4, or **Go › Supervisor**) is the supervisor's own page, for every project at once. ⌘4 puts the keyboard in its message field. Nothing on the page takes the keyboard by itself afterwards: new messages, cards and suggestions only appear.

![The Supervisor page on a wide window](../../Tests/MCUITests/__Snapshots__/SupervisorPageLayoutTests/thePageIsDrawnAtAStudiosAndALaptopsWidth.supervisor-layout-1700-3-goals-light.png)

The page has three columns, left to right: **Goals** or **Memory** (narrow), the supervisor's thread (the widest) and **Suggestions**. The title, the number of open goals, the search field and **New session** sit above them.

- **Goals** shows the goals of every project with their plans, as on a project page (see [Goals and plans](#goals-and-plans)), and also the goals of no project. Return on a step of a project's goal opens that project's page and asks there for the step's brief, or moves to its open **Proposed session** card. Return on a step of a goal of no project asks in the supervisor's thread on this page.
- **Memory** lists what the supervisor remembers: see [Memory](#memory).
- **The thread** in the middle is the supervisor panel's, docked. On a wide window its messages and message field stay at a readable width, centred in the column. It is the same messages, cards and Doctor switch. Its **Looking at** chip reads **Supervisor · N open goals** on Goals and **Memory · N notes** on Memory; a message sent from it carries the open goals, or the notes the Memory tab lists. ⌘J moves the keyboard into it and out again; Escape leaves it.
- **Suggestions** is the same feed as on Home, with the same keys and two-finger swipes (see [Swiping a row](suggestions.md#swiping-a-row)).
- With no open goal, **Goals** says only "No open goals" beside **New goal**. Long goal and step titles wrap in the narrow column; **Follow** sits under the goal's title.
- With a Studio that has no goals board, the first column says so; the thread and the suggestions work as usual.

### Showing and hiding the columns

- The **Goals** (or **Memory**) button under the page's title, or ⌃⌘G (**View › Show or Hide Goals Column**), hides the first column and gives the thread its width. The page remembers this the next time Octopod starts.
- On a narrower window (a laptop's) the first column is hidden by itself. The same button or ⌃⌘G shows it over the thread's left edge, without moving the thread; press it again to put it away.
- On a narrow window (under about 1 000 points for the page) **Suggestions** is hidden too, and a **Suggestions** button appears beside **Goals**. It, or ⌃⌘U, shows the suggestions over the thread's right edge.
- A column shown over the thread ends above the message field, so it never covers what you type. Escape puts away the one shown last (also from the message field, before Escape's usual effect there); a click on the thread or in the message field puts both away. Leaving the page and coming back puts them away too.
- **Goals**, **New goal**, **Memory** and **Today's briefing** in ⌘K show their column first (over the thread on a narrow window; on a wide one a hidden **Goals** column comes back), then give it the keyboard.
- A goal's title or a note you are typing stays when its column hides and is there again when it comes back; an empty title or an unchanged note is just put away.
- **View › Show or Hide Goals Column** works only on the Supervisor page, and **Show or Hide Suggestions** only when the window is too narrow for the suggestions' column; elsewhere they are dimmed. The keyboard shortcuts list shows the goals' and memory's keys only while their column is on screen.
- A column never takes the keyboard with it: if its list or field had the keyboard when it went, the keyboard moves to the thread's message field.
- The **Goals** column slides in and out like the session list: the thread's edge follows it, and the thread's messages keep their line breaks until it stops, then rewrap once. Resizing the window switches it without sliding. With **Reduce motion** on in System Settings it simply appears or goes.

![The Supervisor page on a laptop](../../Tests/MCUITests/__Snapshots__/SupervisorPageLayoutTests/thePageIsDrawnAtAStudiosAndALaptopsWidth.supervisor-layout-1100-3-goals-light.png)

![A narrow window with goals and suggestions shown over the thread](../../Tests/MCUITests/__Snapshots__/SupervisorPageLayoutTests/aNarrowPageIsDrawnWithItsColumnsOverTheThread.supervisor-layout-900-overlays-light.png)

## Memory

The **Memory** tab of the Supervisor page lists every note the supervisor is shown: the global ones first, then each project's. Each note shows its kind (**Fact**, **Preference** or **Decision**), its project or **Global**, its text and a decision's reason. A selected note lists its keys on a line under its text.

![Memory](../../Tests/MCUITests/__Snapshots__/MemoryViewTests/theMemoryViewIsDrawn.memory-view-light.png)

- **Filter** with the two chips: a kind (**All kinds**, **Fact**, **Preference**, **Decision**) and a scope (**Every scope**, **Global**, or one project). The filters work on this Mac; nothing is asked of the Studio.
- **check** marks a note nobody confirmed for 90 days. Click it and press Return to confirm it still holds; the supervisor stops calling it "unconfirmed".
- **Edit** a note: click it, then `e` (or Return on a note without **check**). Return saves the new text, which also confirms the note; Escape keeps it as it was. A note shown with hidden characters can't be edited from its text.
- **Delete** a note: click it, then ⌫. It disappears with "Note deleted" and **Undo**, and is deleted on the Studio, once, when the message goes. Without a connection then, it comes back and a message says so.
- While the Studio works on a request the note says **Confirming…**, **Saving…** or **Deleting…**, and the same key does nothing.
- **Copy as Markdown** copies every note, whatever the filters, grouped by project (two projects with one name stay apart) with kinds and reasons. Nothing else is copied.
- A pasted text longer than a note can be is cut in the field; Return then says nothing is saved until it fits 500 bytes.
- With a Studio that can't list every note, the tab shows the global notes only.
- Notes are only ever saved by you: typed on a project page, or a proposed note you saved.
- On a laptop, confirming (**check**), editing and deleting a note ask for Touch ID (or your password) for exactly that note and text. If you cancel, nothing changes.

## Asking from anywhere

Press ⌘K in any area, type a question and press ⌥Return. The question goes to the supervisor with what is on screen (the selected approval, the open session, the project page, and so on), the supervisor panel opens (on Home and the Supervisor page, the docked one) and the keyboard is in its message field for a follow-up. Escape there closes the panel and brings the keyboard back where it was before ⌘K.

![Ask the Supervisor](../../Tests/MCUITests/__Snapshots__/SupervisorPaletteTests/thePaletteOverAnyAreaIsDrawn.palette-ask-light.png)

- When what you type matches no command, the palette's first row is **Ask the Supervisor: …** with ⌥↩. Outside a session, Return on it does the same. Over a session, Return does nothing there (a typo must not become a question); only ⌥↩ or a click asks.
- On the Supervisor page and on a project page, when a goal has a step ready, ⌘K opens with **Start the next step: …** first and highlighted, so ⌘K, Return opens that step as Return on the board would. On the Supervisor page it is the first followed goal's step; on a project page that project's (followed goals first).
- Escape in the palette, or in the message field after asking, gives the keyboard back where it was: a session's composer, the search field, the supervisor's message field, a project page's message field, the goals board, the memory list or the suggestions, on the same row.
- What you type is sent as a message, never run as a command, even when it starts with `/`.
- When the question can't go now (no connection, the budget is stopped, or an answer is still coming), it waits in the panel's message field, after anything already typed there.
- Outside a session, ⌘K lists the supervisor's rows: **What needs me?** (asks it), **Start the next step** (opens the first next step of your open goals, as Return on it would), **Goals**, **New goal…**, **Memory**, **Today's briefing** (selects the briefing in the suggestions) and **Doctor**. With a Studio that has no goals board, only **What needs me?**, **Today's briefing** and **Doctor**. Inside a session they show once you type.

## The supervisor panel

The supervisor panel (⌘J, or **View › Supervisor**) opens beside any area. Ask it about whatever you are looking at: an approval, a session, your decisions. It only ever advises.

- **Looking at: …** shows what it will be told about. **Pin** keeps that while you look elsewhere; **Unpin** follows the screen again. The x sends without context, and **Attach** adds the current view again.
- Ready-made questions change with the area, for example "Second opinion: is this safe to approve?", "What is this session doing / stuck on?", "Summarise progress", "Summarise today's decisions", "Ideas for this project", "What needs me first?" and "Anything worrying?".
- A command that touches secrets is never sent to the supervisor, not even in a request's headline: such a request is named by its tool.
- Answers show as they are written; **Esc** stops one and **New conversation** in the header starts afresh (see [Answers as they are written](#answers-as-they-are-written)).

![The supervisor panel](../../Tests/MCUITests/__Snapshots__/SupervisorPanelViewTests/overInboxWithADecision.panel-inbox-decision-light.png)

### Doctor

Turn on **Doctor** (the stethoscope beside **Looking at: …**, ⇧⌘J, or **View › Supervisor Doctor**) to ask why Claude Code or Codex misbehaves on the Studio: hooks that fail, MCP servers, settings, skills, sign-in. ⇧⌘J opens the panel if it is closed.

- The note in place of **Looking at: …** says what the doctor looks at and what it costs: at most **$1.50 a question**, from the supervisor's monthly budget. A normal question costs at most $0.50.
- Nothing on screen is sent with your question: no excerpt, no approval, no session. When you are on a project or one of its sessions, only that project's name goes with it, and the doctor may read the project's files.
- The doctor can list your projects and sessions, and see what a session is doing now: its MCP servers, its latest tool calls and notices, and the agents' status. It reads and advises; it changes nothing by itself. Reading a session never starts it or sends it anything. To reproduce a failing hook it can propose a test, which runs only when you click (see [Testing a hook](#testing-a-hook)), and it can propose a fix to a settings file, which is written only when you click (see [Applying a fix and undoing it](#applying-a-fix-and-undoing-it)).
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

#### Testing a hook

When a hook fails, the doctor can propose running it once with a sample input, as Claude Code or Codex would. It arrives as a **Proposed test · runs your hook on the Studio** card in the panel:

- the agent and the hook's event;
- the command as your settings file has it, with anything that looks like a secret shown as `‹redacted›`, and **From** that file. The test runs the real command from the file;
- for a hook from the project's own settings: "This command comes from the project's files, not your settings." Such a hook is offered only when Claude Code or Codex trusts that project's folder;
- **Sample input (stdin)**: the whole JSON the hook gets. The doctor writes it, or Octopod uses a made-up sample for that event. "Paths in the sample are real: the hook may act on them. Its cwd becomes the working folder." The doctor can only use relative paths, which point into that new empty folder;
- **Working folder: an empty temporary folder** and **Timeout: 10 s, then it is stopped**;
- **This is not a sandbox: the hook runs as you.**

Press **Run test and continue** to run it. A long command or sample opens with **Show all** first; the button stays disabled until it is open. From a laptop, Touch ID confirms exactly what the card shows. While it runs the card reads **Running on the Studio…**. The test runs on the Studio:

- only if your settings still have that hook for that event in that file (and, for a project's hook, the project is still trusted). If you changed the hook since, it says "the hook changed since this was proposed" and nothing runs, and the card can be pressed again;
- once. The card then reads **Ran: the result follows in this thread**;
- with Octopod's own environment for agents: without API keys, but with the rest of the app's environment, as a session gets it. In a new empty folder in Octopod's own folder on the Studio, deleted afterwards; never in your project. After 10 seconds it is stopped, with anything still running in its process group.

The result appears in the thread under **Hook test**: the exit status and time (or that it was stopped), Octopod's verdict on the reply (for example "Codex expects one JSON reply object; this printed its input back."), and what the hook printed, up to 8 KiB of each, with anything that looks like a secret replaced by `‹redacted›`. The doctor then reads the result and goes on with its diagnosis. It does that at most 3 times after your last message; a fourth result is only shown. Each follow-up costs at most $1.50 like any doctor question.

The hook is your own code, and it may do anything you can do: read and write your files, use the network. Read the command before you run it.

![Hook test cards](../../Tests/MCUITests/__Snapshots__/HookTestCardTests/theCardShowsCommandSourceWholeSampleFolderTimeoutAndTheNotASandboxLine.hook-test-cards-light.png)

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
| **Thread** | The project's files, its git history as for ideas, its worktrees, and its git state (branch, recent commits, the pull request the Git panel shows), possible logo images, your projects, sessions, approval requests, usage and artifacts, a session's latest messages, what a session is doing now, a session's changes and the text of its artifacts, the checks a session ran, whether work is ready to ship, what needs you, the agents' status, the Mac Studio's disk, its health and the ports sessions listen on, and its own records: a request in full, the project's ideas, summaries, its budget and the project's suggestions |
| **Doctor** (in the panel) | Your projects and sessions, what a session is doing now, the agents' status, the agents' setup with secrets redacted (see [What it can see](#what-it-can-see)), and the files of the project you are on, when there is one. It can propose a test of a hook (see [Testing a hook](#testing-a-hook)) |
| **Supervisor panel** | Your projects, sessions, approval requests, usage and artifacts, what a session is doing now, the checks a session ran, whether work is ready to ship, what needs you, the agents' status, a session's changes and the text of its artifacts, the disk, the Studio's health and the ports sessions listen on, a request in full, summaries, its budget, all suggestions, and the project you are looking at when one is attached (with that project's ideas), and the files of your other projects (see below) |

What it can propose in the Thread: a session to start, a message to a session, a logo, a clean-up, a git action, a note to remember, a control of a session (interrupt, compact, model, stop a task, resume), and a waiting request to review (the panel can propose a clean-up, a control of a session and a request to review too, and in Doctor mode a hook test or a change to the agents' settings files). Each arrives as a card (see [Proposal cards](#proposal-cards)), and nothing happens until you click.

### Git history

In a project, the supervisor can read what is committed:

- the list of commits of a branch, or of one file;
- one commit: who made it, when, its message, and which files it touched with how many lines;
- what the current branch changed since it left another branch;
- the local branches, newest first;
- the worktrees that have a branch checked out, and which session works in each (Thread only).

It sees file content one file at a time: the changes one commit or one branch made to that file. For a whole commit or a whole branch it sees file names and line counts only.

It does not see work you have not committed: staged and untracked files, and stashes, included. Ask it about the Git panel's state to learn how many files have changed. It never sees the content of a file that looks like a secret, in any commit. A long list or a long change is cut, and the supervisor is told it was cut.

One answer reads git, sessions' work and the Studio's health and ports at most 24 times in all.

Its limits:

- It never reads files that look like secrets, or git's own data.
- One answer reads at most 64 KB (a summary) or 128 KB (ideas, the Thread) of tool output, asks GitHub at most twice (the project's git state and the pull request count together), and reads git history, sessions' work (changes, diffs, artifacts) and the Studio's health and ports at most 24 times in all. When it has read all it may, it answers with what it has.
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

### The Studio's health and ports

In the Thread and in the supervisor panel you can ask how the Mac Studio is doing, for example "Why is the Studio slow?" or "Which port is the login session's dev server on?".

- **Health.** Each time it looks, the Studio takes a fresh reading: how busy the processor is, how much memory is used and whether the Mac is short of it (memory pressure), how much disk space is free, and whether it is running hot. It also sees the busiest sessions, at most 20, each with the processor and memory its processes use. A reading the Mac does not give is said as unknown, and free disk space is known once housekeeping is set up.
- **Ports.** It sees the TCP ports a session's processes listen on (a dev server, for example): the port, the program's name, and whether it listens on this Mac only (`127.0.0.1`, `::1`) or on every address (`*`). Ask about one session, or about all of them. It lists at most 60 ports. When sessions run very many programs, the look can leave some sessions out, and it is told so. If the Studio cannot tell which programs belong to a session (for example a session still starting), it says ports are not available rather than that there are none. It sees program names only, never their command lines; a program name that looks like it holds a secret is shown as "withheld".

In a project's Thread it sees only that project's sessions, though the processor, memory, disk and heat are the whole Studio's. A look gives up after 15 seconds and says it is not available. Each look starts a few small system programs on the Studio (`ps`, `sysctl`, `vm_stat`, `lsof`) and counts as one of the 24 reads an answer may make of git, sessions' work and the Studio. Looking never changes anything: it does not stop a program, free memory or open a port to your laptop.

### What needs me? Is this ready to ship?

In the Thread and in the supervisor panel you can ask two ready-made questions. The answers come from what the Studio itself saw, not from what a session says about its own work.

- **"What needs me?"** One list, most urgent first: approval requests (oldest first), sessions waiting on you or needing the terminal, sessions that errored or were interrupted, plan steps whose work is ready for you to review (this version has no plans you can follow, so none are listed), and sessions that may be stuck (working for 30 minutes or more with nothing new for 10). The panel lists every project; a project's Thread lists that project only. When nothing waits, the answer is "Nothing needs you." A request that touches secrets is named by its tool only.
- **"Is this ready to ship?"** For a session, or for the project's own checkout: whether there are uncommitted files, how many commits it is ahead of and behind its upstream, whether the newest check after the last change a session made passed, and whether you opened the session's review since. It names what is missing. It does not ask GitHub, so it does not show the pull request; ask about the pull request for that.
- **Checks a session ran.** Ask "Did the tests pass?" and the supervisor sees the session's last 20 checks (`scripts/check.sh`, `swift test`, `npm test`, `pytest`, `cargo test`, `go test`, `make test`): when each ran, how long it took, whether it passed, and whether files changed after it. A check piped or chained into another command (`swift test | tail`, `npm test || true`) shows "status unknown (piped)" and never counts as passing. So does a check in a command of several lines, a very long command, or one the Studio cannot show in full ("status unknown (command not seen whole)"). A project can add its own check command in a note, written in backquotes in a note that says "check" or "test", for example: "To check, run `just verify`." It needs at least two words, and commands such as `rm`, `git` or `echo` are never taken as checks. The supervisor never sees what a check printed, and a command that looks like it holds a secret is shown as "withheld".

"Opened the review" means the review showed one of the session's files to you, in any window. A review you leave open keeps counting from the last time it showed a file, for example when you pick a file or it refreshes. A session's checks show only once its conversation was opened since Octopod started.

Nothing here runs a check, pushes, merges or publishes. Shipping stays a proposal you click.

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
| Codex | hourly, even while sessions work, from what **Settings › Agents** last saw | An update, with the same **Update** as in Settings; a Codex this Octopod does not support |
| Environment | when Octopod starts, then every 6 hours | Problems the Doctor's check-up finds in the agents' setup, and MCP servers that need sign-in or failed |

**Codex.** "Update Codex 0.172.1 → 0.172.3" uses the app's own **Update**. When you click it, the Studio looks again first: if a newer Codex came out since the suggestion was made, the update does not run, and you see "The update on offer changed since the suggestion was made; look at it again before updating." This Octopod works with one Codex minor version only (0.172):

- If the Codex on the Studio is newer, for example 0.180, you see "Codex 0.180 is not supported by this Octopod", with no button. Codex sessions cannot start until Octopod supports it or Codex 0.172 is installed again.
- If it is older, for example 0.160, you see "Codex 0.160 is not supported by this Octopod", and, when an update to 0.172 is on offer, an **Update** suggestion beside it.
- If an update would bring a newer minor, you see the same warning with "do not update yet", and no **Update**.

There is no suggestion for Claude Code: it updates itself, and its sessions offer a restart when a newer build is installed.

**Environment.** Each problem is one suggestion, for example "A hook names a file that does not exist" or "MCP server github needs sign-in". Its button opens the **Doctor** with a first message written by Octopod; you send it. A problem in your own agent settings is shown on Home; a problem of a project's settings, or of an MCP server that the project's own files set up and one of its running sessions reports, is shown on that project's page. Your own MCP servers, plugins and connectors are shown on Home, once. Dismissing one project's item does not hide another project's.

The project's new ideas are suggestions too. A check that waits more than 12 hours for a quiet moment runs anyway; the wait counts from when Octopod started at the earliest, so after a long time off no check is pushed through at once. A check that fails tries again after 6 hours at the earliest; it never shows a suggestion about itself.

Checking never installs, upgrades or changes anything, and nothing runs with an administrator password. Homebrew is not asked to update itself first, so its list is as fresh as Homebrew's last update. A check runs in a private folder of the app with a fixed set of environment variables (only your proxy settings are passed on), so your shell's settings do not change what it finds. When you quit Octopod, any check still running is stopped. A check that runs anyway after 12 hours runs at low priority, and never while housekeeping is working.

The list is on Home and, for a project's own items, on its page: see [Suggestions](suggestions.md). You can also ask the supervisor "What needs my attention?" in the Thread or the supervisor panel. It answers from the list, one line per item: how urgent, what kind, and the title. In a project's Thread it lists only that project's suggestions (its ideas and environment problems); the panel lists everything. It never shows the command an update would run, and it never acts on a suggestion.

### Following a goal

A goal on the board has a **Follow** switch (see [Goals and plans](#goals-and-plans)). While a goal is followed and active, the supervisor keeps up with its steps by itself. Its items show on Home's **Suggestions** ([Suggestions](suggestions.md)).

- **What it watches.** The sessions started for the goal's steps and each step's status. It looks about every 5 minutes, and not while the Studio is busy with heavy work. It sees what the Studio knows: a session finished its turn, ended, failed or waits on you; a step needs you, finished or failed. It never reads what the session wrote for this.
- **When it speaks up.** When something changed, it may think it over by itself: at most once every 5 minutes for a goal, at most 24 times a day in all, and only while its budget is **Active** (not past the warning, not stopped). Each time costs at most $0.30 of the API key, so at most $7.20 a day.
- **What you see.** One row in **Suggestions** for the goal, **Next step** ("Ship the login: the next step is ready") or **Review** ("Ship the login: ready for review"), with its answer in a sentence or two, for example "Step 2 finished; step 3 is ready." The row has no button. Nothing takes focus, no panel opens and no sound plays. Its answer is also in the project's Thread the next time you open it. When it thinks by itself it may propose one thing only: the goal's next step, as a **Proposed session** card in the Thread. You press **Start session**; only a grant you gave to start that project's sessions lets it start the step itself (see [Letting the Supervisor run a plan](#letting-the-supervisor-run-a-plan)).
- **What it reads then.** Only what that next step needs: this project's files and git history, this project's sessions, approvals and ideas, its goals on the board, what needs you and its own budget. It never searches or reads another project, never another project's sessions, and never asks GitHub, so nothing from another project can end up in the step it proposes. A card for any step but the goal's next one is dropped.
- **Dismiss, snooze, mute.** Dismiss the row and it stays hidden while the goal's steps stand where they stood, even when its work moves from "next step" to "ready for review"; it comes back only when a step changes. Snoozing the row or choosing **Don't suggest this again** also stops the supervisor from thinking about that goal by itself while it lasts, so it spends nothing.
- **You always come first.** If you send a message in the project's Thread while it is thinking by itself, it stops that and answers you. What it was about to say is dropped. A message that is refused stops nothing.
- **What it is told next.** Whatever happened to a followed goal since its last answer (including cards you accepted or dismissed) is told to it with your next message in the Thread, once. For a goal of no project, that is the supervisor panel; such a goal never speaks up by itself.
- **Turn it off.** Switch **Follow** off, or mark the goal paused, done or dropped. Its row leaves Suggestions and the supervisor stops watching it.

### Briefings

Once a day the supervisor can sum up the work you follow in a few plain sentences: what finished, what waits on you, what is stuck and what is next for each goal you follow. It is on by default; turn off **Write a daily briefing** in **Settings › Supervisor › Briefings**, on the Studio, to stop it.

- **When.** The first time Octopod is open (a Mac connected to the Studio) after the hour in **From**, 08:00 by default. On the day in **Weekly on**, Monday by default, the briefing covers the week instead, and there is no daily one that day. A day Octopod is not open has no briefing, and the next one does not make up for it.
- **What you see.** One row in Home's **Suggestions**: **Briefing**, "Today's briefing" or "This week's briefing", with the sentences as its detail. The newest briefing replaces the last one. The row has no button. Nothing takes focus, no panel opens and no sound plays. Nothing is added to any Thread, and it proposes nothing.
- **What it reads.** What needs you, the board, the sessions, its own budget, and the commits of the followed goals' projects since the last briefing. It never reads a project's files.
- **The weekly figures.** Under the weekly briefing, apart from its sentences and marked **Counted by Octopod**, is one line of last week's figures from **Settings › Supervisor › Is it helping?**: cards accepted, board steps done, how long reviews waited, the supervisor's turns and cost, and the kinds of card it now offers less. The Studio counts and adds them; the supervisor does not write them, and nothing in its sentences can take their place.
- **What it costs.** At most $0.50 of the API key each, one a day, within the $1.50 a day it shares with the ideas the supervisor has by itself: at most $15.50 a month for briefings. When that day's $1.50 is nearly spent, past the warning, or with the supervisor off or without a key, there is none.
- **Dismiss, snooze, mute.** Dismissing today's row ends it for today. Snoozing it, or **Don't suggest this again**, also stops the next briefings, daily and weekly, while it lasts, so nothing is spent.
- **You come first.** It does not start while the supervisor answers you, or if you send a message as it is about to start. If you send a message in a Thread or the supervisor panel while it writes the briefing, it stops once your message is accepted, and that day has no briefing. A message that is refused stops nothing.

### Letting the Supervisor run a plan

Normally every session, message and control the supervisor proposes waits for your click. A **grant** lets it carry out some of them by itself, in one project, for a few hours. Grants are off until you turn them on, and only you can give one.

- **Turn grants on.** On the Studio, **Settings › Supervisor › Grants › Let me give the Supervisor grants**. Off, there is no grant sheet, no key button on the board and no ⌃⌘. in the shortcut list. Turning it off revokes every grant.
- **Give a grant.** On a project page, the key button on an active goal's row on the board opens **Let the Supervisor act without asking** ("Let the Supervisor run this…"). A **Proposed grant** card in the Thread has **Review and give…**, which opens the same sheet filled in; the card gives nothing. On the sheet choose what it may do, the limits and how long, then **Give grant** and confirm with Touch ID or your Mac's password. The sheet says the grant in plain words before you give it.
- **What a grant can allow.** One of:
  - **Start sessions from its briefs**: at most 1 to 6 sessions, in plan mode (and rules mode if you tick it), in their own worktree unless you untick it. Only a Claude Code brief that names no model or effort is started this way; any other stays a card. A session started like this still asks you for every tool the rules send to you.
  - **Message its own sessions**: up to 1 to 12 messages an hour, only to its own sessions, and only while one is idle.
  - **Interrupt or compact them**: only its own sessions, and a compact only without instructions.

  Under a grant nothing is sent that starts with `/` or holds an `@` mention (a file it would read without asking): such a proposal stays a card. A message or control grant without a goal covers the sessions a grant started in that project. Given for a goal, it covers the sessions started for that goal's steps from a **Proposed session** card: those a grant started and those you started yourself by pressing **Start session** on such a card. The sheet says which.

  Each lasts 1 to 8 hours (2 by default), in that project only, and for the goal when you gave it from a goal. A project has at most one grant of each kind at a time: revoke one to give another.
- **What a grant never does.** It never approves a tool, answers a question or a trust dialog, reviews a hook, or touches git, notes, plans or other projects. It never touches a session you started yourself, except one you started from a **Proposed session** card for the goal a message or control grant was given for. It never acts while the supervisor's budget is **Limited** or **Stopped**, and it never sends a message to a session that waits on you. It never sends a message to, or compacts, a session whose mode has since been widened to **Accept edits** or **Allow everything** (for example a plan you approved with "accept edits"): such a proposal stays a card for you. It can still interrupt that session.
- **Seeing it.** While any grant is live, a chip at the top of the window says what the supervisor may do, where and for how long, for example "Supervisor may start 3 plan sessions in octopod, in worktrees · 1 h 42 m". It shows on every Mac. Each thing it does is a card in the Thread already marked **Done under your grant**. Each session it started, sent a message to or controlled has a **by Supervisor** chip in the sidebar, also one you started from a card. Each message it sends, and the first message of a session it started, shows in the session's conversation with the chip **Supervisor, under your grant**, never as yours. (An older Studio does not mark them, and an older Octopod on a laptop shows them as plain messages.)
- **One send each.** A card the supervisor carries out under a grant can no longer be pressed, and a card you pressed first is never carried out again by the grant. **Send to session** on a proposed message works once across every Mac; a second press says "that message was already sent".
- **Revoking.** **Revoke all** on the chip, ⌃⌘. from anywhere, or **Revoke all grants** in ⌘K ends every grant at once, also a use already on its way: a session it was about to start is not started. The chip's menu revokes one grant, or revokes it and interrupts its working sessions. Revoking never ends a session by itself.
- **Revoking without a link.** On a laptop whose link to the Studio is down, the chip is dimmed and says "Not connected: these grants may have changed on the Studio". **Revoke all** and ⌃⌘. still work: Octopod keeps the revoke, says "Not connected: the grants are not revoked yet. The revoke goes to the Studio the moment the link returns.", and the chip says "Revoke pending: sent when the link returns". It is sent the moment the link is back, before anything else, also if you quit Octopod meanwhile and open it again later. **Revoke all** pressed like this revokes the grants the chip showed then, never one given after. A revoke kept for more than 8 hours, or meant for another Studio than the one you connect to next, is dropped: by then every grant it named has ended. Until then the grants still hold on the Studio: to stop them at once, revoke on the Studio itself. Once the link is back the chip stays dimmed until the Studio has sent the grants again.
- **Ending by itself.** A grant also ends when its time is up, when its goal is marked done or dropped or is removed, when its project is no longer listed, and when three sessions it started ended with an error. Once it has started its number of sessions, it starts no more; the rest are cards.
- **End session.** A **Proposed session** card done under your grant has **End session** while its session runs; press it twice ("End it now?") to end the session.
- **Activity.** **Settings › Supervisor › Grants › Activity**, on every Mac, lists each grant given, used, revoked and expired, newest first. A use says what it did (started a session, sent a message, interrupted or compacted a session, or was refused by the Studio), and **Show** opens its card. **Refresh** reads it again. The list is kept on the Studio and survives restarts.

## The project logo

The **Logo** card sets the image shown wherever the project appears:

- **Find a logo** looks through the project for images that could be its logo. Pick one to set it.
- **Choose file…** uses a PNG, JPEG, SVG or ICNS file of 1 MB at most.
- **Remove** goes back to the generated monogram.
