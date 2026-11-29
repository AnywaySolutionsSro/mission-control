# Notifications

Octopod tells you when a session waits on you in three ways: macOS notifications on each Mac, the menu bar item, and optional pushes to your phone through [ntfy](https://ntfy.sh).

## What counts as needing you

| Kind | When |
|---|---|
| **Approval needed** | A decision is waiting for Approve or Deny. |
| **Waiting on you** | A session waits for your answer to a question. |
| **Session errored** | A turn failed, the session's agent crashed, or the Studio paused sessions because its disk is full (one push for the whole Studio). |
| **Login required** | The agent has to log in again. |
| **Usage limit reached** | A usage or rate limit stopped the session. |
| **Needs the terminal** | A session is on a screen only the terminal can answer. |
| **Turn finished** | A turn ended and its result is ready to review. |
| **Session seems stuck** | A session has been working with no update for a while (10 minutes unless you change it). |

Each kind also appears as a card in the Inbox and on Home, with a button to deal with it: **Review**, **Open Session**, **Open Terminal** or **Log In…**.

![The kinds of card](../../Tests/MCUITests/__Snapshots__/AttentionViewTests/everyKind.needs-you-kinds-light.png)

## On this Mac

In **Settings › Notifications**:

- **Notify me when a session waits** turns macOS notifications on or off.
- **Notify me about** has a switch for each kind. All are on at first.
- **Stuck after** sets when a quiet working session counts as stuck (1 to 240 minutes).

These settings belong to each Mac: the Studio and the laptop can differ.

How notifications behave:

- No notification is shown while Octopod is in front with the Inbox open.
- An approval notification for a short shell command shows the command and offers **Approve** and **Deny**. Any other request offers only **Open**, so you review it in the window.
- Other kinds offer **Open**. At most one notification per session and kind is shown every two minutes.
- A notification disappears when its request is answered elsewhere.
- Urgent suggestions (a security update for macOS, the disk nearly full) notify at most once each and once a day for each kind; **Notify me of urgent suggestions** in **Settings › Supervisor** turns them off. See [Suggestions](suggestions.md#notifications).
- You are also told when a new device connects to the Studio, and when automatic housekeeping freed space by itself. That one is silent: one line, no sound and no buttons.

Allow notifications for Octopod in **System Settings › Notifications** if macOS doesn't show them.

## Phone push (ntfy)

The Studio can send a short push to your phone when something needs you. Set it up on the Studio; the laptop's settings say "Phone pushes are sent by the Studio. Set them up in Settings there."

1. Install the ntfy app on your phone.
2. On the Studio, open **Settings › Notifications › Phone push (ntfy)**.
3. Turn on **Push to my phone**.
4. Leave **Server** as `https://ntfy.sh`, or enter your own ntfy server (https only).
5. The **Topic** is a random name made for you. **Generate New** makes another.
6. Under **Push for**, pick the kinds to push. At first: approvals, questions, errors and logins.
7. Press **Save**.
8. In the ntfy app, subscribe to the same topic on the same server.

The save bar says "Saved and applied to the running host." or "Saved. Applies when the host next starts."

What a push contains: the project and the kind only, at most 120 characters. Never tool input or conversation text, and no command, except the test commands that [Approve from phone](approvals.md#approving-from-the-phone) may approve. The topic is the only secret: anyone who knows it can read the pushes. A private or self-hosted ntfy server keeps them more private.

To answer requests from the phone, see [Approving from the phone](approvals.md#approving-from-the-phone).

![Settings › Notifications on the Studio](../../Tests/MCUITests/__Snapshots__/SettingsViewTests/notificationsOnTheStudio.settings-notifications-light.png)
