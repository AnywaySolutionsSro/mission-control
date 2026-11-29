# Projects and project sources

A **project** is a folder on the Studio that sessions run in. A **project source** tells the Studio where to find projects. You manage sources in **Settings › Projects › Project sources**, on the Studio or on the laptop. They are saved on the Studio as soon as you add or remove one.

On a new Studio there is one source, `~/code`: every folder directly inside it is a project.

![Settings › Projects](../../Tests/MCUITests/__Snapshots__/SettingsViewTests/projects.settings-projects-light.png)

## Kinds of source

| Kind | What becomes a project |
|---|---|
| **Folder of projects** | Each folder inside it, one or two levels deep, git repository or not. |
| **Single project** | The folder itself. |

Each source's row shows its kind and what it found, for example "Folder of projects · 2 levels · 12 projects (1 also in another source)", or the problem that stops it.

## Add a source

1. Press **Add Project Source…**. The **Add project source…** buttons in the sidebar and in New session open the same place.
2. Type the folder in **Path on the Studio** (for example `~/code`), or press **Choose…**. While you type, the field suggests folders that exist there.
3. Pick the kind: **Detect**, **Folder of projects** or **Single project**. For a folder of projects, pick **1 level** or **2 levels**.
   - **Detect** treats a folder that is a git repository, or has no subfolders, as a single project, and anything else as a folder of projects.
4. Read the preview line, for example "This would add 5 projects: api, web, …", or "No folders there yet: this would add no projects."
5. Press **Add Source**.

To add your home folder itself, turn on **Use my whole home folder**: "Every folder directly in your home folder becomes a project." The Studio refuses your home folder without that switch.

From the laptop, adding or removing a source asks for Touch ID (see [Touch ID confirmations](connecting-the-laptop.md#touch-id-confirmations)).

### What can't be a source

The Studio refuses, with a message that says why:

- a relative path, or one with "." or "..";
- hidden folders, the whole disk, and system folders such as `/System`, `/Library`, `/Applications`, `/usr`, `/Users` or `/tmp`;
- a link (add the folder it points to), a file, a folder owned by another user, a folder on a network volume;
- your home folder as a single project (only as a folder of projects);
- a folder that is already a source;
- more than 32 sources.

## Remove a source

Press the minus button on its row (**Remove this source**). On the laptop, Touch ID confirms it first. The source leaves the list at once and a toast says "Removed PATH from project sources" with **Undo**. Press **Undo** to keep the source: nothing is sent. **Undo** keeps it (so does ⌘Z, unless a text field has the keyboard). The removal goes to the Studio when the toast closes: after about 8 seconds (longer while the pointer is on it, 30 seconds at most), when you close it, when another toast replaces it, or when you close the window or quit. If the Studio can't be reached then, or refuses, the source comes back with the reason.

## Projects without git

A project doesn't need to be a git repository. Without one, the project page says "Not a git repository: the Git panel, Review changes and separate worktrees need one." New session then offers no separate worktree.

## Where projects appear

- The sidebar's **Projects** list, with the number of live sessions.
- Home's **Projects** card.
- New session's project list.
- Each project's [project page](project-page-and-supervisor.md), with its logo.

A project gets a generated monogram as its logo. You can set your own on its project page.
