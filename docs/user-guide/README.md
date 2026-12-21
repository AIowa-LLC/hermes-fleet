# Hermes Fleet user guide

This guide explains how to use Hermes Fleet on iPhone and iPad, one page per
area. It is written for people who use the app, not for people who build it.
It describes the app as it is on `main` (version 0.2.0, build 104). Where a
feature first ships in build 104, the page says so, because the public
TestFlight build before it (0.2.0 build 103) does not have it.

The pages are written so they can be copied onto the website's docs section
as they are. See [`../website/`](../website/README.md) for how they map to the
site.

## Pages

1. [Get connected](connect-and-sign-in.md): pairing your first gateway, the
   other sign-in methods, and the server key check.
2. [Chats, search and attachments](chats-search-and-attachments.md): chats,
   long chats, searching every gateway, photos, scans, files and voice notes.
3. [Voice and CarPlay](voice-and-carplay.md): dictation, spoken replies,
   hands-free voice and the CarPlay screens.
4. [Approvals, Inbox and notifications](approvals-inbox-and-notifications.md):
   approving and denying commands, risk badges, the Inbox, and what
   notifications can and can't do today.
5. [Widget, Shortcuts and links](widget-shortcuts-and-links.md): the Fleet
   status widget, the Shortcuts action and the `hermes-fleet://` links.
6. [Terminal](terminal.md): the SSH shell on a gateway's machine.
7. [Settings, security and privacy](settings-security-and-privacy.md): every
   setting, its default, App Lock, themes and icons, local data, and Report a
   Problem.
8. [Fleet, Live Ops, bots and groups](fleet-live-ops-bots-groups.md): the
   Fleet home, Gateway Detail, Live Ops, Bots, Groups, Scheduled and Kanban.
9. [What your gateway needs](gateway-requirements.md): for whoever runs the
   Hermes machine. Which gateway routes and plugins each feature needs.
10. [Limits and known issues](limits-and-known-issues.md): what the app does
    not do yet, and the open problems in the current build.

## What you need

- An iPhone or iPad on iOS 26.0 or later. CarPlay voice needs iOS 26.4.
- A Hermes Agent gateway that you run, reachable from the phone. Hermes Fleet
  talks to your gateways directly. It has no account of its own and no
  AIowa server in the middle.
- The app is in English only.

## Where builds come from

Hermes Fleet is in public TestFlight beta and is not on the App Store yet.
[`../../RELEASES.md`](../../RELEASES.md) lists each distributed build and its
source commit.
