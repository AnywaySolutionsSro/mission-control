# Wire protocol

## Supervisor actions and notes

`ThreadMessage.action` carries what a supervisor reply proposes (`ThreadAction`, `Sources/MCProtocol/Supervisor.swift`). It is encoded as `{"<case>":{...}}`. Every case is only a proposal: the user's click on its card acts, through a request the app already sends.

| Case | Fields | Since |
|---|---|---|
| `startSession` | `ideaId?`, `prompt` | v1 |
| `chooseProjectLogo` | `projectPath`, `candidates` | v1 |
| `replyToSession` | `sessionId`, `text` | v1 |
| `cleanUp` | `items` | v1 |
| `gitAction` | `target` (`GitTarget`), `action` (`GitAction`) | supervisor tools v2 |
| `saveNote` | `projectPath`, `text` | supervisor tools v2 |
| `sessionControl` | `sessionId`, `control` (`SessionControl`), `reason` | supervisor tools v2 |
| `reviewDecision` | `decisionId`, `suggestion?` (`Verdict`, left out when none), `reason` | supervisor tools v2 |

`SessionControl` (`Sources/MCProtocol/SupervisorActions.swift`) is `interrupt`, `compact(instructions?)`, `setModel(model?, effort?)`, `stopTask(id)` or `resume`, encoded the same way (`{"interrupt":{}}`, `{"stopTask":{"id":"…"}}`).

An older or newer peer:

- an action case this version does not know decodes as `.unknown`, and `ThreadMessage` reads it as no action;
- a known case with a control, git action or verdict this version does not know, or with a missing field, fails to decode, and the message also reads as having no action. The message itself always arrives.

`ProjectSupervisorState.notes` lists the project's saved notes (`SupervisorNote`: `id`, `projectPath`, `text`, `createdAt`), oldest first. A state from an older host has no `notes` field; it, and a malformed one, decode as no notes. `SupervisorNoteLimits` bounds them: 20 notes per project, 500 bytes each.
