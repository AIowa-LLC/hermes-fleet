# Widget, Shortcuts and links

## Fleet status widget (build 104)

Add **Fleet status** from the widget gallery. It shows how many bots need you
and how many are working.

| Size | What it shows |
| --- | --- |
| Small (Home Screen) | Totals for all gateways |
| Medium (Home Screen) | Totals, plus a line per gateway |
| Lock Screen (circular, rectangular, inline) | The counts, in short form |

- The widget reads a small summary that the app saves, never your gateways
  directly. It refreshes when the app updates that summary, and at least
  every 30 minutes.
- With App Lock on, gateway names show as "Gateway 1", "Gateway 2" and so on.
- Tapping it opens the Inbox when something needs you, and the app
  otherwise.

## Shortcuts

Hermes Fleet adds one action to the Shortcuts app and to Siri: **Open Fleet
Conversation**. It opens a chat you pick. With App Lock on, chat titles are
left blank in Shortcuts.

## Links

The app opens these links. There are no web (universal) links yet.

| Link | Opens |
| --- | --- |
| `hermes-fleet://pair?...` | A pairing link from `/fleet pair` or `hermes fleet pair` |
| `hermes-fleet://inbox` | The Inbox (with `?item=<id>`, that item) |
| `hermes-fleet://conversation?...` | A chat |
