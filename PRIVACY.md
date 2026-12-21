# Hermes Fleet Privacy Policy

Last updated: 2026-12-21

Hermes Fleet is an iOS client for Hermes Agent gateways that the person using
the app selects and controls. This policy describes the behavior of the
shipping client; a connected gateway may have its own privacy policy and data
retention rules.

## Data Hermes Fleet handles

- Gateway addresses, display names, usernames, and connection preferences are
  stored on the device so the app can reconnect to gateways the user has
  configured.
- Gateway credentials and short-lived connection tokens are stored in the
  iOS Keychain. They are not stored in the app's ordinary cache. If you sign
  in to a gateway with OAuth, the sign-in happens in the system browser with
  your gateway's provider, and the resulting tokens are kept in the Keychain
  for that gateway only.
- If you search your chats, the search text is sent to each gateway you are
  connected to, because your conversations are stored there. Hermes Fleet does
  not log or keep your searches.
- Conversation and fleet snapshots may be cached locally to make recently
  viewed screens useful during a temporary disconnect. These snapshots are
  device-local and are not sent to Hermes Fleet or an AIowa-operated service.
- To keep conversations out of the iOS app-switcher preview, Hermes Fleet
  covers its window with a blank branded screen when App Lock is enabled
  and the unlocked app becomes inactive or enters the background. Disabling
  App Lock also disables this cover. No content is captured or stored for this purpose.
- If voice input is used, the app requests microphone and speech-recognition
  access. Speech recognition is required to run on the device; recognized text
  is submitted to the gateway only when the user sends it as a conversation
  prompt. Dictation audio is not uploaded by Hermes Fleet.
- Hands-free voice mode keeps the microphone and the audio session active for
  the whole conversation, including through Bluetooth audio, and may continue
  while the screen is locked. Recognition still runs on the device and only
  recognized text is sent.
- On CarPlay, Hermes Fleet uses the same on-device voice mode: you speak, the
  recognized text is sent to the gateway you selected, and replies are read
  aloud. Message text is not shown on the car's screen. While App Lock is on,
  CarPlay stays locked unless you turn on "CarPlay While Locked".
- With App Lock off, the app keeps its gateway connections open for about 25
  seconds after you leave it, so it can receive replies during a quick switch
  to another app. With App Lock on, it closes them right away.
- If you record a voice note, the recording is attached to your message and
  sent to the gateway you selected when you send it, together with a
  transcript made on the device. The temporary recording is deleted from the
  device once it has been attached, and a voice note you cancel is discarded.
- If you take a photo or scan a document from the composer, the image or the
  scanned PDF is sent to the gateway you selected when you send it. Hermes
  Fleet does not save these to your photo library.
- Performance timings (for example how long launch or a gateway connection
  took) are kept in memory for the current session, and Apple's MetricKit may
  hand the app a daily summary of launch time, hangs, memory, and crash counts
  from iOS. Hermes Fleet keeps only the aggregated numbers, on the device, and
  never uploads them. They are shared only if you choose to copy or share the
  "Report a Problem" text yourself; that report removes credentials and
  gateway addresses first.
- Terminal (SSH) sign-in uses a key that Hermes Fleet creates on the device.
  The private key is kept in the iOS Keychain for this device only, is not
  synced or backed up, and is never shown or sent anywhere; only its public
  line is shown so you can add it to a server yourself. Fingerprints of
  servers you trust are kept in the Keychain, and the host, port and user name
  you enter are kept in the app's own settings. Terminal input and output go
  only to the server you connect to and are never stored or logged. Servers
  cannot read or change your clipboard through the terminal.
- Attachments and message content are sent to the gateway selected by the user
  when the user explicitly submits them. Hermes Fleet does not sell this data
  or use it for advertising.

## Data we collect

Hermes Fleet does not include advertising identifiers, third-party analytics,
or a Hermes Fleet account. The app does not operate a central service that
receives gateway content. The official policy and terms documents are hosted at
hermes-fleet.aiowa.dev; the hosting operator may receive standard web-server
request information (such as IP address) when a document is opened, as may
GitHub when the user opens the support or repository links. GitHub's and the
host's own terms and privacy policies apply to those visits.

## Push notification relay

Push notifications are optional and reach your device through a relay, because
Apple requires the app publisher's own credentials to send them. This section
applies from the release in which push notifications are available; earlier
releases do not register with a relay.

- **What the relay sees.** Your device's Apple push token, the time and size of
  each notification, a coarse alert category (approval, question, finished,
  scheduled job), and the network address that connected to it. Apple's push
  service sees the same delivery metadata.
- **What the relay cannot see.** Message or approval content, which gateway a
  notification came from, gateway addresses, or credentials. Details travel only
  inside an end-to-end encrypted payload that your device opens; the visible
  alert text is a fixed, generic phrase such as "Approval needed". If you allow
  request details and App Lock is off, your device opens the payload itself and
  shows the agent's name and request in place of that phrase.
- **What the relay keeps.** Your push token (encrypted at rest, plus a salted
  hash used to avoid duplicate registrations) and a hashed sender secret, each
  with an expiry. No content, no gateway identifiers, and no request logs
  beyond route names and status codes.
- **Your control.** Removing a gateway or turning notifications off deletes the
  relay registration. You can also run your own relay; see
  `docs/push-relay-self-host.md` in the public repository. Notifications are a
  convenience only: the app always confirms state with the gateway when it is
  opened.

## Local approval notifications

Hermes Fleet can notify you on this device when an agent needs an approval or
an answer. These notifications are created entirely on your device. Nothing is
sent to a relay, to Apple's push service, or to any other server for them.

- **Off until you turn them on.** The setting is in Settings. Turning it on asks
  iOS for permission at that moment; the app never asks at launch.
- **Lock-screen text is generic by default.** It names the agent and the kind of
  request, for example "Workstation needs your approval". It never includes a
  command, a question, or a prompt.
- **Request details are opt-in.** "Show request details" adds a shortened command
  to an approval notification. It is never shown while App Lock is on, and it
  never applies to passwords, secrets, or answers.
- **Nothing you type is ever in a notification.** Passwords, secret values, and
  answers do not leave the app through a notification.
- **Deny from the notification, best effort.** Deny is sent in the background
  only when the gateway connection for that conversation is still open. If it
  cannot be sent, the notification says so and opens the request in the app.
  Deny does not unlock App Lock. Approvals always need you to open the app,
  unlock it, and confirm with Face ID or your passcode.
- **Your control.** Turning the setting off removes the delivered notifications.
  Notification history stays on this device and is removed with the app.

## Widgets

The Fleet status widget on the Home Screen and Lock Screen shows how many bots
need you, how many are working, and your gateway names. The app writes that
summary to a file on this device that only Hermes Fleet and its extensions
(the widget and the notification extension) can read.

- **Counts and names only.** No conversation text, titles, commands, bot names,
  hostnames, or credentials. Gateways are identified by a random handle.
- **App Lock hides names.** While App Lock is on, gateways show as "Gateway 1",
  "Gateway 2" and so on.
- **No network.** The widget never contacts a gateway or any server.
- **Your control.** Remove the widget from your Home Screen or Lock Screen at
  any time. The summary file is removed with the app.

## Retention and deletion

Local cached fleet and conversation data remains on the device until it is
expired by the app's bounded cache policy or removed by the user through the
app's cache controls when available. Removing a saved gateway removes its
stored credential and gateway-local cached data (cached conversation
transcripts, connection health history, saved drafts, and phone-bridged group
rooms that include that gateway's bots). If a saved room draft has an ambiguous
storage key that also matches another saved gateway, the app retains that draft
to avoid deleting the other gateway's unsent text. Conversations you pinned remain
as a title and preview shortcut until you unpin them. Deleting the app removes its
local data subject to iOS backup and device-management behavior. Data already
sent to a gateway is controlled by that gateway's operator and must be deleted
through the gateway's own controls.

## Security boundaries

Hermes Fleet is designed for direct, authenticated gateway connections. Users
should use an encrypted gateway endpoint for traffic that leaves the local
device, review the endpoint before saving a pairing payload, and never paste
credentials into a public issue or support request.

## Your choices

You control the data Hermes Fleet handles. You can revoke consent and
request deletion at any time by:

- Removing a gateway in the app (deletes its stored credential and
  gateway-local cached data immediately, as described above).
- Using Settings → Data & Storage → Delete Local Cache (removes cached
  conversations, roster snapshots, health history, and recent destinations;
  saved gateways and Keychain credentials are kept).
- Deleting the app (removes its local data, subject to iOS backup behavior).
  iOS keeps Keychain items after an app is deleted, so on the first launch of
  a fresh install Hermes Fleet removes any leftover gateway credentials, tokens,
  TLS pins, and first-use approvals from its own Keychain namespaces before it
  loads anything. Updating the app never removes them.
- Contacting us through the support channel below to ask questions or
  request that we correct information we hold about you.

Data already sent to a gateway is controlled by that gateway's operator and
must be deleted through the gateway's own controls.

## Contact

For app support or privacy questions, use the project's public support issue
tracker: <https://github.com/AIowa-LLC/hermes-fleet/issues>. Do not include
credentials, private gateway addresses, pairing QR contents, or conversation
transcripts in a public issue.
