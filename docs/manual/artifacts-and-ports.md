# Artifacts and ports

## Artifacts

**Artifacts** are files a session made or changed, its build outputs, and files you pinned. Open the panel from the session's **…** menu (**Artifacts**), or with the box button on a session's row on the project page.

![The artifacts panel](../../Tests/MCUITests/__Snapshots__/ArtifactsUITests/panelSnapshots.artifacts-panel-light.png)

The panel groups them:

- **Pinned**: files you pinned;
- **Changed in this project**;
- **Build outputs**: files in `build`, `dist`, `out`, `release`, `artifacts` or `Products` folders, and apps, disk images, installers and archives at the top of the project;
- **Mentioned in the conversation**.

Each row shows the name, folder, size and age. Its buttons:

- **Preview**: images, PDFs, HTML, Markdown and text. Files over 50 MB can only be downloaded.
- **Download to this Mac** (on the laptop) or **Show in Finder** (on the Studio).
- **Pin** or **Unpin**.

To pin a file that isn't listed, type its path relative to the project in **Pin a file in the project (relative path)** and press **Pin**.

**Refresh** reloads the panel; **Done** closes it.

The same files also appear as chips in the conversation, with **Preview**, **Download** or **Show in Finder**.

### Downloads

On the laptop, downloads go to `~/Downloads/Octopod/PROJECT/`, in the same folders as in the project. An existing file is never overwritten: the new one gets " 2", " 3" and so on. While a download runs, the row shows its progress and **Cancel the download**; afterwards **Show the download in Finder**.

An app bundle is packed on the Studio, checked on arrival and unpacked. If the check fails: "Checksum mismatch, download again".

Octopod never serves secret-looking files or files outside the project. Downloads are limited to 2 GB.

### Previews

On the laptop a preview downloads a temporary copy, which is deleted when the preview closes. On the Studio the file is shown in place. HTML is shown without scripts, network access, popups or forms, so a page can look different from the browser.

## Ports

When a session runs a dev server, Octopod notices which ports it listens on. The **Ports** chip (with a count, for example **Ports · 2**) sits on session rows on Home and the project page, and in the session's **…** menu.

The Ports list shows each port and its process, for example ":4321 node".

- **Open** opens it in the browser.
- **Stop** stops forwarding it (laptop only).

![Ports](../../Tests/MCUITests/__Snapshots__/PortsSnapshotTests/forwardedPorts.ports-forwarded-light.png)

### On the Studio

**Open** opens `http://localhost:PORT` directly.

### On the laptop

**Open** first forwards the port over ssh, to this Mac only (127.0.0.1), then opens it. The laptop tries the same port number first, then the next free one; the row shows where it went, for example "→ localhost:4322".

- With the app's own key (see [Connecting the laptop](connecting-the-laptop.md)), the forward goes through Octopod on the Studio, which allows only ports that a live session listens on right now. Without it, Octopod uses your own ssh setup.
- At most 8 ports can be forwarded at once from one laptop.
- A forward ends when you press **Stop**, when the port or session goes away, or when you quit. A connection with no traffic for 15 minutes is closed.

Messages you may see: "Port N can’t be forwarded.", "At most 8 ports can be forwarded at once — stop one first.", "No free port on this Mac to forward to.", "The forward didn’t start in time.", "The app’s SSH key isn’t set up — finish Settings › Security first."

If the Studio runs an older Octopod: "Update Octopod on the Studio to see its ports."
