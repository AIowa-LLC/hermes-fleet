# Website docs update (hermes-fleet.aiowa.dev)

Checked 2026-12-21 against `main` at `d1c8a8b` (0.2.0 build 104) and the live
site. The website's source is not in this repository, so this page lists what
to change there, and [`codex-prompt.md`](codex-prompt.md) is a prompt for
making those changes in the site's own source.

## Where things stand

- `/docs` is a hub with search, but only three real doc pages sit under it
  (hosting, troubleshooting, known issues). There is no page that explains how
  to use any one feature. The "Feature guide" link goes to GitHub.
- Features that testers already have in build 103 are missing from the site:
  the Inbox, approval notifications, OAuth sign-in, themes and app icons, the
  iPad layout, the reconnect probe.
- Build 104 adds hands-free voice, CarPlay, search across gateways, Load
  earlier, the widget, Terminal, camera, scan and voice notes, and risk
  badges. None are on the site yet. Publish those pages when build 104 is
  live in TestFlight, not before.
- The site's Privacy page is an older copy of `PRIVACY.md`. It needs
  republishing from the updated file.
- The changelog stops at build 98, though the home page says 103.

## New pages to add under /docs

Each one is a page in [`../user-guide/`](../user-guide/README.md), ready to copy.
Keep every existing route; these are additions.

| New route | Source | Publish when |
| --- | --- | --- |
| `/docs/connect` | `connect-and-sign-in.md` | Now |
| `/docs/chats` | `chats-search-and-attachments.md` | Now, with the build 104 parts marked or held back until 104 is out |
| `/docs/voice-and-carplay` | `voice-and-carplay.md` | Build 104 (dictation part is true now) |
| `/docs/approvals-and-notifications` | `approvals-inbox-and-notifications.md` | Now (risk badges line with 104) |
| `/docs/widget-and-shortcuts` | `widget-shortcuts-and-links.md` | Build 104 for the widget; Shortcuts and links now |
| `/docs/terminal` | `terminal.md` | Build 104 |
| `/docs/settings-and-privacy` | `settings-security-and-privacy.md` | Now |
| `/docs/fleet-bots-groups` | `fleet-live-ops-bots-groups.md` | Now |
| `/docs/gateway-requirements` | `gateway-requirements.md` | Now |

`/docs/known-issues` stays where it is and takes its new content from
`limits-and-known-issues.md`.

Add a **Use the app** group to the `/docs` hub that links these pages, and
point the hub's "Feature guide" link at `/docs/fleet-bots-groups` or the new
group instead of GitHub. Add each page to the site search index.

## Fixes to existing pages

### Home `/`

- "More than a glance" list: add the Inbox.
- When build 104 ships: mention hands-free voice, CarPlay, the widget,
  Terminal and search.

### Features `/features`

- "Last reviewed 2026-10-18" → today's date once the page is re-checked.
- "Password or session, API key, and token authentication…" → "None, session
  token, bearer token, loopback token, user name and password, or Sign in with
  OAuth for gateways that offer it. Paired gateways use a Fleet device
  credential."
- "Voice input and spoken replies run on the device" → keep, and add that a
  voice note's audio is sent to your gateway (build 104).
- Approvals: name Approve once, for this chat, or always; Review full
  command; the Inbox and Decision log.
- Add sections: Inbox and notifications, search, themes and icons, App Lock
  and CarPlay While Locked, Report a Problem, Shortcuts and links, iPad.
- Push: say "not available yet".

### Security `/security`

- App Lock: say it is on by default, and list what it also does (closes
  gateway connections in the background, hides names on the widget and in
  Shortcuts, no command text in notifications, CarPlay shows Locked).
- Add: OAuth tokens kept in the Keychain; the server key check ("Trust This
  Key", changed key refused); Report a Problem redaction.
- With build 104: the Terminal key and server key check, CarPlay While
  Locked, widget redaction, the shared App Group, the 25-second connection
  grace with App Lock off, voice-note audio going to the gateway. Re-pin the
  12 claims to build 104's commit.

### Live Ops `/live-ops`

- "The avatars are not a shipped app feature…" → avatars shipped in build
  103 (bot avatars, agent faces on the home strip).
- "There is no separate Fleet Live Reporting download." The app's own Live
  Ops setup screen offers a download, and its link points to a
  `fleet-liveops-v0.3.0` release that isn't published. Settle which is right
  (see the open decision below), then make the site and app say the same.

### Getting started `/getting-started`

- "Turn on App Lock in Settings." → "App Lock is on by default. You can turn
  it off in Settings › Security."
- "Settings ▸ Set Up Another Server" → "Settings › Connect Another Server".
- Drawer list: add **Inbox**.
- "Classified failures surface in Fleet ▸ Needs You." → approvals and
  questions go to the **Inbox**; Fleet shows a Needs You count.
- Add: pairing links work once and expire after 10 minutes; approve with
  `/fleet approve <code>` or `y`; the Trust This Key step; OAuth.

### Docs hub `/docs`

- "the build 98 source commit is recorded in the changelog" → build 103
  (`79a58eb`).
- The search panel's "Popular" list only shows "Loading…".

### Hosting `/docs/hosting-a-hermes-gateway`

- Add a short "What each feature needs" section, or link to
  `/docs/gateway-requirements`.
- Add Terminal host setup: SSH on, the phone's key in
  `~/.ssh/authorized_keys`, reachable from the phone.

### Troubleshooting `/docs/troubleshooting`

- "Bearer token … is not usable in this beta." → Bearer Token works.
- Strategy list: add Sign in with OAuth, and say paired gateways use a Fleet
  device credential.
- Reconnect: a gateway that comes back now reconnects on its own (checked
  every 30 seconds while the app is open), and Retry Connection is a fresh
  attempt.
- Live Ops fix line points at the broken setup link; update it with the app.
- Add: server key changed; long chats showing only "Reasoning" (build 103,
  fixed in 104); notifications not arriving while the app is closed; with
  104, "Searched N of M gateways", Terminal sign-in failures, CarPlay showing
  Locked.
- Mention **Settings › Report a Problem** for gathering details safely.

### Known issues `/docs/known-issues`

- #61: "…cannot be used yet" → "Sign in with OAuth shipped in build 103 for
  gateways that offer native PKCE. The issue stays open until it is tested on
  a live staging gateway."
- #62 and #82: "check the changelog for the build that carries it" → "Fixed
  in build 103."
- Add #238, #220, #211 and the other rows in
  [`../user-guide/limits-and-known-issues.md`](../user-guide/limits-and-known-issues.md).

### FAQ `/faq`

- Device answer: "An iPad-optimized layout is tracked but not done yet." →
  iPhone (portrait) and iPad (sidebar layout, any orientation) on iOS 26.0 or
  later. CarPlay needs iOS 26.4 (build 104). No Watch, Mac or Android app.
- Credentials answer: add Bearer Token (works), Sign in with OAuth, and Fleet
  device credentials from pairing.
- Data answer: "Build 98 does not register with the push notification relay."
  → "No current build sends push notifications."
- Data answer: "audio is not intentionally uploaded" → "Dictation audio isn't
  uploaded. A voice note's audio is sent to your gateway as an attachment
  (build 104)."
- Live Ops answer: same download conflict as `/live-ops`.
- New questions: Why don't approval notifications arrive when the app is
  closed? Does Fleet have push notifications? Can I search all my chats? What
  can I attach? Does it work with CarPlay? Is there a widget? How do I set up
  Terminal? Is the app in other languages? (English only.)

### Changelog `/changelog`

- Add records for builds 99 to 103, and 104 once it is uploaded. Build 103 is
  `testflight-0.2.0-build103` at `79a58eb` (2026-11-02). Take the dates and
  groups for 99 to 102 from App Store Connect's TestFlight build history; no
  hashes are needed.
- Replace "Recently merged to main" with the build 104 list in
  [`../../RELEASES.md`](../../RELEASES.md).
- Roadmap items that are now built or partly built: #93 (widget), #127
  (search; delete and hide not done), #135 (risk badges; rules not done),
  #119 (iPad sidebar; split view and keyboard shortcuts not done), #140 (one
  Shortcuts action; the Ask and Approve actions not done).

### Beta `/beta`

- Add what to test in the current build, and the known limits. The draft
  "What to Test" text for build 104 is in
  [`../release/BETA-METADATA.md`](../release/BETA-METADATA.md).

### Support `/support`

- Point people to **Settings › Report a Problem** in the app for the report
  text. Check the bug form's prefilled build isn't still 98.

### Privacy `/privacy`

- Republish from the updated [`../../PRIVACY.md`](../../PRIVACY.md) (last
  updated 2026-12-21). The live page is missing the Local approval
  notifications and Widgets sections and the Terminal, voice note, camera,
  scan and MetricKit bullets, plus the new search, OAuth, hands-free and
  CarPlay lines.

### Terms `/terms`

- Section 7 shows a blank state. `TERMS.md` now says the State of Iowa
  (owner's decision, 2026-12-21). Republish the page from it.

## Open decisions for the owner

1. **Live Reporting download.** Decided: publish the `fleet-liveops-v0.3.0`
   bundle (owner, 2026-12-21). The bundle is built from `d1c8a8b` and waits
   for the owner to create the GitHub release; until then the app's setup link
   has nothing to download.
2. **Governing-law state**: decided, Iowa. Done in `TERMS.md`.
3. **Build 99 to 103 records**: copy dates and TestFlight groups from App Store
   Connect. No hashes.
4. **Whether to move the site source into a repository** so docs changes can
   be reviewed like code.
