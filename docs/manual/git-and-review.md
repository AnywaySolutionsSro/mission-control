# Git, worktrees and change review

These features need the project to be a git repository. For a folder without git, the project page says "Not a git repository: the Git panel, Review changes and separate worktrees need one."

## The Git chip and panel

A live session in a git project has a **Git chip** in its header. It shows:

- the branch (or "detached at COMMIT");
- how far it is ahead and behind its upstream, for example ↑2 ↓1;
- a dot for the pull request's checks: red if one failed, amber if one is still running, green if all passed.

The text turns red when something needs attention. A session in its own worktree shows a stack icon ("Git: this session’s own worktree").

Click the chip to open the **Git panel**. The project page has the same panel for the project's own checkout.

The panel shows:

- the branch, its upstream ("in sync", or **No upstream yet**) and the number of uncommitted files (**No uncommitted changes**, "1 changed file", …);
- **Pull request**: the state (**Open**, **Draft**, **Merged**, **Closed**), the number and title, **Open PR**, the review state (**Approved**, **Changes requested**, **Review required**), **No conflicts** or **Has conflicts**, and the checks with an **Open on GitHub** link each;
- **Recent commits**: the last five;
- **Push…** and **Create draft PR…**;
- in a session's panel, **Project…**, which opens the project's own checkout and its kept worktrees.

The panel refreshes every minute while it is open. The refresh button refreshes now.

Pull requests and checks come from GitHub's `gh` tool on the Studio. Without it the panel says "GitHub’s gh isn’t installed on the host."; when it isn't signed in, "gh isn’t signed in on the host (gh auth login)."

### Push and create a draft pull request

Octopod never runs these without showing you the exact command first.

1. Press **Push…** or **Create draft PR…**.
2. The confirmation sheet shows what it does, the folder it runs in on the Studio (**Runs on the host in**), the exact command, and where it publishes to.
   - **Push branch**: "Sends this branch’s commits to origin and sets it as the upstream. Never forced."
   - **Create draft pull request**: opens a draft pull request titled from the branch's commits. Nothing is merged.
3. Press **Run**, or **Cancel** (Escape).

"This confirmation works once, within two minutes of the preview." If it expired or new commits were made since, Octopod asks you to preview it again.

Octopod never pushes to the repository's default branch (such as `main` or `master`), and never pushes from a detached HEAD.

## Separate worktrees

A session can work in its own copy of the project, so sessions never share files.

- In New session, under **Options**, turn on **Separate worktree**: "A new mc/… branch from the project’s HEAD in its own folder, so sessions never share files."
- To make that the default, turn on **Settings › Projects › New sessions › Separate worktree by default**.

The branch is named `mc/` followed by part of the session's id and its name. The folder lives in the Studio's Octopod folder. The project must have at least one commit.

### When the session ends

- A worktree with no uncommitted files and no commits missing from the project is removed. Its branch is deleted only if it is merged.
- Otherwise it is **kept**. The project's Git panel lists it as "Kept · N changed files · M unmerged", with **Remove worktree…**.
- Every 10 minutes, and when the host starts, the Studio checks kept worktrees again and removes those whose work has since been merged or discarded.

A worktree is never removed if its state can't be read.

To remove a kept worktree yourself, press **Remove worktree…** and confirm: "Deletes the worktree folder. Git refuses if it has uncommitted changes; the branch stays unless it is merged." A worktree whose session is still running can't be removed: end the session first.

## Review changes

Review changes shows what a session changed: the files and the full diff.

**Open it** from the session's **…** menu (**Review changes (N)**), or from a session's row on the project page. N counts the files changed against HEAD.

![Review changes](../../Tests/MCUITests/__Snapshots__/ReviewSnapshotTests/listAndDiff.review-diff-light.png)

### Pick what to compare with

The picker at the top compares the working files with:

| Choice | Shows |
|---|---|
| **HEAD** | uncommitted changes |
| **Session start** | everything since the commit the session started from |
| **Upstream** | everything since the branch left its upstream |

**Refresh** reloads. **Close** (Escape) closes the review.

### The file list

- **Filter files** narrows the list.
- Each file has a status letter (hover it for Added, Modified, Deleted, Renamed, Copied, Type changed, Unmerged, Untracked) and its added and removed line counts, or "binary" or "too large".
- At most 500 files are listed ("Showing the first 500 of N files.").

### The diff

- **Wrap long lines** wraps or unwraps.
- The chevron on a hunk folds it (**Fold this hunk**) or shows it again.
- **Copy path** copies the file's path.
- **Open file** shows the whole file. **Diff** goes back. A Markdown file can be shown **Rendered**. **Find** (⌘F) searches in the file.
- A binary file or a very large diff isn't shown as text: open the file instead.
- When only a file's mode changed (for example it became executable), the line above the empty diff says **The file's mode changed; its content did not.**
- When a file was replaced by a folder of the same name, its diff shows only that file's own change, under the line **Changes to other files under this path are not shown.** Select the files in that folder in the list to see them.

Keys: `j` and `k` move between files, `n` and `p` between hunks, ⌘F finds, and Escape closes the innermost thing (search, ask bar, file, review).

### Ask the session about a change

**Ask…** opens a bar prefilled with the file, or the hunk's lines, for example "In `src/app.ts`, lines 10–24: ". Type what you want, then **Send** (Return). The text goes to the session as a message ("Sent to NAME") and the review closes.
