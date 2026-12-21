# What your gateway needs

This page is for whoever runs the Hermes machine. Hermes Fleet only shows a
feature when the gateway really offers it. If a route is missing, the app
says so instead of pretending.

## The basics

- A Hermes Agent gateway reachable from the phone. Use HTTPS, especially off
  your home network. The app checks the server's key the first time and
  refuses a changed key.
- For link pairing (`/fleet pair`, `hermes fleet pair`): the
  **hermes-fleet-connector** plugin, version 0.3.0, on Hermes 0.21.6 or later
  with an HTTPS address the machine can reach itself (for example a Tailscale
  Serve address). See the connector's own README.
- For hosting choices (Tailscale, a VPS, a home server), see the website's
  **Hosting a Hermes gateway** page.

## Feature by feature

| Feature | The gateway needs | Without it |
| --- | --- | --- |
| Chats, approvals, bots | The standard gateway WebSocket and REST APIs | Nothing works |
| Sign in with OAuth | `native_pkce` listed in `auth_flows` from `/api/status` | The OAuth choice fails with an explanation |
| Search across gateways (build 104) | `GET /api/sessions/search` | That gateway is counted in "Searched N of M" |
| Load earlier in long chats (build 104) | `GET /api/sessions/{id}/messages` | Long chats use the older full load |
| Risk badges (build 104) | `tool.output_risk` on tool events | No badge |
| Live Ops | The Fleet Live Reporting plugin (`GET /api/plugins/fleet-liveops/snapshot`) | Live Ops shows reporting as missing |
| Kanban edits | The Kanban plugin's board operator | Kanban is read-only |
| Generated images | The gateway's media API (`/api/media`) | Images don't load inline |
| Push notifications | Fleet Live Reporting 0.3.0 with push on, plus your own push relay | Not offered in current builds |
| Terminal (build 104) | SSH on the machine, with the phone's key in `~/.ssh/authorized_keys` | Terminal can't sign in |

## Gateways paired through the connector

When you pair with a link, the app reaches the gateway's REST API through the
connector, and the connector only passes on routes it knows: media, scheduled
jobs, Live Ops reporting and the Kanban routes the app uses.

Version 0.3.0 of the connector doesn't pass on the search, long-chat paging
or push routes. On a connector-paired gateway, expect search to report that
gateway as not searched, and long chats to use the older full load. This
comes from reading the connector's code and hasn't been tested on a live
gateway yet. A gateway you added by hand, signed in directly, isn't affected.
