# Installing and updating

## What you need

- macOS 26 on Apple silicon, on every Mac that runs Octopod.
- On the Studio:
  - [Claude Code](https://code.claude.com) (`claude`), Codex (`codex`), or both;
  - tmux (`brew install tmux`).
- On the laptop: only ssh access to the Studio with a key. The Studio user's login shell must be zsh or bash (not fish).

The [README](../../README.md#requirements) lists where Octopod looks for `claude` and `tmux`.

## Install

1. Download `Octopod-MAJOR.MINOR.PATCH.zip` from the latest release on GitHub.
2. Unzip it and move **Octopod** to `/Applications`. Do this on the Studio and on the laptop.
3. Optional: check the download against `SHA256SUMS` from the same release:

   ```sh
   cd ~/Downloads && shasum -a 256 -c SHA256SUMS --ignore-missing
   ```

4. Open the app. macOS asks once whether to open an app downloaded from the Internet.

The app is signed and notarised. If macOS says it cannot verify the app, don't bypass the warning: delete the copy and download it again.

Then continue with [First run and roles](first-run-and-roles.md).

### If you used AI Mission Control before

Octopod used to be called *AI Mission Control*. Nothing needs redoing: on its first start the app moves its data to the new name. Running sessions, the laptop's pairing, settings, keychain items, notifications and the login item keep working. A copy updated in place may still be called *AI Mission Control.app* in `/Applications`; you can rename it to *Octopod.app*.

## Updates

You install once. Later versions arrive through the built-in updater.

- Octopod checks once a day. Turn this off or on in **Settings › Updates › Check for updates automatically**.
- **Octopod › Check for Updates…** (or **Check Now** in Settings › Updates) checks straight away.
- You are always asked before anything installs. An update installs only if it carries a valid signature from the project's release key.

When an update is ready, Octopod asks **Install the update and restart?**

- **Install & Restart Now** installs and restarts the app.
- **Install on Quit** waits until you quit. Until then, **Octopod › Install Update & Restart Now** installs it whenever you are ready.

On the Studio the question also says how many decisions are pending, for example "1 decision is pending — it will survive the restart." Pending decisions and running sessions survive the restart.

A development build (built from source) never updates itself. Settings › Updates then says "Updates are off in this build."

### After an update on the Studio

Running sessions keep the agent build they started with. To move a session to a newer Claude Code or Codex, see [Restarting a session to apply an update](sessions.md#restart-a-session-to-apply-an-update).

The laptop and the Studio should run the same Octopod version. If the Studio runs a newer version whose protocol the laptop doesn't speak, the laptop stops connecting and says **Update Octopod on this Mac**.
