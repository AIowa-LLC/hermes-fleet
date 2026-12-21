# Fleet, Live Ops, bots and groups

The app's main places are **Bots, Chats, Groups, Scheduled, Kanban, Fleet,
Settings** and **About**. On iPhone they live in the drawer (swipe from the
left edge or tap the menu button), which also holds **Inbox**, **Artifacts**
and your recent chats. On iPad they show as a sidebar.

## Fleet

**Fleet** is the glance screen for all your machines.

- **Your fleet** strip: how many gateways are connected and how many bots
  are known.
- **Needs You**: items waiting on you that the app has actually seen. If the
  app can't see every gateway, it says "N known items" instead of looking
  empty.
- **Active Now**: bots that are really working right now. A recent heartbeat
  shows as "Recent worker activity", not as running.
- **Continue**: places you opened recently on this phone (up to 50, kept 30
  days).
- One row per gateway with its connection state.

The app never shows "0" or "all quiet" when it simply doesn't know.

## Gateway Detail

Tap a gateway for its own screen: who it is, connect and disconnect, its
current work, what needs you there, and rows for its Bots, Groups, Projects,
Kanban, Schedules, Skills, Memory and Connection health. **Terminal** opens an
SSH shell on that machine (see [Terminal](terminal.md)).

## Live Ops

Live Ops shows running operations, their subagent trees and timelines, and
approvals across gateways. It needs the **Fleet Live Reporting** plugin on
each Hermes machine, because Hermes Desktop runs a separate backend per
profile and the stock gateway can't see the others.

In the app, open **Set up Live Operations** (shown when reporting is missing),
or **Live Operations setup** on the Fleet or Gateway Detail screen. It gives a
download link, restart steps and **Check reporting**. A connected status
needs a fresh report from the gateway, not just a connected machine.

The setup screen's download link currently points to a 0.3.0 release that
isn't published yet. See [Limits and known issues](limits-and-known-issues.md).

## Bots

**Bots** lists every bot on every gateway. Bots with the same name on
different gateways stay separate.

- Create, edit and delete bots: name, description, model, SOUL, skills,
  toolsets and MCP servers.
- Sort the list into sections, hide bots, and pin them to the top.
- Set an avatar, upload one, or generate a portrait and confirm it.
- Each bot has one continuous **Bot Chat**. In Bot Chat, `/new` and `/reset`
  become `/compact`, so the bot never silently loses its context.
- Type `@` to mention another bot. When two bots share a name, the gateway is
  added, for example `@researcher-mac`.
- **Bot Routines** set a bot to run on a schedule.

## Groups

**Groups** holds group rooms across gateways, apart from ordinary chats. You
can filter by gateway, search by group or member, and start a new group.
Rooms that span gateways are linked gateway to gateway (RoomLink); the phone
doesn't relay messages in the background. Linked rooms are text only.

## Scheduled, Kanban, Projects, Skills and Memory

What these screens can do depends on the gateway.

- **Scheduled**: view and manage scheduled (cron) jobs.
- **Kanban**: view the board, and create, update or move tasks when the
  gateway allows it. Otherwise the board is read-only. A change that fails
  is never shown as saved.
- **Projects**, **Skills** and **Memory**: browse, and change where the
  gateway allows it.
