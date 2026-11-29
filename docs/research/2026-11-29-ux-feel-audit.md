# UX feel audit: the macOS client against "as effortless as the terminal"

Date: 2026-11-29. Scope: `Sources/MCUI/**`, only the parts that stay after the structured-session
rebuild: sidebar and session list, conversation (TimelineStore, rows, follow-tail), composer,
approval and question cards, New Session, project page, supervisor thread, settings, toasts and
menus. `TerminalPane`, `QueuedMessages`, the queued bubble, "Send now" and `NeedsTerminalBar`
are left out because they are going away.

The yardstick is the user requirement plus the budgets in
`docs/superpowers/specs/2026-11-29-structured-sessions-design.md` §8a (keys §8a.3, focus §8a.4,
motion §8a.5, efficiency §8a.6). This is a read-only audit. Nothing was profiled, so the
performance items are read from the code. "Verify" marks the ones that need an Instruments trace
or a screen recording to confirm.

Findings are ranked by how much they hurt the user. Severity: **S1** breaks the CLI-like flow or
is a safety risk, **S2** is friction felt every session, **S3** is polish.

---

## S1: breaks the flow, or is a safety risk

### F1. Opening, switching to or starting a session never focuses the composer, and the keys you then type become commands

- `AppModel+SessionView.swift:40` sets `isComposerFocused = false` on every change of
  selection: a new session, another area or a project page.
- `AppModel.swift:421-428` (`openIfJustStarted`) opens a session you just started, so the same
  thing happens to it.
- `RootView.swift:123-137` gives the keyboard back to the root once New Session closes.
- Only ⌘L and `r` focus the composer (`AppModel+Intents.swift:314`, `AppModel+SessionView.swift:84`).
  `r` focuses it only when no card is pending. With a card pending, `r` opens the card's
  deny-with-reply instead.
- At the root, plain keys are commands (`KeyMap.swift:55-68`): `a` approves, `d` denies, `o` and
  Return open, `p` opens the project, `/` opens search, `j`/`k` and arrows move.

So when you open a session and start typing, as you would after `claude`, nothing reaches the
composer. If an approval arrives while you type "add a test…", the `a` approves it and the `d`
denies it.

**Fix.** Add the `FocusCoordinator` from §8a.4:

- `selectionChanged` and `openIfJustStarted` set the target to `.composer(sessionId)`.
- The root's `onKeyPress` forwards any printable key that is not a modifier chord into the
  composer (rule 5), so it no longer reads it as a command.
- Single-letter decision keys (`y`/`n`/`a`) work only while an approval card itself has focus,
  not whenever the root does.
- `RootView.focusKeyboard` gives focus back to the coordinator's remembered target, not to the
  root.

### F2. Esc is overloaded: it blurs, closes, skips questions, and never interrupts

`ComposerEditor.swift:336-338` makes Esc in the composer resign first responder, which drops
you into the command-key state of F1. A second Esc reaches `AppModel+Intents.swift:352-381`
(`cancel()`), which goes down a fixed chain:

1. Closes New Session.
2. Ends a rename.
3. Closes a composer menu.
4. Ends a reply.
5. Cancels End session.
6. Clears the turn cursor.
7. Clears the search query.
8. **Skips the pending question** (`AppModel+Questions.swift:105`).
9. Closes the project page.

It never interrupts. The `KeyMap.swift:38` comment says "Escape never interrupts", which
reverses the TUI habit. Someone with terminal reflexes who presses Esc twice to stop the agent
answers "skip" to Claude's question.

**Fix.** Follow §8a.3:

- Esc closes the topmost transient. Track this as a stack in the `FocusCoordinator`, not as a
  hand-ordered chain.
- With no transient open and a turn running, Esc interrupts.
- Esc never leaves the composer (focus stays) and never skips a question.
- Skipping becomes an explicit key on the focused question card, for example `s`, shown in its
  hint.

### F3. Approving from the composer takes two keys and a guess, and the on-card key hints are wrong while you type

- `InlineApprovalCard.swift:143,158,146` draws keycaps "D", "A" and "R". Those keys work only
  when the root has focus (`AppModel+Intents.swift:78`). While the composer has focus, typing
  `a` types an "a".
- No key opens the full command. "Open full command" (`InlineApprovalCard.swift:160-162`) has no
  shortcut, and Approve is refused until it has been opened (`AppModel+Intents.swift:101-104`).
  So every long command needs the mouse.
- No key jumps to the card: there is no ⌘↩.
- The card never takes focus. Nothing in `InlineApprovals` (`InlineApprovalCard.swift:7-66`)
  moves focus.

The TUI takes 1 key, here it takes 2 (Esc, `a`), and the mouse when the command is long.

**Fix.**

- Make the approval card a real focus target in the `FocusCoordinator`. Rule 4: it takes focus
  unless the composer was edited in the last 1.5 s or holds a draft. Otherwise it shows
  "⌘↩ to review".
- Add ⌘↩ to jump to the card, `y`/`n`/`a` on the focused card, and Space or `v` for
  "Open full command".
- Draw the keycaps from a `ShortcutCatalog` that knows the current focus, so a hint is shown
  only while its key works.

### F4. While you read history, the conversation likely slides under you as text streams

`ConversationList.swift:60` sets `.defaultScrollAnchor(.bottom, for: .sizeChanges)`. When
content grows, SwiftUI keeps the distance from the bottom, so when the streaming row below the
viewport gets taller, everything you are reading moves up. `TailFollower` only decides whether
to `scrollTo` (`ConversationList.swift:141-145`). It does not stop the anchor from re-applying.
This breaks §8a.5: "Nothing ever scrolls a reading user back down" and "never move the line the
user is reading". (Verify with a recording: scroll up 2 screens during a long reply.)

**Fix.** Choose the anchor from `follow.isFollowing`:

- While following, keep `.bottom`.
- While not following, use `ScrollPosition(id:)` pinned to the topmost visible row, refreshed
  from `onScrollGeometryChange`, and no size-change anchor.

"Show earlier" then keeps its place by the same id anchor.

### F5. Every streamed delta re-parses the whole message and re-hashes every visible reply on the main thread

- `TimelineStore.swift:283` clears the streaming row's cache entry on every patch.
- `publish()` (`TimelineStore.swift:346-349`) rebuilds `visibleRows` as a new array. That
  invalidates `ConversationBody`, which re-creates `ConversationList` with all 200 rows.
- `TimelineRowView` (`ConversationList.swift:154-185`) holds a closure (`onToggleStrip`) and an
  `attachments` dictionary. SwiftUI cannot prove it unchanged, so the body of every on-screen
  row runs again.
- Each `AssistantBubble` then runs the `MarkdownBlocksView(markdown:)` initializer
  (`MarkdownBlocksView.swift:15-16`). That initializer SHA-256-hashes the full source (up to
  64 KB, `MarkdownCache.swift:50`) and, for the streaming row, re-parses all of it
  (`MarkdownCache.swift:52`).
- Every intermediate version is inserted into a 256-entry LRU (`MarkdownCache.swift:31-36`). The
  insert does an O(n) `min` scan, and one long reply evicts every finished reply. Scrolling back
  up then parses everything again.
- Other row bodies also run per delta:
  - `MentionedPaths.extract` twice per assistant row (`ArtifactChips.swift:15,43`), plus a
    `.task(id: text)` that fires on every delta (`ArtifactChips.swift:109`).
  - `BubbleAttachmentMatch.split` (`Bubbles.swift:64`).
  - `date.formatted` for the `.help` tooltip (`Bubbles.swift:25,82,102`).

This misses §8a.2: "one delta invalidates exactly one row", "only the open tail block … parsed
again", and ≤ 4 ms per update.

**Fix.**

- Give each row its own `@Observable` row model: `TimelineStore` keeps `[RowRef]` with stable
  ids, and a delta mutates one `RowModel.text`.
- Make `TimelineRowView` `Equatable`: pass the toggle as an id plus an environment action, not a
  closure, and pass only the row's own attachments.
- Parse Markdown incrementally in the store, off the view, into finished blocks plus one open
  tail block. Only finished blocks go into `MarkdownCache`; streaming states never do.
- Key the cache by row id plus length, or plus a version number, instead of a SHA of the full
  text.
- Move artifact-mention extraction into the store, once per finished message.

### F6. New Session is 4 to 5 chords and lands on the wrong project

- `beginNewSession` (`AppModel+NewSession.swift:13-22`) always starts at the Project step and
  preselects the *last-used* project (`preselectProject`, line 94-97), not the project on
  screen.
- The walk is: ⌘N, Return (project), Return (agent, if both agents are usable), Return
  (permissions), the prompt, Return.
- Afterwards the new session opens with the composer unfocused (F1).

So it takes 4 to 5 chords, plus ⌘L to send a follow-up. The TUI takes 2 (`claude`, Return)
and §8a.6 targets 2.

**Fix.**

- ⌘N opens straight on the Prompt step, preselecting `currentProjectPath` and the remembered
  agent and mode. The earlier steps show as editable summary chips: ⇧⇥ goes back, or the user
  clicks.
- Return in the prompt starts the session.
- The started session opens with its composer focused, through the coordinator.
- Keep ⌘⇧N for the full walk.

---

## S2: friction felt every session

### F7. Switching sessions throws away scroll position, caret and undo, and anything past 4 sessions loads cold

- `SessionsBoard.swift:22,46` rebuilds `SessionView` with `.id(session.id)` on every switch. The
  `@State ScrollPosition` (`ConversationList.swift:34`) and the `ComposerTextView` (with its
  undo stack, caret and selection, `ComposerEditor.swift:297`) are re-created. You always come
  back at the bottom with the caret at the end.
- `AppModel+Timeline.swift:12` keeps only 4 timelines (`timelineCacheSize = 4`). Cycling through
  5 or more sessions always shows the skeleton and fetches again.
- Hiding or showing the session list moves `SessionView` to another branch
  (`SessionsBoard.swift:20-25` against `44-46`), which rebuilds it too.

§8a.1 sets a budget of ≤ 100 ms for a warm switch, "at its last scroll position … composer
focused with its draft and caret".

**Fix.**

- Keep a per-session `SessionViewState` in the model: the scroll anchor id, the draft, the
  selected range, and an `NSUndoManager` per session or a held text view.
- Restore it on appear.
- Keep one `SessionView` in the hierarchy whether or not the list shows, so the list toggle
  only changes the layout.
- Raise the cache to about 10 timelines, and keep only the last window for idle sessions
  (§8a.2 memory rule).

### F8. No command palette, no shortcut overlay, and the keys that exist are spread over three places

- No ⌘K palette and no `?` or ⌘/ overlay. `ShortcutCatalog` and `FocusCoordinator` don't exist
  (grep finds neither).
- Keys are defined in three places that can drift apart: menu commands (`AppScenes.swift:89-140`),
  `KeyMap` (`KeyMap.swift:70-95`, a duplicate set of ⌘ chords that menus take first), and ad-hoc
  `onKeyPress` handlers (`StartSessionViews.swift:208`, `ReviewView.swift:36`).
- Missing from §8a.3:
  - ⇧⇥ mode cycle. Shift-Tab now moves to the previous key view (`ComposerEditor.swift:341-342`).
  - ↑/↓ prompt history (`ComposerEditor.swift:343`).
  - ⌥⌘1…9 for the nth session.
  - End or ⌘↓ for "Jump to latest". The pill is mouse-only (`ConversationList.swift:110-123`).
  - A key for "Show earlier" (`ConversationList.swift:102-108`).
  - ⌘↩ for the approval (F3).
- Tab in the composer moves focus away (`ComposerEditor.swift:339-340`). In the TUI it accepts a
  completion. A Tab outside the slash list leaves the composer.

**Fix.**

- One `ShortcutCatalog` table drives the menus, the key router, the in-UI keycaps and a ⌘/
  overlay.
- Build the ⌘K palette from it and from `sessionCatalog`.
- Delete the ⌘ entries in `KeyMap` that duplicate the menus.

### F9. No way to find a past message

- ⌘F goes to the area-level search field (`KeyMap.swift:72`, `Components.swift:196`), which
  filters sessions and cards, not the conversation.
- The conversation shows a 200-row window (`TimelineStore.swift:29`) behind a mouse-only
  "Show earlier".
- `j`/`k` step one turn at a time and only while the root has focus.

The TUIs have Claude Code's ⌃R prompt-history search and transcript view, and Codex's ↑ history
and Esc-Esc backtrack.

**Fix.**

- ⌘F inside a session opens a find bar over the conversation. It searches all held items in
  the store (5 000), not only the window, grows the window to reach a match, and
  `scrollTo(id:anchor:.center)`. ⌘G and ⌘⇧G go to the next and previous match.
- ↑ on the composer's first line recalls earlier prompts (§8a.3).

### F10. Moving between sessions across projects needs the mouse

- ⌘]/⌘[ step only through the current project's sessions (`AppModel+SessionSwitch.swift:43-48`).
- ⌃⇥ visits only sessions that need you (`AppModel+SessionSwitch.swift:52-57`).
- The sidebar lists only the current project's sessions (`Sidebar.swift:99-101`); other
  projects show theirs in a hover popover.
- Sidebar and Settings rows are plain `Button`s (`SidebarSessions.swift:63`,
  `SettingsView.swift:155`): no arrow-key navigation, no type-select.

**Fix.**

- ⌃⇥ / ⌃⇧⇥ go to the next and previous session in sidebar order, across projects. Move
  "next needing you" to ⌘↩ or ⌥⌃⇥, following §8a.3.
- Add ⌥⌘1…9.
- The palette (F8) does fuzzy session switching.
- Make the sidebar a focusable list with arrow keys and Return.

### F11. Closing a transient never returns focus to where you were

- Closing the supervisor panel bumps `blurToken`, so the root takes focus, not the composer you
  came from (`AppModel+SupervisorPanel.swift:173-181`).
- New Session (`RootView.swift:123-127`), rename, the sign-in sheet, and Escape from any field
  (`AppModel+Intents.swift:374-379`) all hand focus to the root.
- Esc doesn't close the supervisor panel at all: `cancel()` has no case for it.

§8a.4 rule 2 says closing a transient returns focus to where it was taken from.

**Fix.** Each transient pushes its origin onto the `FocusCoordinator` stack when it opens and
pops it when it closes, by any route. Add the supervisor panel and the artifacts panel to the
Esc stack.

### F12. Typing cost grows with the length of the draft

- On every keystroke, `ComposerEditor.sizeThatFits` calls `fit` → `fittingHeight`. That
  invalidates the layout of the **whole** text and forces a full layout
  (`ComposerEditor.swift:176-177`).
- `updateNSView` compares the full string (`ComposerEditor.swift:213`).
- The `Composer` body runs the slash filter twice (`Composer.swift:52,56,157`) and trims the
  whole draft for `canSubmit` (`Composer.swift:46`).

A pasted log of several thousand lines makes each keystroke cost O(n) of layout, against the
§8a.1 budget of ≤ 16 ms (≤ 8 ms at 120 Hz).

**Fix.**

- Measure with `usedRect` after the layout manager's own incremental layout, and invalidate
  only on width changes.
- Cache the height per (text length, width).
- Compute suggestions once per text change in an `onChange`, not in `body`.

### F13. Approval cards, banners, toasts, the slash list and New Session appear and vanish with no animation

- `SessionView.swift:53-87`: the login banner, Now card, sign-in cards and `InlineApprovals` are
  plain `if`s with no transition. The conversation jumps when a card arrives or resolves.
- `ToastView` declares `.transition(Motion.toastTransition)` (`RootView.swift:197`), but
  `showToast` and `dismissToast` (`AppModel.swift:577-583`) change state with no animation, so
  the transition never runs.
- New Session (`RootView.swift:103-106`) and sign-in (`RootView.swift:111-114`) have
  `.transition(.opacity)` but no animation either.
- The slash list (`Composer.swift:91-97`) and the composer menus pop in.
- Session switches have no cross-fade.

**Fix.**

- Add `.animation(Motion.card(reduceMotion:), value: cards.map(\.id))` on the stack in
  `SessionView`, with `Motion.cardTransition` on each card, and the same for banners.
- Drive the toast, sheets and lists through `.animation(_, value:)` on the presence flag.
- Cross-fade the session switch in ≤ 0.16 s (§8a.5).
- All of these go through one helper that honours Reduce Motion (F15).

### F14. The toast covers the composer and is used for confirmations that belong inline

- The toast is pinned 28 pt above the window bottom, centred on the whole window
  (`RootView.swift:58,196`). In a session it sits on the composer's chips and Send pill for 4 s.
- Interrupt confirms through it ("Interrupt sent to …", `AppModel+Intents.swift:225-229`), so
  each interrupt covers the composer.
- It is not announced to VoiceOver.

**Fix.**

- Show "Stopping…" in the Now card (§8a.1), not in a toast.
- Lift the toast above the composer when a session is shown: a safe-area inset from the
  composer's height, or a top-trailing position.
- Post a polite `AccessibilityNotification.Announcement`.

### F15. Reduce Motion is ignored in places

- `InboxView.swift:58` uses `.animation(Motion.card, …)` and `InboxView.swift:52` /
  `AttentionCard.swift:165` use `Motion.cardTransition`. That is move plus scale, unconditionally.
- `Motion.cardTransition` and `Motion.toastTransition` (`Motion.swift:27-36`) have no
  Reduce Motion variant.

Only 8 views read `accessibilityReduceMotion`.

**Fix.** Make `Motion` the only entry point:

- `Motion.card(reduceMotion:)` returns `nil` or a fade of ≤ 0.1 s.
- `Motion.cardTransition(reduceMotion:)` returns `.opacity` under Reduce Motion.
- Lint for direct `Animation.spring` or `.move(edge:)` in `Views/`.

### F16. Row arrivals animate the whole stack, so streaming text can spring

`ConversationList.swift:51` puts `.animation(Motion.card, value: rows.last?.id)` on the
`LazyVStack`. Every change in the transaction that adds a row animates, including the final
growth of the previous assistant bubble and the change in content height under the bottom
anchor. Each new row also slides in by 8 pt (`Interactions.swift:35`) while the list
`scrollTo`s the bottom.

§8a.5 says "never animated: streamed text; anything that would move the line the user is
reading". (Verify: record a turn that ends text and then starts a tool.)

**Fix.**

- Animate only the inserted row with an opacity transition, using a transaction scoped to the
  insertion (`withAnimation` around the store's `append` for new ids only).
- Never animate a patch.
- Drop the 8 pt offset while following.

---

## S3: polish and secondary performance

### F17. 1 Hz re-renders from the shared clock

- `AppModel.tick()` updates `now` every second (`AppModel.swift:593-604`).
- `InlineApprovalCard.swift:125` and `QueuedApprovalRow` (`:218`) read `model.now`, so the whole
  card body runs again every second.
- `QuestionCardView.swift:57` and `ProjectPage.swift:207` do the same.
- So does `queuedBubbles(for:)` (`AppModel+Queued.swift:22`) while anything is queued. That
  re-creates the conversation list each second, but the feature is going away.

**Fix.** Put the age labels in small leaf views (`AgeText(since:)`) that use
`TimelineView(.periodic(by: 1))` or read a separate `Clock` observable. Parents then never read
`now`.

### F18. Supervisor and project threads build every message eagerly

- `SupervisorPanel.swift:216-243`, `ProjectThread.swift:13-22` and
  `ProjectSupervisorColumn.swift:16` use `ScrollView { VStack { ForEach(thread) … } }` over up to
  200 Markdown messages (`SupervisorPanelStore.swift:107`, `ProjectPageStore.swift:11`).
- Each Markdown message runs `MarkdownBlocksView`, with its SHA, for every message, on every
  change.
- They have no follow-tail logic beyond `.defaultScrollAnchor(.bottom)`, so they inherit the
  scroll yank of F4.

**Fix.** Use `LazyVStack` and the same `ConversationList` follow-tail component, so all threads
share one tested scroll behaviour.

### F19. Image decoding and file reads inside `body`

- `AttachmentThumbnail.image` decodes `NSImage(data:)` on every body run
  (`AttachmentChips.swift:120-122`). That happens on each upload progress tick and in every user
  bubble that shows a thumbnail.
- `ArtifactPreview` does disk reads and decoding in `body`: `NSImage(contentsOf:)`
  (`ArtifactPreview.swift:61`) and `Self.text(at:)` for HTML and Markdown (`:69,72`).

Attachment intake itself is correctly off the main actor (`ComposerAttachmentsModel.swift:96-100`).

**Fix.**

- Decode the thumbnail once into a `CGImage` or `NSImage` held on `ComposerAttachment` when it
  is made.
- Load previews in a `.task(id: url)` into `@State`, off the main actor.

### F20. The composer's model and effort menus are mouse-only custom panels

`ComposerMenuPanel` and `MenuRow` (`ComposerMenus.swift:81-230`) are plain `Button`s in an
overlay. No shortcut opens them, they have no arrow or type-select navigation, and Esc reaches
them only through `cancel()`.

**Fix.** Use a native `Menu` (keyboard and VoiceOver come for free), or make them palette
sections (§8 "the model and effort menus … apply at once"), for example ⌘K → "model".

### F21. Possible first-responder fight between the root and selectable text (verify)

- `RootView.swift:64-70` makes the root focusable whenever no text input has focus, and
  re-takes focus on `rootTakesKeyboard` changes.
- Selectable bubble text (`Bubbles.swift:75`, `MarkdownText`) can become first responder on
  click. The composer then resigns (`ComposerEditor.swift:52-56` → async report at `:308-316`)
  and the root grabs focus.

This may clear a drag-selection or send ⌘C to the root. Separately, the async focus report has
a one-runloop window in which the model and AppKit disagree.

**Fix.** Treat "conversation list / text selection" as a coordinator target (rule 1), so the
root does not take focus while a text selection is active.

### F22. Small key conflicts

- ⌘E (End Session, `AppScenes.swift:128`) shadows the text system's "Use Selection for Find" in
  the composer.
- ⌘J (Supervisor, `AppScenes.swift:134`) shadows "Jump to Selection".
- ⌘E pressed twice inside the confirmation window ends a session
  (`AppModel+SessionView.swift:59-67`). A double-tap is easy to do by accident; ⌘E then Return
  is safer.
- Ctrl-Return is "send now" (`ComposerEditor.swift:18-19`), which goes away with the rebuild.
  Make sure it falls back to a newline.

---

## Efficiency loops (key chords beyond the text itself)

| Loop | Octopod today | Claude Code / Codex TUI | §8a.6 target | Where the extra cost comes from |
|---|---|---|---|---|
| Start a session in the current project | ⌘N, Return (project, and maybe the wrong one), [Return agent], Return (mode), Return = **4–5**, then ⌘L to keep typing | `claude`/`codex`, Return, Return after the prompt = 2 | 2 | F6, F1 |
| Reply in the open session after opening it | ⌘L (or click), Return = **2**. `r` instead replies to a pending card. | 1 | 1 | F1 |
| Reply while the composer has focus | 1 | 1 | 1 | none |
| Approve while typing | Esc, `a` = **2**, and Esc may skip a question. Mouse when the command is long. | 1 (Enter / `1`) | 1 (`y`) | F2, F3 |
| Approve for the session | not offered | 1–2 | 1 (`a`) | F3 |
| Switch to the next session (same project) | ⌘] = 1, then ⌘L = **2** to type | tmux prefix + key = 2 | 1 | F1, F7 |
| Switch to a session in another project | mouse (hover popover) | 2 | 1 | F10 |
| Jump to the session that needs you, and approve | ⌃⇥, then `a` only if the composer is unfocused = **2–3** | 3+ | 2 | F3 |
| Find a past message | scroll, click "Show earlier", `j`/`k` one turn at a time: **unbounded** | ⌃R / transcript (Claude), ↑ / Esc-Esc (Codex) | find bar | F9 |
| Recall the last prompt | not possible | ↑, Return = 2 | 2 | F8 |
| Interrupt | ⌘. = 1 (Esc does not interrupt) | Esc = 1 | 1 (Esc) | F2 |

## Suggested order

1. Build the `FocusCoordinator` and `ShortcutCatalog`, then fix F1, F2, F3, F8 and F11 against
   them. Most of the S1 and S2 keyboard problems share these two types.
2. Make conversation rendering per-row and incremental (F5, F16, F17), with an Instruments
   "SwiftUI" trace against the §8a.2 numbers before and after.
3. Fix the scroll model (F4, F18), since it is the same component everywhere.
4. Shorten New Session and preserve state across session switches (F6, F7).
5. Do the motion pass through one Reduce Motion-aware `Motion` API (F13, F14, F15).
