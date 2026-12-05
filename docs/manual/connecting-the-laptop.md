# Connecting the laptop

Out of the box the laptop connects with your own ssh key. That key is a full shell on the Studio. **Settings › Security** replaces it with a key that can only open Octopod, pins the Studio's host key, and gives the laptop a Touch ID key for sensitive requests.

Do this once, before you use the laptop away from home. You need both Macs at hand.

![Settings › Security on the laptop](../../Tests/MCUITests/__Snapshots__/SecurityViewTests/setupAssistant.settings-security-laptop-light.png)

## 1. Make the app's key (laptop)

In **Settings › Security › This app’s own SSH key**, step 1 **Make a key only this app uses**, press **Create Key**.

This makes two keys on the laptop:

- an ssh key that only Octopod uses;
- an approval key in the Mac's Secure Enclave, used to confirm sensitive requests with Touch ID (see [Touch ID confirmations](#touch-id-confirmations)). A Mac without a Secure Enclave gets only the ssh key.

**Copy Public Key** then copies both public halves, ready to paste on the Studio.

## 2. Pin the Studio (laptop)

In step 2 **Pin your Studio**:

1. Press **Fetch Host Key**. The laptop shows the Studio's host key fingerprint.
2. On the Studio, run `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` in Terminal.
3. If the two fingerprints are the same, press **It Matches**. If not, press **Discard** and find out why before you go on.

From now on the laptop trusts only this host key for the Studio.

## 3. Authorize the key (Studio)

Step 3 **Authorize the key on the Studio** offers two ways.

- **Paste the key on the Studio.** On the laptop press **Copy Public Key**. On the Studio open **Settings › Security › Authorize a laptop**, paste it into **The laptop’s public key**, and press **Install on This Mac**.
- **Paste a command.** On the laptop press **Copy Command**, and paste it into Terminal on the Studio.

Either way, one line is added to `~/.ssh/authorized_keys` on the Studio, and the old file is kept as a backup next to it. The Studio confirms with "Added to ~/.ssh/authorized_keys on this Mac.", "Replaced this key’s earlier line. The old file was kept as a backup next to it." or "This exact line is already installed." Installing asks for Touch ID or the password on the Studio.

The line lets the key do three things only: talk to Octopod, attach to a terminal Octopod opened (a session open in a terminal, or Claude's sign-in) after a Touch ID confirmation on the laptop, and forward a live session's dev-server port. It never gives a shell. A laptop without an approval key can't show a Studio's terminal.

Before you install, you can change what the line allows:

- **Allowed networks**: the addresses the key works from. The default is Tailscale's ranges. Add your home network (for example `192.168.1.0/24`) to connect on Wi-Fi without Tailscale. Empty means any address.
- **Live terminal view**: lets the key attach to a session's terminal. Untick it for a key that should only approve and send text.
- **Port forwarding to the Studio’s own ports**: general ssh port forwarding for other tools. Octopod doesn't need it to open a session's dev server, and it opens every local service on the Studio to the key. Leave it off unless you need it.

**Copy Line** copies the finished line if you prefer to add it yourself.

## 4. Use only the app's key (laptop)

In step 4 **Connect with this key only**, turn on **Use only the app’s key**. From the next connection ssh offers no other key and no agent, and trusts only the pinned Studio. If the key or the pin is missing, the laptop refuses to connect.

Then remove your personal key's line from the Studio's `authorized_keys` if the laptop no longer needs a shell there.

Also restrict your Tailscale network so that only the laptop reaches the Studio's port 22, and leave key expiry on. Then a lost laptop can be cut off from the Tailscale admin console.

## Touch ID confirmations

With the approval key in place, the Studio accepts some requests from the laptop only with a fresh Touch ID confirmation:

- approving a request the rules always send to you (a "dangerous" request);
- starting or resuming a session in **Accept edits**, **Plan** or **Allow everything** mode, and resuming an interrupted session (**Resume**, the restart banner) that runs in **Accept edits** or **Allow everything**;
- switching a running session to **Allow everything**;
- **Approve for this session** on any request;
- opening a session in a terminal (**Open in terminal**), and each time the laptop shows a terminal of the Studio: a session open in a terminal, or Claude's sign-in. Touch ID confirms that one terminal; if you cancel, the terminal stays closed and says why;
- adding or removing a project source;
- **Delete for good** on a recent cleanup (deleting a folder from the Studio's Trash);
- signing an agent in on the Studio: Claude's **Open sign-in in terminal**, and Codex's sign-in;
- **Update** on an agent's card;
- adding, editing, confirming (**check**) or deleting a Supervisor note, for exactly that note and text;
- waking a session in **Accept edits** or **Allow everything** whose agent isn't running (after the Studio restarted, for example): the first message, command or restart you send it, or a supervisor card that acts on it, asks for Touch ID once ("wake a session that does not ask first"), then goes. Messages you send while the prompt is up go with it. If you cancel, nothing is sent and the messages show as not delivered, with **Send again**. Once the agent runs, nothing more is asked.

The laptop asks for Touch ID (or the password) at the moment you do it. A confirmation is good for that one request, once, for two minutes, also across a restart of Octopod on the Studio ("Not done: that confirmation was already used."). If the Studio cannot record it, it refuses: "Not done: the Studio could not record the confirmation. Try again." If you cancel, the toast says "Not sent: confirming it with Touch ID is required." or "Not approved: authentication is required."

If the laptop's line on the Studio has no approval key (for example, it was made by an older version), the Studio refuses these requests with "Not done: this laptop has no approval key on the Studio. Set up access again in Settings › Security." Make the key again and re-authorize it.

A signed approval is never queued while the link is down: "Not approved: wait for the Studio to reconnect, then approve."

**Ask again before approving** in the app lock settings is separate from this. See [Approvals](approvals.md#touch-id-before-approving).

## New devices

The Studio records every device that connects with the app's key: its address, key fingerprint and when it connected.

- The first time a device connects, you are told on the Studio, on every connected laptop and by phone push: "A new device connected from ADDRESS. Review it in Settings › Security on the Studio."
- **Settings › Security › Connected devices** on the Studio lists them. Press **Refresh** to reload.
- Each device shows how to revoke it: "To revoke: on this Mac, delete the line of ~/.ssh/authorized_keys that contains “--key FINGERPRINT”."
- A device that used a key Octopod didn't set up is flagged: check `~/.ssh/authorized_keys` for keys you don't recognise.

![Settings › Security on the Studio](../../Tests/MCUITests/__Snapshots__/SecurityViewTests/studioSecurity.settings-security-studio-light.png)

## Signing the agents in from the laptop

Claude Code and Codex run on the Studio, so they are signed in there. You can do it from the laptop too: see [Agents and sign-in](agents-and-sign-in.md).
