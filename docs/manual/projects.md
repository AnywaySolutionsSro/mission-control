# Projects and project sources

A **project** is a folder on the Studio that sessions run in. Only the projects you add are projects: the sidebar, New session, the project page, Git and the supervisor know no others.

A **project source** is a folder that holds projects, such as `~/code`. The Studio looks inside your sources and **suggests** the git repositories it finds there, and the other folders that hold no git repository. A suggestion becomes a project only when you add it.

You manage all three in **Settings › Projects**, on the Studio or on the laptop. Every change is saved on the Studio at once.

![Settings › Projects](../../Tests/MCUITests/__Snapshots__/ProjectSourcesUITests/theProjectsPageOnALaptop.settings-projects-client-light.png)

## Add a project

There are two ways:

- **From a suggestion.** In **Settings › Projects › Suggestions**, press **Add** on its row. From the keyboard: move with the arrow keys (or `j` and `k`) and press Return (or `a`). The row below then moves up under the keyboard, so you can add several in a row.
- **By its path.** Press **+** beside **Projects** in the sidebar (or **Add project…** in New session). Settings opens with the path field ready. Type a folder inside one of your sources, for example `~/code/api`. The preview says "This would add the project api." Press **Add Project**.

Beside the sidebar's **+**, a quiet "3 suggestions" shows while your sources suggest anything. It opens the Suggestions list with the keyboard on it.

From the laptop, each add asks for Touch ID (see [Touch ID confirmations](connecting-the-laptop.md#touch-id-confirmations)).

### What is suggested

A folder directly in a source is suggested when:

- it is a git repository; or
- it isn't one, and holds no git repository within the source's levels. For example `~/cad/followme`, a folder of drawings, is suggested from the source `~/cad`. With **1 level**, such a folder is suggested even when repositories sit deeper inside it.

With **2 levels**, a folder that holds repositories is looked inside, and only its repositories are suggested. A suggestion that isn't a git repository shows a "no git" tag beside its name (its tooltip says "Not a git repository: the Git panel, Review changes and separate worktrees need one."). It becomes a project without git when you add it (see [Projects without git](#projects-without-git)).

### What is never suggested

- A **git worktree** of another project: a folder whose `.git` is a file pointing into another repository's `worktrees` folder.
- A folder that mostly holds such worktrees, for example a folder of checkouts like `octopod-wt`, and anything inside it. Build and tool folders beside the worktrees don't count.
- A folder whose `.git` isn't git's own: a link, or a file git didn't write. Nothing inside it is suggested either.
- Octopod's own session worktrees.
- A hidden folder, and build or tool folders: `node_modules`, `.build`, `build`, `dist`, `target`, `DerivedData`, `Pods`, `__pycache__`, `.next`, `venv` and `.venv`. Nothing inside them is suggested either.
- A folder that holds git repositories within the source's levels: its repositories are suggested instead.
- Folders inside `~/Library` and `~/Applications`.
- The standard folders of your home folder: Desktop, Documents, Downloads, Movies, Music, Pictures and Public. With **2 levels**, the repositories inside them are still suggested. You can add one of them by its path.
- A project you already added.

### What can't be added as a project

The Studio refuses, with a message that says why:

- a folder outside every project source: "Projects come from inside a project source: add the folder that holds it first.";
- a git worktree: "That's a git worktree of another project: add the project itself.";
- your home folder;
- a project that is already in the list;
- more than 200 projects;
- a settings file that would grow past what the Studio reads: "The Studio's settings file is full: remove a project or source, or use shorter paths.";
- anything a source can't be (see below).

## Remove a project

Press the minus button on its row in **Projects**. It only leaves the list: its folder and files are not touched. Once the Studio confirms it, a bar offers **Undo** for six seconds, which adds it back. ⌘Z presses Undo too, except while you type in the path field (there it undoes your typing).

A project outside every source (one added before this version) can't be added back from here. Its row first says "Outside your sources: removing it can't be undone here." Press **Remove** to confirm, or **Keep**.

Your sessions in a removed project are still yours: they keep running and stay in the sidebar, and you can still restart them, and they resume after the Studio restarts. Only new sessions need a listed project, including one started from a past conversation.

## Project sources

Each source's row shows what it suggests, for example "Folder · 2 levels · 12 suggestions (1 also in another source)", "Folder · Nothing new to suggest", or the problem that stops it.

### Add a source

1. Press **Add Source or Project…**.
2. Type the folder in **Path on the Studio** (for example `~/code`), or press **Choose…**. While you type, the field suggests folders that exist there.
3. Pick the kind: **Detect**, **Folder of projects** or **Project**. For a folder of projects, pick **1 level** or **2 levels**. With 2 levels, a folder that isn't a repository is looked inside for repositories.
   - **Detect** treats a folder as a project when it is a git repository, or when it holds no git repository within 2 levels, whichever levels you picked. For example `~/cad/followme`, holding `drawings` and `exports`, is a project. A folder with a repository within 2 levels, such as `~/code/<org>` holding `<team>/<repo>`, is a folder of projects, and so is your home folder. So is a folder whose `.git` isn't git's own. Repositories inside hidden, build or tool folders (such as `node_modules`) don't count.
   - The level chips stay visible under **Detect**. If Detect gets it wrong, pick **Folder of projects** or **Project** instead. For example, a folder of plain projects with no repositories, such as `~/cad`, is detected as one project: pick **Folder of projects** for it.
4. Read the preview line, for example "This would suggest 5 projects: api, web, …", or "No projects there yet: nothing to suggest."
5. Press **Add Source**.

To add your home folder itself, turn on **Use my whole home folder**. The Studio refuses your home folder without that switch.

### What can't be a source

- a relative path, or one with "." or "..";
- hidden folders, the whole disk, and system folders such as `/System`, `/Library`, `/Applications`, `/usr`, `/Users` or `/tmp`;
- a link (add the folder it points to), a file, a folder owned by another user, a folder on a network volume;
- a folder that is already a source;
- more than 32 sources.

### Remove a source

Press the minus button on its row (**Remove this source**). On the laptop, Touch ID confirms it first. The source leaves the list at once and a toast says "Removed PATH from project sources" with **Undo**. **Undo** keeps the source and nothing is sent (so does ⌘Z, unless a text field has the keyboard). The removal goes to the Studio when the toast closes: after about 8 seconds (longer while the pointer is on it, 30 seconds at most), when you close it, when another toast replaces it, or when you close the window or quit. If the Studio can't be reached then, or refuses, the source comes back with the reason.

Once removed, its suggestions go away. The projects you added from it stay.

## After the update to explicit projects

The first time the Studio starts with this version, it keeps as projects the folders you have worked in: those with sessions, supervisor ideas or a supervisor thread. Every other folder becomes a suggestion. A git worktree never becomes a project.

## Projects without git

A project doesn't need to be a git repository. Add it from its suggestion, or by its path with **Project** as its kind: **Detect** treats a folder without git as a project when it holds no git repository within 2 levels. Without git, the project page says "Not a git repository: the Git panel, Review changes and separate worktrees need one." New session then offers no separate worktree.

## Where projects appear

- The sidebar's **Projects** list, with the number of live sessions.
- Home's **Projects** card.
- New session's project list.
- Each project's [project page](project-page-and-supervisor.md), with its logo.

A project gets a generated monogram as its logo. You can set your own on its project page.
