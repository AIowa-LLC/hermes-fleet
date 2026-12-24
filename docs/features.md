# Feature guide

Hermes Fleet exposes Hermes fleet and session controls in a native iOS interface. Availability can vary with the capabilities provided by a connected gateway. This guide describes source behavior; [`../RELEASES.md`](../RELEASES.md) identifies the source commit and status recorded for each distributed build.

## Navigation surfaces

The app has eight top-level destinations — **Bots, Chats, Groups, Scheduled, Kanban, Fleet, Settings, About** — with separate navigation state and explicit screen ownership. Shared links select the canonical owner and open the target there, including rooms selected from the Bots roster. Command Center is a global search-and-jump sheet. See [`navigation.md`](navigation.md) for the ownership and restoration model.

## Fleet and gateways

- register, edit, test, and remove gateways
- removing a gateway also purges its device-local data: cached transcripts, watermarks, replay epoch, health stats, Learning/Projects snapshots, launch cache, room drafts, and phone-bridged rooms with a member on it (pins are kept as unavailable shortcuts by policy); a failed purge is recorded in diagnostics and never blocks the removal
- if the local cache store cannot be opened at launch, the old files are quarantined (protected, backup-excluded, one generation), saved gateways are salvaged into a fresh store when readable, a type-only diagnostics entry is recorded, and the Gateways tab shows a non-blocking notice; the store is versioned (`FleetSchemaV1`) so existing installs open unchanged
- sign-in strategies for a manually added gateway: None, Session Token, Bearer Token, Loopback Token, Username & Password, and Sign in with OAuth (native PKCE in the system browser, offered when the gateway's `/api/status` lists `native_pkce` in `auth_flows`; tokens kept in the Keychain; #201). Paired gateways use a Fleet device credential. Issue #61 stays open only for live staging acceptance
- a gateway that drops is retried with fast backoff, then probed every 30 seconds while the app is in the foreground, so it reconnects on its own when it returns (#222); see [`connection-recovery.md`](connection-recovery.md)
- connection lifecycle and reconnect controls
- multi-gateway roster aggregation
- bot and session discovery
- per-gateway health information
- Owner-authenticated phone enrollment with advanced manual/legacy QR setup
- **Gateway Detail** — per-machine cockpit: identity, contextual connection controls, current work, the machine's Needs You item, and dense resource rows (Bots, Groups, Projects, Kanban, Schedules, Skills, Memory, Connection)
- **Terminal** — an SSH shell on the machine a gateway runs on, opened from Gateway Detail. Sign-in uses an Ed25519 key made on this iPhone (copy its `authorized_keys` line from the Terminal screen); passwords are never asked for or stored. The first connection shows the server's key fingerprint and asks before trusting it; a later key change is refused until you forget the saved key. Host, port and user name are remembered per gateway. Servers can't read or write the clipboard or open links. Built on swift-nio-ssh and SwiftTerm.

## Fleet Home and coverage honesty

The Fleet tab is a glance surface: a compact fact strip, Needs You, Active Now, Continue, gateway summary rows, and connection activity. Its coverage is deliberately bounded:

- **Needs You is known-items only.** It lists already-observed actionable items — classified gateway authentication/configuration failures plus attention observed in rooms this phone has opened. Unobserved rooms contribute nothing; when gateway coverage is incomplete the section is labeled "N known items" rather than reading as a complete (empty) inbox. Live Ops adds reported approval items from supporting gateways; missing or stale reporting remains explicit.
- **Active Now is real execution only.** Working/thinking/using-tool states come from actual roster signals; a recent worker heartbeat renders as "Recent worker activity", never as executing. Supporting gateways also report Live Ops operations, subagent trees, and timelines. Missing, stale, disconnected, or unsupported coverage stays explicit; unseen bots are not claimed to be idle.
- **Continue is device-local.** A recent-open index stored on this phone (at most 50 references, 30-day retention, pruned when gateways are removed or destinations tombstone). It is not synchronized across devices and implies nothing about other clients.
- **Unknown never renders as zero.** Not-yet-loaded bot counts, partial outages, and unclassifiable gateways display as unknown or partial — never as "0" or "all quiet".

## Live Ops

Fleet Home observes operations and Needs You approvals across reporting gateways.
Operation Detail shows one operation, its subagent tree, and timeline. Approval
actions use the same presence gate (Face ID with passcode fallback); child controls require verified session
attachment. Desktop reporting requires the optional Hermes reporting plugin;
see [setup and coverage](../integrations/hermes-liveops/README.md). Since plugin
0.3.0 the same plugin can also send end-to-end encrypted push notifications
(approval, clarify, turn end, cron) through the content-blind relay. The app's
device registration shipped in #240, but Settings shows Push only in builds that
set `FLEET_PUSH_RELAY_URL` (or on an install that already turned it on). Build
104 leaves it empty, so push is not offered; see
[Push notifications](../integrations/hermes-liveops/README.md#push-notifications).
The in-app setup link targets the `fleet-liveops-v0.3.0` release, which is not
published yet (only `fleet-liveops-v0.2.0` is).

## Code blocks in assistant replies

Top-level fenced code (opening fence in column 0) renders in a Fleet-owned opaque
card; fences nested in lists or quotes keep the renderer's card, restyled with the
same palette. The card shows:

- a language label taken verbatim from the fence info string (`python title=x`
  shows `python`); no label when the fence declares none, and the language is
  never guessed
- a Copy button (44 pt target, VoiceOver label "Copy code", identifier
  `fleet.conversation.code.copy`) that copies the exact text received so far,
  is disabled while the block is empty, plays a success haptic, and briefly
  shows a check (no symbol animation under Reduce Motion). The copy is
  device-local (`localOnly`) and expires after 5 minutes
- horizontal scrolling instead of wrapping, with edge fades only while the line
  overflows; selection stays enabled
- syntax colors chosen from the card itself (dark-card or light-card palette),
  corrected to 4.5:1 (7:1 under Increase Contrast) against the card, with a
  monochrome fallback when no token color can meet the gate

## Conversations

- Chats and drawer Recents apply Hermes Desktop's human-facing Recents rules
  within each gateway/profile and order conversations by last activity.
  Scheduled runs and external messaging threads belong to their own surfaces
  and do not appear as duplicate chats.
- search every conversation on every gateway from Chats: the gateway searches
  titles and message text (`GET /api/sessions/search`), and matches that are
  not already listed show under "On your gateways" with the matching text and
  open in their bot. Typing is debounced, a newer query cancels the older one,
  and a gateway that can't search is named in "Searched 2 of 3 gateways"
  rather than treated as having no matches. Queries are never logged.
- Fleet status widget for the Home Screen (small and medium) and Lock Screen:
  how many bots need you and how many are working, per gateway on the medium
  size. It reads the app's redacted snapshot (counts and gateway names, "Gateway
  N" while App Lock is on), never the network, and opens the approvals inbox
  when something needs you. Families: `systemSmall`, `systemMedium`,
  `accessoryCircular`, `accessoryRectangular`, `accessoryInline`; a 30-minute
  backstop refresh. The shared App Group is on in build 104 (#244), so it shows
  live counts (`docs/extension-kit.md`).
- create and resume sessions
- stream assistant output and tool activity
- reconnect and recover missed events
- preserve cached conversation history for cold-start presentation
- show device-local unread indicators in Chats and drawer Recents; existing sessions are baselined on first observation and opening a conversation marks its gateway timestamp as read
- unsent composer drafts persist per conversation: keyed by gateway + profile +
  session ID (canonical Bot Chat included), restored when the conversation
  reopens (navigation, App Lock, relaunch), and cleared only after a successful
  send — a failed send keeps the draft. Drafts are device-local, written
  debounced to a single file with complete file protection and excluded from
  backup, bounded (50 drafts, 20,000 characters each, 30 days), and removed when
  their gateway is removed or local cache is cleared
- approvals and per-session control surfaces
- approval card integrity: the card header names the gateway, bot, working
  folder, and session the request came from (built from the client's own
  conversation context, never the wire payload; unknown values read
  "unknown"). The inline command preview shows at most 4 lines / 240
  characters from the command tail with an explicit "N more lines" marker and no middle truncation.
  A longer command keeps Approve disabled until the user has opened the
  "Review full command" sheet (full redacted text, monospaced, selectable,
  scrollable, wrap toggle) and finished the review by reaching the end or
  tapping "I reviewed the full command". Deny is never gated. Gateway-supplied
  reason text is shown in a block labelled "Reason given by gateway (untrusted
  text)". Fleet Home Live Ops approval rows use the same header, preview, and
  review rule (Live Ops does not carry the bot or working folder, so those
  read "unknown" there).
- agent prompts raised as server-to-client requests: dangerous-command
  approvals (Deny is one tap; Approve stays Face ID gated and offers only the
  scopes the gateway supplied), clarify questions (single, multi-select and
  batch with per-question locks; Skip is one tap), and sudo-password / secret
  requests. Every approval, sudo and secret entry uses one user-presence check:
  Face ID first, then the device passcode when Face ID is unavailable, locked
  out, or not enrolled (cancelling never loops into a second prompt). Enabling
  YOLO for a session, choosing "Approve always", and turning App Lock off each
  require a fresh check with their own prompt text; a cancelled or failed check
  changes nothing and shows inline feedback. Deny, turning YOLO off, and turning
  App Lock on never ask. A device with no passcode cannot verify, so these
  actions stay blocked and the UI says to set a passcode. Sudo and secret entry is hidden behind that check, uses a secure field,
  is marked privacy-sensitive, is never cached, persisted, logged, or placed in
  the transcript, and Decline sends an empty value. When the gateway withdraws
  a prompt (timeout, interrupt, answered elsewhere) the card simply disappears:
  a withdrawal is never recorded as a denial and no answer is sent. Prompts
  still waiting after a reconnect reappear once. Gateways that predate this
  protocol keep working through the legacy `approval.request` event. Other
  server-to-client requests (preview, terminal, vault, tour) are refused so the
  agent fails fast; only the conversation connection announces this capability.
- model selection and context information
- steer, rename, and fork workflows where supported
- session thinking level: a composer gauge button (right cluster, between
  the field and the mic — ChatGPT placement; the needle encodes the level)
  opens a drag slider (overlay above the composer) that sets how much this
  session reasons — eight stops (None/Minimal/Low/Medium/High/Extra
  High/Max/Ultra — the gateway's full effort ladder, verified live),
  session-scoped only, theme-highlight colored; failures surface inline,
  never silent
- attachments and message reactions
- capture attachments from the composer's Add menu: Take Photo (a JPEG scaled
  to 2048 px on its long side), Scan Document (VisionKit's document camera,
  saved as one PDF; a scan over the gateway's 25-page limit keeps its first
  25 pages and says so), and Voice Note (mono AAC up to 5 minutes, staged
  through `file.attach` so the agent gets an `@file:` ref, plus an on-device
  transcript added to the composer for review). Camera and scan items appear
  only on devices that support them; nothing is saved to the photo library,
  and the voice note's temporary file is deleted once its bytes are read
- attachment previews: a staged photo renders a thumbnail in the composer tray
  and opens full-screen with pinch-zoom; a staged document (PDF, Office/iWork,
  and the text family) opens in QuickLook from a temporary copy of the staged
  bytes that is removed when the sheet closes. Formats the app cannot render
  (SVG, ICO, archives) say so plainly rather than showing an empty container
- generated-image artifacts: an `image_generate` result is retrieved through
  the owning gateway's authenticated media API and renders inline on the tool
  row that cited it (device-local observed-artifact library behind the
  Artifacts destination)
- a branded, indeterminate animation (FleetWingMark) marks a **verified**
  in-flight `image_generate` call. It carries no percentage or ETA — nothing
  is fabricated — holds still under Reduce Motion, and stops on the result, an
  explicit failure, an interrupt, or a transport drop; the delivered image
  takes its place

Very long conversations use a bounded display window while retaining authoritative cached history separately. A chat whose history arrives as an `omit_messages` skeleton opens from its most recent page and offers **Load earlier**, using `GET /api/sessions/{id}/messages` when the gateway exposes it (#231); this also avoids the build 103 "Reasoning rows only" problem (#238).

## Bot Mode

The Bots tab is a fleet-wide roster of every bot on every registered gateway. Bots are identified by source-qualified `(GatewayID + ProfileSlug)` identity — same-name bots on different gateways are never merged into one local slug.

- **Bot lifecycle** — create bots; edit name/display name, description, model/provider, SOUL, and Skills/Toolsets/MCP toggles; delete with confirm. Model changes that require confirmation surface the gateway's confirm-required flow honestly.
- **Sections, hidden, pinned** — organize the roster into collapsible sections (deleting a section returns its bots to Unassigned); hide bots from the default view (they remain mentionable); pin bots to the top.
- **Avatars** — real per-bot avatars, upload/clear, and a generated-portrait workflow (preview, then explicit confirm or discard).
- **Canonical Bot Chat** — one continuous chat per bot. `/new` and `/reset` are intercepted and replaced with `/compact` (Bot Chat context is never silently reset). Canonical Bot Chats are filtered out of the ordinary Chats list.
- **`@Bot` mentions** — roster-wide autocomplete with duplicate disambiguation: bare name when unique, `name-gateway-label` when duplicated (`@researcher-mac` vs `@researcher-4090`), and a short deterministic suffix only when the qualified label still collides. Mentions identify teammates; dispatch happens through the agent, not the client.
- **Bot Routines** — structured interval/time-of-day schedules with raw-expression editing; schedules are validated client-side and applied through the profile surface.
- The roster's Groups filter shows matching rooms within Bots; selecting a row opens the room in Groups. See [`groups-tab.md`](groups-tab.md) for the room home and ownership rules.

### Bot Mode limitations

- Cross-gateway `@Bot` DM relay is **not guaranteed by Fleet**: a remote mention passes identity to the agent, but Fleet does not verify or carry the remote messaging route.

## Groups

Groups has a separate fleet-wide home for hosted and archived room conversations. It supports gateway filtering, search by group or member, room navigation, refresh, and a New Group flow. Chats is reserved for ordinary conversations. Shared navigation links route rooms to Groups, including room selections from the Bots roster. Saved room paths from older app versions are migrated when navigation state is restored.

RoomLink capabilities depend on the connected gateways. Cross-gateway room traffic travels between gateways; the iPhone does not relay it in the background. Linked rooms are text-only. Promotion requires explicit confirmation and a caught-up replica; Fleet cannot verify that the previous authority has been externally fenced. See [`groups-tab.md`](groups-tab.md) for the current surface summary.

## Management surfaces

Depending on gateway support, the app includes:

- cron management
- skills management
- Kanban board visibility and task mutations when the connected gateway exposes a board operator
- Projects browsing
- memory/learning graph browsing and supported mutations
- connection-health details

Kanban is read-only when a gateway has no board operator. When that capability
is available, the client sends task creation, updates, and bulk changes to the
gateway; failed writes do not appear as successful local changes.

## Approval notifications (local)

Settings > Notifications > Approval alerts turns on on-device notifications for
new inbox items (approvals, questions, and sudo or secret prompts). Off by
default. They are posted by the phone itself while Hermes Fleet is open, so they
need no push service and cost nothing. The switch shows the user's choice while
iOS asks for permission, then settles on the result.

- One notification per new pending request. A re-delivered request does not
  notify again, and a resolved request's notification is removed.
- Lock-screen text is generic: "<agent> needs your approval". "Show request
  details" adds a shortened command, and it is hidden while App Lock is on.
- Approval notifications have two actions. **Deny** is sent in the background
  and needs the gateway connection to be open; if it cannot be sent, the
  notification says so and a tap opens the item. **Review** opens the item in
  the app at `hermes-fleet://inbox?item=<id>` (`hermes-fleet-dev` in Fleet Dev).
  A tap on the notification body is the same Review action.
- **App Lock and Deny.** Deny from a notification does not unlock App Lock and
  does not require Face ID or a passcode, because it only rejects a request.
  It is sent only if the gateway is still connected. **Approve always requires**
  the app to be unlocked, the full review of a long command, and a verified
  presence check before anything is sent. Approve is never a notification action.
- **Presence.** A notification is not shown for an item while the Inbox is on
  screen (opening the Inbox acknowledges and clears the delivered ones), or while
  the conversation that delivered it is on screen.
- **Approve is not a notification action.** Approving needs the full review of a
  long command and a Face ID or passcode check, and both happen in the app.
- Questions, sudo, and secret prompts open the item when tapped. They have no
  actions, because an answer needs the typed value.
- Delivery needs an open gateway connection. With App Lock on (the default)
  the app closes its sockets as soon as it goes to the background, so these
  notifications arrive only while the app is in the foreground. With App Lock
  off the sockets stay open for 25 seconds after backgrounding (#239).
- Remote push (#240, through the relay in `docs/push-relay-self-host.md`) is
  built but hidden: build 104 sets no relay URL.

## Settings and About

Settings is a top-level destination for Appearance, Theme (Fleet, Violet, Ocean, Orchid, Graphite) and App Icon (Fleet, Midnight, Violet, Graphite, Silver), Security (App Lock, CarPlay While Locked), Manage Gateways, Data & Storage, Report a Problem, Notifications, Connect Another Server and About. Push appears only in builds with a relay URL. Every setting and its default is listed in [`user-guide/settings-security-and-privacy.md`](user-guide/settings-security-and-privacy.md). About carries the app identity, version, Terms of Use, Privacy Policy, and support links. See [`settings-and-about-tabs.md`](settings-and-about-tabs.md) for the destination ownership summary.

## Voice

Voice input and spoken replies are implemented on the iOS device. Recognized text is submitted through the normal conversation path; the client does not invent a remote-audio gateway protocol when one is not available.

Hands-free voice mode (the composer's **+** menu, long-press the mic, or the one-tap waveform button in an empty composer) runs a back-and-forth loop: listen, send what was heard, speak the reply, listen again. Replies are spoken a whole sentence at a time with markdown, code blocks and URLs left out, in the best installed voice for the device language. Tap the hands-free bar while listening to send right away, or while speaking to cut in. Hands-free pauses with a banner after three listens that hear nothing. The audio session uses Bluetooth routes (AirPods, car audio) and stays active for the whole hands-free conversation, with the `audio` background mode so it can continue with the screen locked.

With App Lock on (the default) the app closes its gateway sockets when it goes to the background, so hands-free with the screen locked and no CarPlay has not been confirmed to keep receiving replies; this needs a device check.

Speech-recognition behavior can vary by locale and platform capability.

## CarPlay

On iOS 26.4 and later the app offers a CarPlay voice screen built on hands-free voice mode (#235): Talk, Send, Skip, Stop and Try Again, with spoken replies and no message text on the car screen. An Agents list groups bots by machine with avatars and Talking now, Busy or Offline states, and a Chats list offers New Chat and the 8 most recent chats (#237). The voice screen opens over a short home list (Talk, Agents, Chats), because CarPlay only presents the voice control template and won't take it as the root of its template stack; making it the root crashed the app the moment the car opened it. While App Lock is locked the car shows "Locked by App Lock" unless Settings › Security › **CarPlay While Locked** is on (default off; turning it on needs a presence check).

## Tool risk badges

When the gateway sends `tool.output_risk`, tool rows and approval cards show a Low, Medium or High badge (#236).

## Security and privacy behavior

- credentials and tokens use Keychain-backed storage
- on the first launch of a fresh install (no install marker and no prior local state) the app deletes leftover Keychain items in its credential, token, and TLS-pin namespaces before the registry loads; an in-place update from a build without the marker adopts the marker and keeps its credentials
- the App Lock launch-environment overrides (`HERMES_FLEET_APP_LOCK`, `HERMES_FLEET_LOCK_*`) exist only in DEBUG builds; Release always follows the persisted App Lock setting
- gateway addresses, hosts, paths, and session identifiers are logged with private OSLog privacy; `scripts/security_hygiene_guard.py` (part of `scripts/c1_static.sh`) enforces this and the DEBUG-only lock override
- gateway endpoints are normalized at the registry boundary
- sensitive URL material is rejected or redacted
- private infrastructure should never be embedded in fixtures or documentation
- TLS-protected gateway endpoints are preferred
- App Lock (Face ID / device passcode) gates the UI when the app returns from the background; the Settings > Security toggle defaults ON
- Privacy shield: with App Lock enabled, when the app becomes inactive or enters the background, an opaque cover (theme background plus the wing mark, no content) is shown in a scene-level window so the app-switcher snapshot never captures conversation content. It is tied to App Lock, covers presented sheets, does not engage while the lock screen or a Face ID prompt is showing, and honors Reduce Motion (no fade). Disabling App Lock disables the shield. App Lock re-lock semantics are unchanged (still on background).

## Capability honesty

Hermes Fleet should not present unsupported gateway methods as available. Feature code should either:

- use a verified gateway capability, or
- fail closed with an explicit unavailable/error state

Simulator fixtures may demonstrate UI behavior, but they do not prove that a particular live gateway deployment exposes the same capability.
