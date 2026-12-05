# First run and roles

The first time Octopod opens, it asks **How does this Mac take part?** Pick one tile and press **Continue** (or Return).

| Tile | Use it on | What this Mac does |
|---|---|---|
| **This Mac runs the sessions** | the Studio | Runs the host: sessions, rules, decisions. Shows the full window. |
| **Connect to my Studio** | a laptop | Shows the same window and talks to the Studio's host over ssh. Runs no sessions of its own. |

You can change the role later with **Octopod › Change Role…**, or with **Change Role…** in Settings › General.

![The role picker on the Studio](../../Tests/MCUITests/__Snapshots__/AppViewTests/rolePickerStudio.role-studio-light.png)

## Set up the Studio

1. Choose **This Mac runs the sessions**.
2. Allow notifications when macOS asks.
3. Add the folders that hold your projects as sources in **Settings › Projects**, then add the suggested projects you work on (see [Projects and project sources](projects.md)).
4. Sign Claude Code or Codex in if they aren't yet (see [Agents and sign-in](agents-and-sign-in.md)).

The Studio registers Octopod as a login item, so the host is back after a restart. Settings › General › Studio shows whether that worked, for example "Octopod is a login item." or "Waiting for your approval in System Settings › General › Login Items." See [Health and housekeeping](health-and-housekeeping.md#keep-the-studio-available) for the other Studio switches.

Only one copy of Octopod can host on a Mac. A second copy says **Octopod is already hosting on this Mac.** and changes nothing.

### Let the laptop in

The laptop reaches the Studio only through ssh. On the Studio:

1. Turn on **System Settings › General › Sharing › Remote Login**, and allow only your user.
2. Use key authentication. Octopod never types a password for ssh.
3. To use the laptop away from home, put both Macs on the same [Tailscale](https://tailscale.com) network and use the Studio's Tailscale name as the host. Don't forward port 22 on your router.

**Settings › General › Remote access readiness** on the Studio checks these settings for you. It changes nothing: it shows a command to copy and run in Terminal for each item that needs fixing.

## Set up the laptop

1. In Terminal, check that `ssh you@studio true` works without any prompt. Accept the Studio's host key there once.
2. Open Octopod and choose **Connect to my Studio**.
3. Fill in:
   - **Studio (ssh)**: the Studio as `user@host`, for example `you@studio.your-tailnet.ts.net`.
   - **Control socket on the Studio**: filled in from the user name you type. Leave it unless you moved the host's folder.
4. Press **Continue**.

The form refuses a host with characters other than letters, digits, ".", "_" and "-", and a socket path that isn't absolute or contains quotes, "$", "~" or backslashes.

![The role picker on the laptop](../../Tests/MCUITests/__Snapshots__/AppViewTests/rolePickerLaptop.role-laptop-light.png)

At this point the laptop uses your own ssh key, which is a full shell on the Studio. Before you use the laptop away from home, give it a key that can only open Octopod: see [Connecting the laptop](connecting-the-laptop.md).

## The connection

The bottom of the sidebar shows the host and the state of the link: **connecting…**, **connected**, **reconnecting · attempt N** or **failed · reason**. Hover it to see the round trip time.

When the link drops, the laptop keeps showing what it last saw. After a second a small **Reconnecting…** chip appears at the top; it goes when the link is back. Before the laptop first reaches the Studio, and when the connection fails for good, a banner says so instead: **Offline — showing cached state from HH:MM** and **Decisions sync when the link is back.** See [Working offline](sessions.md#when-the-laptop-is-offline).

## The app lock (laptop)

On the laptop Octopod locks with Touch ID or your Mac's password:

- when it starts;
- when the Mac sleeps, wakes or its screen locks;
- after 15 minutes without a key or click in the app (change this in Settings › Security);
- when you lock it yourself (see below).

Locked, the window, Settings and the menu bar show nothing of your sessions. The lock screen says **Octopod is locked** and offers **Unlock**. Your sessions keep running on the Studio.

When the lock screen comes up (at launch, after sleep or wake, or after the idle time), Octopod asks for Touch ID at once, so you don't have to click **Unlock** first. It asks once. If you cancel, or Touch ID fails, the lock screen shows no warning and doesn't ask again by itself: click **Unlock**, or switch to another app and come back to Octopod, which asks again. While Octopod is in the background it doesn't ask; it asks when you bring it to the front. A Mac without Touch ID (or with no finger enrolled) asks only when you click **Unlock**, with your password.

### Locking it yourself

You can lock the app at any time while the lock is on:

- **Lock Octopod** at the bottom of the sidebar, above **Keep sidebar open**. With the sidebar collapsed it is the lock icon in the rail. Its tooltip is "Lock Octopod (⌃⌘L)".
- **Octopod › Lock Octopod** in the menu bar.
- ⌃⌘L, from anywhere in the window.
- **Lock Octopod** in the command palette (⌘K): type "lock".

Locking hides everything at once, as the idle lock does. Because you chose to lock, Octopod doesn't ask for Touch ID straight away: click **Unlock**, or switch to another app and come back, and it asks then.

When **Lock with Touch ID** is off in Settings › Security, the button, the menu item, the shortcut and the palette row are not offered. The Studio has none of them.

The Studio has no app lock. Settings › Security on the Studio says "The app lock is for the laptop."
