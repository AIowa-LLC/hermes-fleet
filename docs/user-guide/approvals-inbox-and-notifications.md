# Approvals, Inbox and notifications

## Approving a command

When an agent wants to run a command that needs your OK, an approval card
appears in the chat. The card shows which gateway, bot, working folder and
chat the request came from. These come from the app's own record of the
chat, not from the request, so a request can't pretend to be from somewhere
else.

- **Deny** is one tap and never asks for Face ID.
- **Approve** asks for Face ID, or your passcode if Face ID isn't available.
  You can approve once, for this chat, or always (a saved rule), depending
  on what the gateway offers.
- A long command shows its last few lines. **Approve** stays off until you
  open **Review full command** and read to the end, or tap
  **I reviewed the full command**.
- Text the gateway sends as a reason is labelled as untrusted, because it
  comes from the agent.
- **Risk badges** (build 104): when the gateway rates a tool call, the card
  shows **Low**, **Medium** or **High**.

The same Face ID check guards sudo passwords and secrets the agent asks you
for, turning **YOLO** on for a chat (which approves everything in it), choosing
**Approve always**, turning App Lock off, and allowing CarPlay while locked.
Turning things off and denying never ask. A phone with no passcode can't do
these checks, so those actions stay blocked until you set one.

Agents can also ask questions (one answer, several answers, or a batch) and
ask for a sudo password or a secret. Secrets are typed into a secure field
and are never saved, logged or added to the chat.

If the agent withdraws a request (it timed out, you answered it somewhere
else), the card just goes away. That is never recorded as a denial.

## Inbox

**Inbox** in the drawer collects everything waiting on you across all
gateways: approvals, questions, sudo prompts and secret requests. The
**Decision log** shows what you answered. The app keeps up to 200 open items,
200 finished items, and 500 decision records for 30 days, on this phone only.

## Notifications

### Approval notifications (on this phone)

**Settings › Notifications › Approval notifications** shows a notification
for each new Inbox item. It is off by default.

- The notification says which agent needs you, not the command. **Show
  request details** adds a short version of the command, and is unavailable
  while App Lock is on.
- **Deny** works from the notification without unlocking the app. It only
  sends if the gateway is still connected. If it can't send, the notification
  says so.
- **Review** (or tapping the notification) opens the item in the app.
  Approving always happens in the app, with the full review and Face ID.
- Questions, sudo and secret prompts open the item when tapped.

These notifications are made by the app itself while it is connected to your
gateways. With App Lock on (the default), the app closes its gateway
connections as soon as it goes to the background, so in practice the
notifications only arrive while the app is open. With App Lock off, the
connections stay open for 25 seconds after you leave the app (build 104).

### Push notifications

Push notifications that reach you when the app is closed are not available
yet. Build 104 contains the code for encrypted push through a self-hosted
relay, but the Push section in Settings is hidden, because no relay is
offered and the reporting plugin release it needs isn't published. See
[Limits and known issues](limits-and-known-issues.md).
