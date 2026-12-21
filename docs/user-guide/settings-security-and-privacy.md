# Settings, security and privacy

## Every setting and its default

| Setting | Where | Default | What it does |
| --- | --- | --- | --- |
| Appearance | Settings › Theme | System | Light, Dark, or follow the phone. |
| Theme | Settings › Theme | Fleet | Fleet, Violet, Ocean, Orchid or Graphite. Each is checked for readable contrast in light and dark. |
| App Icon | Settings › Theme | Fleet | Fleet, Midnight, Violet, Graphite or Silver. |
| App Lock | Settings › Security | On | Asks for Face ID or your passcode when you come back to the app. |
| CarPlay While Locked | Settings › Security | Off | Lets CarPlay work while the app is locked. Turning it on asks for Face ID. |
| Manage Gateways | Settings | | Add, edit, test or remove gateways. |
| Delete Local Cache | Settings › Data & Storage | | Deletes cached chats, roster snapshots, health history and recent places on this phone. Saved gateways and their credentials are kept. |
| Report a Problem | Settings | | Builds a report you can read, then copy or share. See below. |
| Approval notifications | Settings › Notifications | Off | Notifications for new Inbox items. See [Approvals, Inbox and notifications](approvals-inbox-and-notifications.md). |
| Show request details | Settings › Notifications | Off | Adds a short version of the command to the notification. Unavailable while App Lock is on. |
| Push | Settings | Hidden | Not offered in current builds. |
| Connect Another Server | Settings › Servers | | Pair another Hermes gateway. |
| About | Settings | | Version, Terms of Use, Privacy Policy, and **Support the Project**. |

The **About** tab also shows the version and the legal links.

## App Lock

App Lock is on by default. When it is on:

- the app locks every time you leave it, and asks for Face ID or your
  passcode when you return
- the app switcher shows a plain cover instead of your chats
- the app closes its gateway connections as soon as it goes to the
  background, so replies and notifications wait until you come back
- the widget shows "Gateway 1", "Gateway 2" instead of gateway names
- Shortcuts shows no chat titles
- notifications never include command text
- CarPlay shows **Locked**, unless **CarPlay While Locked** is on

Turning App Lock off asks for Face ID. With it off, the app keeps its gateway
connections open for 25 seconds after you leave it, so a quick trip to another
app doesn't drop you.

## Where your data is kept

Hermes Fleet has no account and no server of its own. It talks straight to
the gateways you add.

- **Keychain** (this device only): gateway credentials and tokens, OAuth
  tokens, saved server keys, and the Terminal key.
- **App storage on this phone**, protected while the phone is locked and left
  out of backups: cached chats, unsent drafts, the Inbox and decision log,
  recent places, health history.
- **Your gateways**: your chats themselves, your attachments, voice notes and
  search text you send.
- **Shared with the widget**: a small summary of counts and gateway names
  (names hidden while App Lock is on).

Speech recognition and voice-note transcripts are made on the phone. Dictation
audio isn't sent anywhere. A voice note's audio is sent to your gateway as an
attachment.

The full policy is in [`../../PRIVACY.md`](../../PRIVACY.md) and on the
website's Privacy page.

## Report a Problem

**Settings › Report a Problem** builds a report that you can read before
anything leaves the phone. Nothing is sent automatically.

- **Included:** app version, iOS version and device model, your gateways'
  names, connection state and capabilities (addresses hidden), and recent
  errors the app recorded.
- **Not included:** messages, credentials or server addresses.
- You can add what happened. Links and token-like text are masked, but check
  the preview.
- **Copy report**, **Share…**, or **Open support page**. The support page is a
  public issue tracker, so anything posted there is public.
