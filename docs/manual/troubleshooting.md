# Troubleshooting

> **Being rebuilt.** Parts of this page cover how sessions run today, which is being rebuilt; see the [structured sessions design](../superpowers/specs/2026-11-29-structured-sessions-design.md).

## The laptop doesn't connect

The sidebar shows **failed · reason** or keeps **reconnecting · attempt N**.

- In Terminal on the laptop, check that `ssh you@studio true` works with no prompt. Octopod never types a password or accepts a new host key for you.
- Check that the Studio is awake and on the same Tailscale network, and that **Remote Login** is on. **Settings › General › Remote access readiness** on the Studio checks this.
- With **Use only the app’s key** on: the key or the pinned host key may be missing, or the Studio's host key changed. Go through [Connecting the laptop](connecting-the-laptop.md) again.
- With **Allowed networks** set: the laptop's address must be in one of them. On Wi-Fi without Tailscale, add your home network.
- **Update Octopod on this Mac**: the Studio runs a newer Octopod. Update the laptop.

## The link is slow, or drops

- When the link dies (the lid closes, Wi-Fi drops, the Studio sleeps), the laptop notices within about 8 seconds and the sidebar shows **reconnecting · attempt N**. A **Reconnecting…** chip shows at the top of the window. You can keep typing; messages wait and go once the Studio is back (see [While the Studio is out of reach](conversation-and-composer.md#while-the-studio-is-out-of-reach)).
- It then tries again after a quarter second, and at most every 3 seconds. After about half a minute without success it tries every 20 seconds. When the Mac wakes or the network changes, it checks the link at once.
- With a Studio that runs an older Octopod, noticing a dead link takes up to 45 seconds.
- On a slow link, approvals and your own actions go ahead of downloads, uploads and conversation history. A large download, a diff or a project logo makes other things slower, but it does not hold up an approval card.
- On a slow link a reply that is being written updates less often, in larger steps. Each update shows the reply as it stands, and when the reply is done it is sent whole once more, so what you read is exactly what the agent wrote. On a link too slow for the reply itself (a weak mobile connection), the reply falls behind, but approval cards still arrive within about a second. When the link is good again it updates smoothly.
- With a Studio or a laptop that runs an older Octopod, a reply being written updates about four times a second, and a large diff or logo can hold an approval card back for a few seconds.
- "Not connected to the host — couldn’t send." can also mean the link stopped taking data. Wait for **connected** and send again.

## The Studio doesn't start the host

- **Octopod is already hosting on this Mac.** Another copy runs. Quit it, or use that one.
- **Octopod can’t start**, with a reason. For example, the host's folder must be a private folder owned by you. Details are in Console, under Octopod › host.

## A request didn't show up, or the agent asks in its terminal

When anything goes wrong on the way to you (an error, a timeout), Octopod allows nothing. The agent waits, and the session keeps showing that it works. Interrupt the turn (Esc) and send your message again, or open the session in a terminal (⌘T) and continue there.

## A card has no Approve button

The command is cut, spans lines or has hidden characters. Press **Open full command**, read it, then Approve. A request marked **too long to review here · answer in the terminal** can only be denied in Octopod; approve it in the terminal if you want it.

## "Not done: …" or "Not approved: …" from the laptop

Some requests need a Touch ID confirmation from the laptop (see [Touch ID confirmations](connecting-the-laptop.md#touch-id-confirmations)).

- "Not done: this laptop has no approval key on the Studio." Make the key again in Settings › Security and authorize it on the Studio.
- "Not done: the confirmation expired. Try again." Confirmations last two minutes.
- "Not approved: wait for the Studio to reconnect, then approve." Signed approvals aren't queued offline.
- "Not approved: this version of Octopod cannot show the whole request. Update it, or deny." The laptop's copy of Octopod is older than the Studio's. Update it.

## The session is stuck

- The agent shows a screen Octopod doesn't offer: open the session in a terminal (⌘T) and answer it there.
- A message shows **May not have been received**: open the session in a terminal (⌘T) to see what the agent got.
- A **Session seems stuck** card: the session has had no update for a while. Look at the terminal, or press **Interrupt** (⌘.).
- The agent's sign-in ended: press **Sign in** on the banner (see [Agents and sign-in](agents-and-sign-in.md)).
- "Octopod is still reading what this session's agent did while Octopod was away. Try again in a moment.": after a restart of the Studio, Octopod reads what an agent that ended meanwhile did before the session takes a message, a restart, an end or a terminal. Usually this takes a second or two. Send again shortly.

## A session doesn't start

New session stays open and says why above its buttons. What to do:

- "Codex doesn't trust ~/…, so it refuses Allow everything there.": Codex runs **Allow everything** only in a folder it trusts. Use **Trust this folder in Codex…** or **Use Rules engine instead** in the Permissions step (see [Codex and folders it doesn't trust](sessions.md#codex-and-folders-it-doesnt-trust)).
- "could not start session: Codex is not signed in on the Studio.": sign Codex in (see [Agents and sign-in](agents-and-sign-in.md)).
- "could not start session: This session would bill an API key, so it was stopped.": the agent is signed in with an API key. Sign in with the subscription instead.
- "could not start session: This version of the agent is not supported. …": update the agent on the Studio.
- "could not start session: The agent did not answer in time." or another reason: try again; if it keeps failing, the Studio's log says more.
- **Allow everything** is off with **A new worktree is a folder Codex doesn't trust yet**: turn **Separate worktree** off under **Options**, or use the Rules engine.

## "This conversation is still open in the terminal session …"

A terminal from before the update still runs that conversation, and Octopod won't start a second agent on it. Press **End** on that row of the banner at the top of the window, then resume again. See [Terminal sessions from before the update](health-and-housekeeping.md#terminal-sessions-from-before-the-update).

If **End** says "the terminal session changed, so nothing was ended", the terminal was replaced since Octopod listed it; the banner now shows it as it is. Press **End** again.

## "Update Octopod on this laptop"

The Studio's Octopod is newer than the laptop's, and asks for Touch ID confirmations the laptop's copy cannot make. Three things then fail until you update Octopod on the laptop (see [Installing and updating](installing-and-updating.md)):

- **The Studio's terminal doesn't show.** A session open in a terminal, or Claude's sign-in, ends with "mc-relay: this Studio needs Touch ID to show its terminal, which this laptop's Octopod cannot ask for. Update Octopod on this laptop."
- **A note isn't saved, changed or deleted.** Adding, editing, checking or deleting a Supervisor note says "Not done: this Studio needs a newer Touch ID confirmation than this laptop's Octopod makes. Update Octopod on this laptop."
- **A session in Accept edits or Allow everything doesn't start or resume**, with the same message.

## The terminal view doesn't open

**Can’t open this session** says why:

- "tmux isn’t installed on this Mac": install it with `brew install tmux`.
- "The app’s SSH key or the Studio’s pinned host key is missing": set them up again in Settings › Security.
- The session's name isn't safe to pass to tmux, so the view stays closed. The conversation still works.

On the laptop, the terminal also needs **Live terminal view** on the laptop's line on the Studio, and a Touch ID confirmation each time it shows. When the Studio refuses, the terminal ends with "mc-relay: the Studio refused this terminal:" and the Studio's reason, for example that the confirmation was already used or expired, or that the window is not one Octopod opened. Show the terminal again to confirm afresh.

## A port doesn't open on the laptop

- "The app’s SSH key isn’t set up — finish Settings › Security first."
- "At most 8 ports can be forwarded at once — stop one first."
- "Port N can’t be forwarded.": no live session listens on it now.

## No phone pushes

- Check **Push to my phone** is on and saved on the Studio, and that the phone subscribes to the same topic on the same server.
- **Approve from phone**: **Send Test Push** checks the whole round trip. "Phone approvals aren’t running. See Console (Octopod › host)." means the Studio couldn't start them.

## The supervisor does nothing

Its chip or Settings › Supervisor shows why: **Not configured** (no key, no cap or no billing day), or **Stopped** (past the hard stop until the next billing day).

## Updates don't arrive

A build made from source never updates itself ("Updates are off in this build."). Install a release.

## Scrolling is choppy, or the laptop runs hot

Turn on performance diagnostics and send the log:

1. Open **Settings › General**, and under **Troubleshooting** turn on **Performance diagnostics**. (Or start Octopod from Terminal with `open -a Octopod --args -MissionControl.performanceDiagnostics YES`.)
2. Do what feels slow for about 10 seconds: for example, scroll a long conversation up and down.
3. Turn **Performance diagnostics** off.
4. Click **Show in Finder** under the switch and send `client-perf.log` (and `client-perf.1.log`, if there is one). On a laptop it is in `~/Library/Logs/Octopod`; on the Studio it is in `~/Library/Application Support/Octopod/logs`, beside the host's own log. Settings shows the exact path. It holds one line per second: the page, the window's size, the display's refresh rate, frames that came late, how often the window was laid out, which parts were drawn, and how many messages went to and came from the Studio, by kind. It holds no message text, file names or keys.

Diagnostics cost a little while on. The log stops at 2 MiB and the oldest lines go first.

## Logs

The Studio's host logs go to the macOS Console, under the subsystem Octopod, category host.
